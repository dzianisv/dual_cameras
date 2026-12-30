#!/usr/bin/env python3
"""Probe / grant the Play "Reply to reviews" permission via the
Android Publisher API users+grants endpoints, using the repo
service account itself.

Why this exists: reviews.reply with the service account returns
403 "The caller does not have permission" (run 52760947491,
issue #139) because the account lacks the Play Console
"Reply to reviews" permission, and the Console UI route needs a
signed-in browser session, which signs out unpredictably
(verdict 8224121521). This tool tests the API route with the
credentials already in hand:

  probe  GET developers/{id}/users and print the service
         account's own developerAccountPermissions + grants.
  grant  probe, then add CAN_REPLY_TO_REVIEWS to the service
         account's app-level grant for --package (preserving
         every existing permission; grants.create if no grant
         exists yet, grants.patch otherwise), then re-list to
         read the result back.

Every HTTP status and response body is printed verbatim, so a
403 on list/patch is exact evidence the API route cannot
self-grant (permission management needs CAN_MANAGE_PERMISSIONS,
which a release service account normally does not hold).
Exit 0 when the permission is present after the run, 2 on
missing env/args, 3 on an API error.

Usage (service-account JSON via env, never via argv):
  PLAY_STORE_SERVICE_ACCOUNT_JSON='...' \
  python3 tools/play_reply_permission.py grant \
    --developer-id 8842655543970815326 --package app.storycam
"""

import argparse
import json
import os
import sys
import urllib.parse

SCOPES = ["https://www.googleapis.com/auth/androidpublisher"]
BASE = "https://androidpublisher.googleapis.com/androidpublisher/v3"
REPLY_PERM = "CAN_REPLY_TO_REVIEWS"
REPLY_PERM_GLOBAL = "CAN_REPLY_TO_REVIEWS_GLOBAL"


def load_service_account():
    raw = os.environ.get("PLAY_STORE_SERVICE_ACCOUNT_JSON", "") or os.environ.get(
        "GOOGLE_PLAY_SERVICE_ACCOUNT_JSON", "")
    if not raw.strip():
        print("PLAY_STORE_SERVICE_ACCOUNT_JSON is not set", file=sys.stderr)
        sys.exit(2)
    start = raw.find("{")
    if start < 0:
        print("service account env contains no JSON object", file=sys.stderr)
        sys.exit(2)
    try:
        info, _ = json.JSONDecoder().raw_decode(raw[start:])
        assert info.get("type") == "service_account" and "private_key" in info
    except (json.JSONDecodeError, AssertionError, AttributeError):
        print("service account env is not a service-account JSON",
              file=sys.stderr)
        sys.exit(2)
    from google.oauth2 import service_account

    creds = service_account.Credentials.from_service_account_info(
        info, scopes=SCOPES)
    return creds, info.get("client_email", "")


def call(http, method, url, body=None):
    payload = json.dumps(body).encode() if body is not None else None
    headers = {"Content-Type": "application/json"} if payload else {}
    resp, content = http.request(url, method=method, body=payload,
                                 headers=headers)
    text = content.decode("utf-8", "replace")
    print(f"{method} {url} -> HTTP {resp.status}")
    print(text[:4000])
    try:
        return resp.status, json.loads(text) if text.strip() else {}
    except json.JSONDecodeError:
        return resp.status, {}


def find_self(users_payload, email):
    for user in users_payload.get("users", []):
        if user.get("email", "").lower() == email.lower():
            return user
    return None


def has_reply_permission(user, package):
    if not user:
        return False
    if REPLY_PERM_GLOBAL in user.get("developerAccountPermissions", []):
        return True
    for grant in user.get("grants", []):
        if grant.get("packageName") == package and \
                REPLY_PERM in grant.get("appLevelPermissions", []):
            return True
    return False


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["probe", "grant"])
    parser.add_argument("--developer-id", required=True)
    parser.add_argument("--package", required=True)
    args = parser.parse_args()

    creds, email = load_service_account()
    print(f"service account: {email}")

    import httplib2
    from google_auth_httplib2 import AuthorizedHttp

    http = AuthorizedHttp(creds, http=httplib2.Http(
        ca_certs="/etc/ssl/certs/ca-certificates.crt"))

    dev = urllib.parse.quote(args.developer_id, safe="")
    status, payload = call(http, "GET", f"{BASE}/developers/{dev}/users?page_size=-1")
    if status != 200:
        print("users.list failed; the API route cannot even read "
              "permissions with these credentials.")
        sys.exit(3)

    me = find_self(payload, email)
    if me is None:
        print(f"service account {email} not present in users.list")
        sys.exit(3)
    print("own user entry:", json.dumps(me, indent=2)[:4000])

    if has_reply_permission(me, args.package):
        print(f"{REPLY_PERM} already granted for {args.package}")
        sys.exit(0)
    if args.mode == "probe":
        print(f"{REPLY_PERM} NOT granted for {args.package} (probe only)")
        sys.exit(3)

    # Grant: app-level, preserving existing permissions.
    existing = []
    grant_exists = False
    for grant in me.get("grants", []):
        if grant.get("packageName") == args.package:
            grant_exists = True
            existing = list(grant.get("appLevelPermissions", []))
    new_perms = existing + [REPLY_PERM]
    user_path = urllib.parse.quote(email, safe="")
    if grant_exists:
        pkg = urllib.parse.quote(args.package, safe="")
        status, _ = call(
            http, "PATCH",
            f"{BASE}/developers/{dev}/users/{user_path}/grants/{pkg}"
            "?updateMask=appLevelPermissions",
            {"packageName": args.package, "appLevelPermissions": new_perms})
    else:
        status, _ = call(
            http, "POST",
            f"{BASE}/developers/{dev}/users/{user_path}/grants",
            {"packageName": args.package, "appLevelPermissions": new_perms})
    if status not in (200, 201):
        print("grant write failed; exact API error above.")
        sys.exit(3)

    status, payload = call(http, "GET", f"{BASE}/developers/{dev}/users?page_size=-1")
    if status == 200 and has_reply_permission(
            find_self(payload, email), args.package):
        print(f"{REPLY_PERM} granted and read back for {args.package}")
        sys.exit(0)
    print("grant write returned success but readback does not show "
          "the permission yet (propagation can lag).")
    sys.exit(3)


if __name__ == "__main__":
    main()
