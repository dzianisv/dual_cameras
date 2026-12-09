#!/usr/bin/env python3
"""List StoryCam's Google Play tracks, releases and bundles via the
Android Publisher API (service account), read-only.

Why this exists: after an AAB is uploaded as an internal DRAFT (e.g.
the 0.5.22+27 draft that carries FOREGROUND_SERVICE_DATA_SYNC so the
Play Console FGS declaration becomes submittable, issue #155), the
draft's retention on the internal track must be verified without a
Console UI session. This script reads the live track/release state
back through the API.

Flow: edits.insert -> edits.tracks().list -> edits.bundles().list
(when the v3 client exposes it) -> print one JSON document to stdout
-> edits.delete in a finally block. The edit is always discarded —
edits.commit is never called and nothing on Play is changed. Human
status lines go to stderr so stdout stays parseable JSON.

Usage (service-account JSON via env, never via argv):
  PLAY_STORE_SERVICE_ACCOUNT_JSON='...' python3 tools/list_play_tracks.py \
    --package app.storycam

Exit 0 on a successful readback; exit 2 when the service account env
is missing or invalid; exit 3 on an API error (the exact error is
printed to stderr). Prints track names, release names/statuses/
version codes and bundle version codes/hashes (never any credential
material).
"""

import argparse
import json
import os
import sys

SCOPES = ["https://www.googleapis.com/auth/androidpublisher"]


def load_service_account():
    raw = os.environ.get("PLAY_STORE_SERVICE_ACCOUNT_JSON", "") or os.environ.get(
        "GOOGLE_PLAY_SERVICE_ACCOUNT_JSON", "")
    if not raw.strip():
        print("PLAY_STORE_SERVICE_ACCOUNT_JSON (or "
              "GOOGLE_PLAY_SERVICE_ACCOUNT_JSON) is not set", file=sys.stderr)
        sys.exit(2)
    # The stored secret may carry a prefix before the JSON object;
    # extract the first complete JSON object rather than requiring
    # the whole value to parse.
    start = raw.find("{")
    if start < 0:
        print("service account env contains no JSON object", file=sys.stderr)
        sys.exit(2)
    try:
        info, _ = json.JSONDecoder().raw_decode(raw[start:])
        assert info.get("type") == "service_account" and "private_key" in info
    except (json.JSONDecodeError, AssertionError, AttributeError):
        print("service account env is not a service-account JSON", file=sys.stderr)
        sys.exit(2)
    from google.oauth2 import service_account

    return service_account.Credentials.from_service_account_info(info, scopes=SCOPES)


def build_service(creds):
    from googleapiclient.discovery import build

    # build() takes http XOR credentials. GitHub runners reach
    # Google directly, so the plain credentials path is the
    # default. When a proxy is configured (HTTPS_PROXY /
    # https_proxy, e.g. a proxied dev VM), httplib2 ignores proxy
    # env vars, so wire the proxy explicitly or every TLS
    # handshake resets.
    proxy_url = os.environ.get("HTTPS_PROXY") or os.environ.get("https_proxy", "")
    if proxy_url:
        import urllib.parse

        import httplib2
        from google_auth_httplib2 import AuthorizedHttp

        parsed = urllib.parse.urlparse(proxy_url)
        if parsed.hostname:
            proxy_info = httplib2.ProxyInfo(
                httplib2.socks.PROXY_TYPE_HTTP, parsed.hostname, parsed.port,
                proxy_user=parsed.username, proxy_pass=parsed.password)
            # The egress proxy MITMs TLS with a CA installed in
            # the system store; httplib2's bundled certifi store
            # rejects it, the system bundle works.
            http = AuthorizedHttp(creds, http=httplib2.Http(
                proxy_info=proxy_info,
                ca_certs="/etc/ssl/certs/ca-certificates.crt"))
            return build("androidpublisher", "v3", http=http,
                         cache_discovery=False)
    return build("androidpublisher", "v3", credentials=creds,
                 cache_discovery=False)


def summarize_tracks(resp):
    tracks = []
    for track in resp.get("tracks", []):
        releases = []
        for rel in track.get("releases", []):
            releases.append({
                "name": rel.get("name"),
                "status": rel.get("status"),
                "versionCodes": rel.get("versionCodes", []),
                "userFraction": rel.get("userFraction"),
            })
        tracks.append({"track": track.get("track"), "releases": releases})
    return tracks


def summarize_bundles(resp):
    bundles = []
    for bundle in resp.get("bundles", []):
        bundles.append({
            "versionCode": bundle.get("versionCode"),
            "sha1": bundle.get("sha1"),
            "sha256": bundle.get("sha256"),
        })
    return bundles


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--package", default="app.storycam")
    args = ap.parse_args()

    # Env gate first: a missing/invalid service account exits 2
    # before any google client import is needed.
    creds = load_service_account()

    from googleapiclient.errors import HttpError

    service = build_service(creds)

    try:
        edit = service.edits().insert(
            packageName=args.package, body={}).execute()
    except HttpError as exc:
        print(f"API ERROR (edits.insert): {exc}", file=sys.stderr)
        sys.exit(3)
    edit_id = edit["id"]
    print(f"edit inserted (read-only, will discard): {edit_id}", file=sys.stderr)

    api_error = False
    result = {"package": args.package, "tracks": [], "bundles": None}
    try:
        tracks_resp = service.edits().tracks().list(
            packageName=args.package, editId=edit_id).execute()
        result["tracks"] = summarize_tracks(tracks_resp)

        bundles_api = getattr(service.edits(), "bundles", None)
        if bundles_api is None:
            print("edits.bundles not available in this client; "
                  "bundles omitted", file=sys.stderr)
        else:
            bundles_resp = bundles_api().list(
                packageName=args.package, editId=edit_id).execute()
            result["bundles"] = summarize_bundles(bundles_resp)
    except HttpError as exc:
        print(f"API ERROR: {exc}", file=sys.stderr)
        api_error = True
    finally:
        try:
            service.edits().delete(
                packageName=args.package, editId=edit_id).execute()
            print("edit discarded (no commit)", file=sys.stderr)
        except HttpError as exc:
            print(f"edit delete failed (edit {edit_id} left to "
                  f"expire): {exc}", file=sys.stderr)

    if api_error:
        print("READBACK INCOMPLETE: API error above", file=sys.stderr)
        sys.exit(3)
    print(json.dumps(result, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
