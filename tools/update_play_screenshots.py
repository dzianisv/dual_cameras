#!/usr/bin/env python3
"""Replace StoryCam's Play listing phone screenshots via the Android
Publisher API (service account), no Console UI session needed.

Why this exists: the cloud-browser Play Console session signs out
unpredictably (2026-12-02 11:59 +07 it was out again), and the saved
password is stale by owner decision — never reset, never ask. The
service account already publishes releases for this app; listing
images are the same API surface (edits.images).

Flow: edits.insert -> per language (en-US, ru-RU, es-ES, pt-BR, hi-IN, id, de-DE): list current
phoneScreenshots, delete all, upload the 8 cards in order, list
again; then replace the featureGraphic with
docs/play-assets/storycam-feature-graphic-1024x500.png (issue #276:
previously Console-only, so a rebuilt graphic in the repo never
reached the live listing) -> edits.validate -> edits.commit
(sends for review; if a review is already in progress Play may
reject the commit — the exact error is printed and the edit is
left open for a later retry).
After a successful commit, a fresh edit lists the images
(screenshots + feature graphic) and is discarded, proving the
committed state by API readback.

Usage (service-account JSON via env, never via argv):
  PLAY_STORE_SERVICE_ACCOUNT_JSON='...' python3 tools/update_play_screenshots.py \
    --package app.storycam

--dir defaults to the bundle named by
docs/play-assets/screenshots/CURRENT (bump that pointer in the same
PR that pushes a new bundle).

Exit 0 only after commit + readback. Prints image ids, sha1s and
urls (never any credential material).
"""

import argparse
import hashlib
import json
import os
import sys
from pathlib import Path

SCOPES = ["https://www.googleapis.com/auth/androidpublisher"]
LANGUAGES = [("en-US", "en"), ("ru-RU", "ru"), ("es-ES", "es"),
             ("pt-BR", "pt"), ("hi-IN", "hi"), ("id", "id"),
             ("de-DE", "de")]


def load_service_account():
    raw = os.environ.get("PLAY_STORE_SERVICE_ACCOUNT_JSON", "")
    if not raw.strip():
        print("PLAY_STORE_SERVICE_ACCOUNT_JSON is not set", file=sys.stderr)
        sys.exit(2)
    try:
        info = json.loads(raw)
    except json.JSONDecodeError as exc:
        print(f"PLAY_STORE_SERVICE_ACCOUNT_JSON is not valid JSON: {exc}", file=sys.stderr)
        sys.exit(2)
    from google.oauth2 import service_account

    return service_account.Credentials.from_service_account_info(info, scopes=SCOPES)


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


def feature_graphic_path():
    return (Path(__file__).resolve().parent.parent
            / "docs" / "play-assets"
            / "storycam-feature-graphic-1024x500.png")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--package", default="app.storycam")
    ap.add_argument("--dir", default="",
                    help="cards dir (default: bundle named by "
                         "docs/play-assets/screenshots/CURRENT)")
    args = ap.parse_args()

    cards_dir = resolve_cards_dir(args.dir)
    print(f"cards dir: {cards_dir}")

    fg_path = feature_graphic_path()
    if not fg_path.is_file():
        print(f"missing feature graphic: {fg_path}", file=sys.stderr)
        sys.exit(2)
    fg_sha = sha1_of(fg_path)
    print(f"feature graphic: {fg_path.name}:{fg_sha[:12]}")

    expected = {}
    for lang, suffix in LANGUAGES:
        files = [cards_dir / f"{i:02d}-{suffix}.png" for i in range(1, 9)]
        for f in files:
            if not f.is_file():
                print(f"missing card file: {f}", file=sys.stderr)
                sys.exit(2)
        expected[lang] = [(str(f), sha1_of(f)) for f in files]
        print(f"{lang}: " + ", ".join(f"{f.name}:{s[:12]}" for f, s in
                                      [(Path(p), s) for p, s in expected[lang]]))

    from googleapiclient.discovery import build
    from googleapiclient.errors import HttpError
    from googleapiclient.http import MediaFileUpload

    creds = load_service_account()
    service = build("androidpublisher", "v3", credentials=creds, cache_discovery=False)

    edit = service.edits().insert(packageName=args.package, body={}).execute()
    edit_id = edit["id"]
    print(f"edit inserted: {edit_id}")

    try:
        for lang, _ in LANGUAGES:
            current = list_images(service, args.package, edit_id, lang)
            print(f"{lang}: {len(current)} existing phone screenshots")
            for img in current:
                service.edits().images().delete(
                    packageName=args.package, editId=edit_id, language=lang,
                    imageType="phoneScreenshots", imageId=img["id"]).execute()
                print(f"{lang}: deleted {img['id']}")
            for path, _sha in expected[lang]:
                media = MediaFileUpload(path, mimetype="image/png", resumable=False)
                resp = service.edits().images().upload(
                    packageName=args.package, editId=edit_id, language=lang,
                    imageType="phoneScreenshots", media_body=media).execute()
                img = resp.get("image", {})
                print(f"{lang}: uploaded {Path(path).name} -> id {img.get('id')} "
                      f"sha1 {str(img.get('sha1'))[:12]}")
            after = list_images(service, args.package, edit_id, lang)
            print(f"{lang}: {len(after)} screenshots in edit after upload")

            current_fg = list_images(service, args.package, edit_id,
                                     lang, "featureGraphic")
            for img in current_fg:
                service.edits().images().delete(
                    packageName=args.package, editId=edit_id,
                    language=lang, imageType="featureGraphic",
                    imageId=img["id"]).execute()
                print(f"{lang}: deleted feature graphic {img['id']}")
            media = MediaFileUpload(str(fg_path), mimetype="image/png",
                                    resumable=False)
            resp = service.edits().images().upload(
                packageName=args.package, editId=edit_id, language=lang,
                imageType="featureGraphic", media_body=media).execute()
            img = resp.get("image", {})
            print(f"{lang}: uploaded feature graphic -> id "
                  f"{img.get('id')} sha1 {str(img.get('sha1'))[:12]}")

        service.edits().validate(packageName=args.package, editId=edit_id).execute()
        print("edit validated")
        try:
            committed = service.edits().commit(
                packageName=args.package, editId=edit_id).execute()
        except HttpError as exc:
            print(f"COMMIT FAILED (edit {edit_id} left open): {exc}", file=sys.stderr)
            sys.exit(3)
        print(f"edit committed: {committed.get('id')}")
    except HttpError as exc:
        print(f"API ERROR (edit {edit_id} left open): {exc}", file=sys.stderr)
        sys.exit(3)

    # Readback: fresh edit, list, discard.
    verify = service.edits().insert(packageName=args.package, body={}).execute()
    vid = verify["id"]
    ok = True
    for lang, _ in LANGUAGES:
        imgs = list_images(service, args.package, vid, lang)
        got = [str(i.get("sha1")) for i in imgs]
        want = [s for _p, s in expected[lang]]
        match = got == want
        ok = ok and match
        print(f"readback {lang}: {len(imgs)} images, sha1 order match: {match}")
        for i in imgs:
            print(f"  {i.get('id')} sha1 {str(i.get('sha1'))[:12]} {i.get('url')}")
        fg_imgs = list_images(service, args.package, vid, lang,
                              "featureGraphic")
        fg_got = [str(i.get("sha1")) for i in fg_imgs]
        fg_match = fg_got == [fg_sha]
        ok = ok and fg_match
        print(f"readback {lang}: feature graphic sha1 match: "
              f"{fg_match} ({fg_got})")
    service.edits().delete(packageName=args.package, editId=vid).execute()
    print("verification edit discarded")
    if not ok:
        print("READBACK MISMATCH", file=sys.stderr)
        sys.exit(4)
    print("OK: screenshots committed and verified by API readback")


if __name__ == "__main__":
    main()
