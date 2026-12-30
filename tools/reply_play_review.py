#!/usr/bin/env python3
"""Post a developer reply to one Play review via the Android
Publisher API (service account), then read it back.

Why this exists: StoryCam's first Play review landed 2026-12-29
(5 stars, issue #139 verdict 8221050088). The Console UI route
needs a signed-in browser session, which signs out
unpredictably; the service account already reads reviews via
tools/verify_play_listing.py, and reviews.reply is the same API
surface, so the reply can be posted from GitHub Actions without
a browser.

Flow: reviews.list -> find --review-id -> if a developerComment
with the same text already exists, print it and exit 0
(idempotent re-runs never double-post) -> reviews.reply ->
reviews.get readback, printing the attached developerComment.
Exit 0 only when the readback shows the reply attached; exit 2
on missing env/args; exit 3 on an API error (exact error
printed); exit 4 when the review id is not found or the
readback does not show the reply.

Usage (service-account JSON and reply text via env, never via
argv, so workflow inputs cannot inject shell):
  PLAY_STORE_SERVICE_ACCOUNT_JSON='...' \
  REVIEW_REPLY_TEXT='...' \
  python3 tools/reply_play_review.py \
    --package app.storycam --review-id <id>
"""

import argparse
import json
import os
import sys
from datetime import datetime, timezone

SCOPES = ["https://www.googleapis.com/auth/androidpublisher"]
# Play caps developer replies at 350 characters.
MAX_REPLY_CHARS = 350


def load_service_account():
    raw = os.environ.get("PLAY_STORE_SERVICE_ACCOUNT_JSON", "") or os.environ.get(
        "GOOGLE_PLAY_SERVICE_ACCOUNT_JSON", "")
    if not raw.strip():
        print("PLAY_STORE_SERVICE_ACCOUNT_JSON (or "
              "GOOGLE_PLAY_SERVICE_ACCOUNT_JSON) is not set", file=sys.stderr)
        sys.exit(2)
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
            http = AuthorizedHttp(creds, http=httplib2.Http(
                proxy_info=proxy_info,
                ca_certs="/etc/ssl/certs/ca-certificates.crt"))
            return build("androidpublisher", "v3", http=http,
                         cache_discovery=False)
    return build("androidpublisher", "v3", credentials=creds,
                 cache_discovery=False)


def developer_comments(review):
    out = []
    for c in review.get("comments", []):
        dc = c.get("developerComment")
        if dc:
            out.append(dc)
    return out


def print_review(review):
    print(f"  {review.get('reviewId')} {review.get('authorName')}")
    for c in review.get("comments", []):
        uc = c.get("userComment")
        if uc:
            print(f"    user stars={uc.get('starRating')} "
                  f"text={uc.get('text')!r}")
        dc = c.get("developerComment")
        if dc:
            lm = dc.get("lastModified", {})
            secs = lm.get("seconds")
            when = (datetime.fromtimestamp(
                int(secs), tz=timezone.utc).isoformat()
                if secs else "unknown")
            print(f"    developer lastModified={when} "
                  f"text={dc.get('text')!r}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--package", default="app.storycam")
    ap.add_argument("--review-id", required=True)
    args = ap.parse_args()

    reply_text = (os.environ.get("REVIEW_REPLY_TEXT") or "").strip()
    if not reply_text:
        print("REVIEW_REPLY_TEXT is not set", file=sys.stderr)
        sys.exit(2)
    if len(reply_text) > MAX_REPLY_CHARS:
        print(f"reply text is {len(reply_text)} chars, Play cap is "
              f"{MAX_REPLY_CHARS}", file=sys.stderr)
        sys.exit(2)
    print(f"reply text ({len(reply_text)} chars): {reply_text!r}")

    from googleapiclient.errors import HttpError

    creds = load_service_account()
    service = build_service(creds)

    try:
        rev = service.reviews().list(
            packageName=args.package, maxResults=50).execute()
    except HttpError as exc:
        print(f"API ERROR (reviews.list): {exc}", file=sys.stderr)
        sys.exit(3)
    target = None
    for r in rev.get("reviews", []):
        if r.get("reviewId") == args.review_id:
            target = r
            break
    if target is None:
        print(f"review id {args.review_id} not in reviews.list "
              f"({len(rev.get('reviews', []))} returned)",
              file=sys.stderr)
        sys.exit(4)
    print("target review before reply:")
    print_review(target)

    for dc in developer_comments(target):
        if (dc.get("text") or "").strip() == reply_text:
            print("developer reply with this text already attached; "
                  "nothing to post (idempotent)")
            return
        print("note: a different developer reply already exists; "
              "posting replaces it")

    try:
        resp = service.reviews().reply(
            packageName=args.package, reviewId=args.review_id,
            body={"replyText": reply_text}).execute()
    except HttpError as exc:
        print(f"API ERROR (reviews.reply): {exc}", file=sys.stderr)
        sys.exit(3)
    print(f"reviews.reply response: {resp}")

    try:
        after = service.reviews().get(
            packageName=args.package,
            reviewId=args.review_id).execute()
    except HttpError as exc:
        print(f"API ERROR (reviews.get readback): {exc}",
              file=sys.stderr)
        sys.exit(3)
    print("target review after reply (readback):")
    print_review(after)
    attached = [dc for dc in developer_comments(after)
                if (dc.get("text") or "").strip() == reply_text]
    if not attached:
        print("READBACK FAILED: developer reply not attached",
              file=sys.stderr)
        sys.exit(4)
    print("OK: developer reply attached and read back")


if __name__ == "__main__":
    main()
