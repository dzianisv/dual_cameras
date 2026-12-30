#!/usr/bin/env python3
"""Verify StoryCam's live Play listing via the Android Publisher API
(service account), read-only, no Console UI session needed.

Why this exists: the cloud-browser Play Console session signs out
unpredictably (2026-12-02 11:59 +07 it was out again), and the saved
password is stale by owner decision — never reset, never ask. The
service account already publishes releases for this app; listing
reads are the same API surface (edits.listings / edits.images /
edits.tracks), so the live listing can be verified from GitHub
Actions without a browser.

Flow: compute the sha1 of the cards in --dir (default: the
bundle named by docs/play-assets/screenshots/CURRENT) ->
edits.insert -> edits.listings.list (title + short/full
description lengths and promo-video presence per language) ->
edits.images.list
phoneScreenshots for en-US, ru-RU, es-ES, pt-BR, hi-IN, id, de-DE (count, ids, sha1s, urls; sha1
order compared to the current bundle) -> edits.images.list icon +
featureGraphic per language (lever 68, informational) ->
edits.tracks.get production
(release name, versionCodes, status, userFraction, releaseNotes
languages + lengths, lever 70, informational) ->
edits.details.get (contact email/phone/website + default
language, lever 69, informational, after the gating
evidence) ->
edits.delete in a finally block. The edit is always discarded —
edits.commit is never called and the live listing is never
changed. After the discard, reviews.list (maxResults=10) prints
the review count and review ids/authors; an HttpError there is
printed, not fatal.

Usage (service-account JSON via env, never via argv):
  PLAY_STORE_SERVICE_ACCOUNT_JSON='...' python3 tools/verify_play_listing.py \
    --package app.storycam

Exit 0 when both languages' live phone screenshots match the
current bundle's sha1 order; exit 4 on mismatch; exit 2 when the service
account env or a card file is missing; exit 3 on an API error.
Prints listing text, image ids, sha1s and urls (never any
credential material).
"""

import argparse
import hashlib
import json
import os
import sys
from datetime import datetime, timezone
from pathlib import Path

SCOPES = ["https://www.googleapis.com/auth/androidpublisher"]
LANGUAGES = [("en-US", "en"), ("ru-RU", "ru"), ("es-ES", "es"),
             ("pt-BR", "pt"), ("hi-IN", "hi"), ("id", "id"),
             ("de-DE", "de")]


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


def sha1_of(path):
    h = hashlib.sha1()
    h.update(Path(path).read_bytes())
    return h.hexdigest()


def resolve_cards_dir(cli_dir):
    """Cards dir: explicit --dir wins; otherwise the bundle named by
    docs/play-assets/screenshots/CURRENT (the single source of truth
    for which bundle is live — bump it in the same PR that pushes a
    new bundle, so verify/update defaults can never go stale)."""
    if cli_dir:
        return Path(cli_dir)
    screenshots = (Path(__file__).resolve().parent.parent
                   / "docs" / "play-assets" / "screenshots")
    pointer = screenshots / "CURRENT"
    try:
        name = pointer.read_text().strip()
    except OSError:
        print(f"missing bundle pointer: {pointer}", file=sys.stderr)
        sys.exit(2)
    if not name or "/" in name or name in (".", ".."):
        print(f"invalid bundle name in {pointer}: {name!r}", file=sys.stderr)
        sys.exit(2)
    cards = screenshots / name
    if not cards.is_dir():
        print(f"bundle dir from {pointer} does not exist: {cards}",
              file=sys.stderr)
        sys.exit(2)
    return cards


def list_images(service, package, edit_id, language,
                image_type="phoneScreenshots"):
    resp = (
        service.edits()
        .images()
        .list(packageName=package, editId=edit_id, language=language,
              imageType=image_type)
        .execute()
    )
    return resp.get("images", [])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--package", default="app.storycam")
    ap.add_argument("--dir", default="",
                    help="cards dir (default: bundle named by "
                         "docs/play-assets/screenshots/CURRENT)")
    args = ap.parse_args()

    cards_dir = resolve_cards_dir(args.dir)
    print(f"cards dir: {cards_dir}")

    expected = {}
    for lang, suffix in LANGUAGES:
        files = [cards_dir / f"{i:02d}-{suffix}.png" for i in range(1, 9)]
        for f in files:
            if not f.is_file():
                print(f"missing card file: {f}", file=sys.stderr)
                sys.exit(2)
        expected[lang] = [sha1_of(f) for f in files]
        print(f"local bundle {lang}: " + ", ".join(
            f"{f.name}:{s[:12]}" for f, s in zip(files, expected[lang])))

    from googleapiclient.errors import HttpError

    creds = load_service_account()
    service = build_service(creds)

    try:
        edit = service.edits().insert(
            packageName=args.package, body={}).execute()
    except HttpError as exc:
        print(f"API ERROR (edits.insert): {exc}", file=sys.stderr)
        sys.exit(3)
    edit_id = edit["id"]
    print(f"edit inserted (read-only, will discard): {edit_id}")

    all_match = True
    api_error = False
    try:
        listings = service.edits().listings().list(
            packageName=args.package, editId=edit_id).execute().get(
                "listings", [])
        print(f"\nLISTINGS: {len(listings)} languages")
        for lst in listings:
            lang = lst.get("language")
            title = lst.get("title") or ""
            short = lst.get("shortDescription") or ""
            full = lst.get("fullDescription") or ""
            video = lst.get("video") or "-"
            print(f"  {lang}: title[{len(title)}] {title!r} "
                  f"short[{len(short)}] full[{len(full)}] "
                  f"video={video}")

        print("\nPHONE SCREENSHOTS")
        for lang, _ in LANGUAGES:
            imgs = list_images(service, args.package, edit_id, lang)
            got = [str(i.get("sha1")) for i in imgs]
            match = got == expected[lang]
            all_match = all_match and match
            print(f"  {lang}: {len(imgs)} images, "
                  f"sha1 order == current bundle: {match}")
            for i in imgs:
                print(f"    {i.get('id')} sha1 {str(i.get('sha1'))[:12]} "
                      f"{i.get('url')}")
            if not match:
                print(f"    expected: {[s[:12] for s in expected[lang]]}")
                print(f"    got:      {[s[:12] for s in got]}")

        # Lever 68: icon + feature graphic presence per locale.
        # Informational (not gating): a missing feature graphic
        # blanks featuring/placement surfaces, and no tool read
        # this back before. See
        # docs/play-feature-graphic-audit-lever68.md.
        for image_type, label in (("icon", "ICON"),
                                  ("featureGraphic",
                                   "FEATURE GRAPHIC")):
            print(f"\n{label}")
            for lang, _ in LANGUAGES:
                imgs = list_images(service, args.package, edit_id,
                                   lang, image_type)
                print(f"  {lang}: {len(imgs)} images")
                for i in imgs:
                    print(f"    {i.get('id')} sha1 "
                          f"{str(i.get('sha1'))[:12]} {i.get('url')}")

        track = service.edits().tracks().get(
            packageName=args.package, editId=edit_id,
            track="production").execute()
        print("\nPRODUCTION TRACK")
        for rel in track.get("releases", []):
            print(f"  name={rel.get('name')} "
                  f"versionCodes={rel.get('versionCodes')} "
                  f"status={rel.get('status')} "
                  f"userFraction={rel.get('userFraction')}")
            # Lever 70: release-notes languages on the live
            # release. Informational (not gating): listings are
            # live in 7 locales but whatsnew shipped in 2, and no
            # tool read this back before. Absence prints as an
            # empty list so it is visible, not silent. See
            # docs/play-whatsnew-localization-audit-lever70.md.
            notes = rel.get("releaseNotes") or []
            print("  releaseNotes: " + ", ".join(
                f"{n.get('language')}[{len(n.get('text') or '')}]"
                for n in notes) if notes else
                "  releaseNotes: (none)")

        # Lever 69: listing contact details, read after the
        # gating evidence so an HttpError here cannot suppress
        # it (Stage 2 condition, PR comment 8038076036).
        # Informational
        # (not gating): contact email/website show on the Play
        # listing at the trust-check moment and Play requires a
        # working contact email, but no tool read this back
        # before. Absence prints as empty so it is visible, not
        # silent. See docs/play-contact-details-audit-lever69.md.
        details = service.edits().details().get(
            packageName=args.package, editId=edit_id).execute()
        print("\nCONTACT DETAILS")
        for field in ("contactEmail", "contactPhone",
                      "contactWebsite", "defaultLanguage"):
            print(f"  {field}: {details.get(field) or ''!r}")
    except HttpError as exc:
        print(f"API ERROR: {exc}", file=sys.stderr)
        api_error = True
    finally:
        try:
            service.edits().delete(
                packageName=args.package, editId=edit_id).execute()
            print("\nedit discarded (no commit)")
        except HttpError as exc:
            print(f"\nedit delete failed (edit {edit_id} left to "
                  f"expire): {exc}", file=sys.stderr)

    print("\nREVIEWS")
    try:
        rev = service.reviews().list(
            packageName=args.package, maxResults=10).execute()
        reviews = rev.get("reviews", [])
        print(f"  reviews.list returned {len(reviews)} reviews")
        for r in reviews:
            print(f"  {r.get('reviewId')} {r.get('authorName')}")
            for c in r.get("comments", []):
                uc = c.get("userComment")
                if not uc:
                    continue
                lm = uc.get("lastModified", {})
                secs = lm.get("seconds")
                when = (datetime.fromtimestamp(
                    int(secs), tz=timezone.utc).isoformat()
                    if secs else "unknown")
                print(f"    stars={uc.get('starRating')} "
                      f"version={uc.get('appVersionName')}"
                      f"+{uc.get('appVersionCode')} "
                      f"lastModified={when} "
                      f"device={uc.get('device')} "
                      f"lang={uc.get('reviewerLanguage')} "
                      f"androidOs={uc.get('androidOsVersion')}")
                print(f"    text={uc.get('text')!r}")
        if "tokenPagination" in rev:
            print(f"  tokenPagination: {rev['tokenPagination']}")
    except HttpError as exc:
        print(f"  reviews.list error: {exc}")

    if api_error:
        print("VERIFICATION INCOMPLETE: API error above", file=sys.stderr)
        sys.exit(3)
    if not all_match:
        print("MISMATCH: live phone screenshots differ from the "
              "current bundle", file=sys.stderr)
        sys.exit(4)
    print("OK: live phone screenshots match the current bundle "
          "(en-US + ru-RU + es-ES + pt-BR + hi-IN + id + de-DE)")


if __name__ == "__main__":
    main()
