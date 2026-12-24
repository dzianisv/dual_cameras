#!/usr/bin/env python3
"""Push StoryCam's Play listing text (title, short + full description,
en-US + ru-RU + es-ES + pt-BR + hi-IN + id + de-DE) from docs/play-listing.md via the Android
Publisher API (service account), no Console UI session needed.

Why this exists: the cloud-browser Play Console session signs out
unpredictably (2026-12-02 11:59 +07 it was out again), and the saved
password is stale by owner decision — never reset, never ask. The
service account already publishes releases for this app; listing
text is the same API surface (edits.listings). The source of truth
is docs/play-listing.md — this tool parses it, validates the Play
limits (title <= 30, short <= 80, full <= 4000 chars) and fails
before any API call if the text does not fit.

Flow: parse + validate -> edits.insert -> per language (en-US,
ru-RU, es-ES, pt-BR, hi-IN, id, de-DE): listings.update -> edits.validate -> edits.commit (sends
for review; if a review is already in progress Play may reject the
commit — the exact error is printed, the edit is discarded, and a
later retry is safe). After a successful commit, a fresh edit lists
the listings and is discarded, proving the committed state by API
readback.

Usage (service-account JSON via env, never via argv):
  PLAY_STORE_SERVICE_ACCOUNT_JSON='...' python3 tools/update_play_listing.py \
    --package app.storycam \
    --file docs/play-listing.md

  python3 tools/update_play_listing.py --dry-run   # parse + validate only

Details-only mode (lever 69): set the listing contact website
without touching listing text. edits.details.update is a
full-body PUT, so the current details are GET first and
contactEmail/contactPhone/defaultLanguage are preserved
verbatim; only contactWebsite changes.

  PLAY_STORE_SERVICE_ACCOUNT_JSON='...' python3 tools/update_play_listing.py \
    --package app.storycam --details-only \
    --contact-website https://dzianisv.github.io/dual_cameras/

Exit 0 only after commit + readback match. Exit 2 on parse /
validation failure (no API call made). Exit 3 on API HttpError.
Exit 4 on readback mismatch. Prints titles, shorts and lengths
(never any credential material).
"""

import argparse
import json
import os
import re
import sys
from pathlib import Path

SCOPES = ["https://www.googleapis.com/auth/androidpublisher"]
LANGUAGES = ["en-US", "ru-RU", "es-ES", "pt-BR", "hi-IN", "id", "de-DE"]

# Per-language markers in docs/play-listing.md:
# (title marker, short marker, full marker). Each full description
# runs to the next "\n---" separator or end of file.
SECTIONS = {
    "en-US": ("**Title", "**Short description", "**Full description:**"),
    "ru-RU": ("**Название", "**Краткое описание", "**Полное описание:**"),
    "es-ES": ("**Título", "**Descripción corta", "**Descripción completa:**"),
    # pt title marker carries the locale tag: bare "**Título" would
    # match the Spanish section first.
    "pt-BR": ("**Título (pt-BR", "**Descrição curta", "**Descrição completa:**"),
    "hi-IN": ("**शीर्षक (hi-IN", "**संक्षिप्त विवरण", "**पूर्ण विवरण:**"),
    "id": ("**Judul (id", "**Deskripsi singkat", "**Deskripsi lengkap:**"),
    "de-DE": ("**Titel (de-DE", "**Kurzbeschreibung",
              "**Vollständige Beschreibung:**"),
}


def fail_parse(message):
    print(f"PARSE/VALIDATION FAILED: {message}", file=sys.stderr)
    sys.exit(2)


def load_service_account():
    raw = (
        os.environ.get("PLAY_STORE_SERVICE_ACCOUNT_JSON", "")
        or os.environ.get("GOOGLE_PLAY_SERVICE_ACCOUNT_JSON", "")
    )
    if not raw.strip():
        print(
            "PLAY_STORE_SERVICE_ACCOUNT_JSON (or GOOGLE_PLAY_SERVICE_ACCOUNT_JSON) is not set",
            file=sys.stderr,
        )
        sys.exit(2)
    # JSON-object extraction: tolerate surrounding text/whitespace by
    # taking the outermost {...} span.
    start = raw.find("{")
    end = raw.rfind("}")
    candidate = raw[start : end + 1] if start != -1 and end > start else raw
    try:
        info = json.loads(candidate)
    except json.JSONDecodeError as exc:
        print(f"service-account env is not valid JSON: {exc}", file=sys.stderr)
        sys.exit(2)
    from google.oauth2 import service_account

    return service_account.Credentials.from_service_account_info(info, scopes=SCOPES)


def unwrap(block):
    """Unwrap a hard-wrapped markdown block: split on blank lines,
    join wrapped lines within a paragraph with single spaces (strip
    each line), rejoin paragraphs with blank lines."""
    paragraphs = re.split(r"\n\s*\n", block.strip())
    out = []
    for para in paragraphs:
        lines = [line.strip() for line in para.splitlines()]
        lines = [line for line in lines if line != ""]
        if lines:
            out.append(" ".join(lines))
    return "\n\n".join(out)


def title_after(text, marker):
    """Title text after the closing ** on the marker line, e.g.
    '**Title (28 chars):** StoryCam — Dual Camera Video'."""
    idx = text.find(marker)
    if idx == -1:
        fail_parse(f"missing marker {marker!r}")
    line_end = text.find("\n", idx)
    line = text[idx:] if line_end == -1 else text[idx:line_end]
    close = line.find("**", len(marker))
    if close == -1:
        fail_parse(f"title line for {marker!r} has no closing **: {line!r}")
    title = line[close + 2 :].strip()
    if not title:
        fail_parse(f"empty title after {marker!r}")
    return title


def short_after(text, marker):
    """First non-empty line after the marker line."""
    idx = text.find(marker)
    if idx == -1:
        fail_parse(f"missing marker {marker!r}")
    rest = text[idx:]
    lines = rest.splitlines()
    for line in lines[1:]:
        if line.strip():
            return line.strip()
    fail_parse(f"no short description line after {marker!r}")


def parse_listing(text):
    listings = {}
    for lang in LANGUAGES:
        title_marker, short_marker, full_marker = SECTIONS[lang]
        title = title_after(text, title_marker)
        short = short_after(text, short_marker)
        idx = text.find(full_marker)
        if idx == -1:
            fail_parse(f"missing marker {full_marker!r}")
        rest = text[idx + len(full_marker) :]
        sep = rest.find("\n---")
        full = unwrap(rest[:sep] if sep != -1 else rest)
        listings[lang] = {
            "title": title,
            "shortDescription": short,
            "fullDescription": full,
        }
    return listings


def validate(listings):
    for lang in LANGUAGES:
        item = listings[lang]
        for field, limit in (
            ("title", 30),
            ("shortDescription", 80),
            ("fullDescription", 4000),
        ):
            value = item[field]
            if not value:
                fail_parse(f"{lang} {field} is empty")
            if len(value) > limit:
                fail_parse(f"{lang} {field} is {len(value)} chars, limit is {limit}")


def report(listings):
    for lang in LANGUAGES:
        item = listings[lang]
        print(f"{lang} title ({len(item['title'])} chars): {item['title']}")
        print(f"{lang} short ({len(item['shortDescription'])} chars): {item['shortDescription']}")
        print(f"{lang} full ({len(item['fullDescription'])} chars)")



def run_details_only(args):
    """Set contactWebsite only (lever 69). GET-merge-preserve:
    details.update replaces the whole Details resource, so every
    other field is carried over from the live GET verbatim."""
    website = (args.contact_website or "").strip()
    if not website.startswith("https://") or " " in website:
        fail_parse(f"--contact-website must be an https URL: {website!r}")
    if args.dry_run:
        print(f"DRY RUN: would set contactWebsite={website!r}, "
              "no API calls made")
        return

    from googleapiclient.discovery import build
    from googleapiclient.errors import HttpError

    creds = load_service_account()
    service = build("androidpublisher", "v3", credentials=creds,
                    cache_discovery=False)

    edit_id = None
    committed = False
    before = {}
    try:
        edit = service.edits().insert(
            packageName=args.package, body={}).execute()
        edit_id = edit["id"]
        print(f"edit inserted: {edit_id}")

        before = service.edits().details().get(
            packageName=args.package, editId=edit_id).execute()
        print(f"details before: {before!r}")

        merged = {}
        for field in ("contactEmail", "contactPhone",
                      "defaultLanguage"):
            if before.get(field):
                merged[field] = before[field]
        merged["contactWebsite"] = website
        print(f"details update body: {merged!r}")

        service.edits().details().update(
            packageName=args.package, editId=edit_id,
            body=merged).execute()
        print("details updated in edit")

        service.edits().validate(
            packageName=args.package, editId=edit_id).execute()
        print("edit validated")

        result = service.edits().commit(
            packageName=args.package, editId=edit_id).execute()
        committed = True
        print(f"edit committed: {result.get('id')}")
    except HttpError as exc:
        print(f"API ERROR: {exc}", file=sys.stderr)
        sys.exit(3)
    finally:
        if edit_id is not None and not committed:
            try:
                service.edits().delete(
                    packageName=args.package,
                    editId=edit_id).execute()
                print(f"edit discarded: {edit_id}")
            except Exception as cleanup_exc:
                print(f"edit discard failed (non-fatal): "
                      f"{cleanup_exc}", file=sys.stderr)

    # Readback: fresh edit, get details, discard.
    try:
        verify = service.edits().insert(
            packageName=args.package, body={}).execute()
        vid = verify["id"]
        try:
            after = service.edits().details().get(
                packageName=args.package, editId=vid).execute()
            print(f"details readback: {after!r}")
        finally:
            service.edits().delete(
                packageName=args.package, editId=vid).execute()
            print("verification edit discarded")
    except HttpError as exc:
        print(f"READBACK API ERROR: {exc}", file=sys.stderr)
        sys.exit(3)

    ok = after.get("contactWebsite") == website
    for field in ("contactEmail", "contactPhone",
                  "defaultLanguage"):
        if (after.get(field) or "") != (before.get(field) or ""):
            print(f"readback {field}: CHANGED "
                  f"{before.get(field)!r} -> {after.get(field)!r}",
                  file=sys.stderr)
            ok = False
    if not ok:
        print("READBACK MISMATCH", file=sys.stderr)
        sys.exit(4)
    print("OK: contact website committed and verified by API "
          "readback, other contact fields unchanged")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--package", default="app.storycam")
    ap.add_argument("--file", default="docs/play-listing.md")
    ap.add_argument("--dry-run", action="store_true", help="parse + validate + print only, no API calls")
    ap.add_argument("--details-only", action="store_true",
                    help="set listing contact website only, "
                         "listing text untouched (lever 69)")
    ap.add_argument("--contact-website", default="",
                    help="https URL for --details-only")
    args = ap.parse_args()

    if args.details_only:
        run_details_only(args)
        return

    path = Path(args.file)
    if not path.is_file():
        fail_parse(f"listing file not found: {path}")
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        fail_parse(f"cannot read {path}: {exc}")

    listings = parse_listing(text)
    validate(listings)
    report(listings)

    if args.dry_run:
        print("DRY RUN: parse + validation OK, no API calls made")
        return

    from googleapiclient.discovery import build
    from googleapiclient.errors import HttpError

    creds = load_service_account()
    service = build("androidpublisher", "v3", credentials=creds, cache_discovery=False)

    edit_id = None
    committed = False
    try:
        edit = service.edits().insert(packageName=args.package, body={}).execute()
        edit_id = edit["id"]
        print(f"edit inserted: {edit_id}")

        for lang in LANGUAGES:
            item = listings[lang]
            service.edits().listings().update(
                packageName=args.package,
                editId=edit_id,
                language=lang,
                body={
                    "language": lang,
                    "title": item["title"],
                    "shortDescription": item["shortDescription"],
                    "fullDescription": item["fullDescription"],
                },
            ).execute()
            print(f"{lang}: listing updated in edit")

        service.edits().validate(packageName=args.package, editId=edit_id).execute()
        print("edit validated")

        result = service.edits().commit(packageName=args.package, editId=edit_id).execute()
        committed = True
        print(f"edit committed: {result.get('id')}")
    except HttpError as exc:
        print(f"API ERROR: {exc}", file=sys.stderr)
        sys.exit(3)
    finally:
        # Discard the edit on any failure path; after a successful
        # commit the edit no longer exists, so deleting is unsafe.
        if edit_id is not None and not committed:
            try:
                service.edits().delete(packageName=args.package, editId=edit_id).execute()
                print(f"edit discarded: {edit_id}")
            except Exception as cleanup_exc:  # best-effort cleanup only
                print(f"edit discard failed (non-fatal): {cleanup_exc}", file=sys.stderr)

    # Readback: fresh edit, list, discard.
    try:
        verify = service.edits().insert(packageName=args.package, body={}).execute()
        vid = verify["id"]
        try:
            resp = service.edits().listings().list(
                packageName=args.package, editId=vid
            ).execute()
            live = {entry.get("language"): entry for entry in resp.get("listings", [])}
            ok = True
            for lang in LANGUAGES:
                entry = live.get(lang)
                if entry is None:
                    print(f"readback {lang}: MISSING", file=sys.stderr)
                    ok = False
                    continue
                title = entry.get("title", "")
                short = entry.get("shortDescription", "")
                full = entry.get("fullDescription", "")
                print(f"readback {lang} title ({len(title)} chars): {title}")
                print(f"readback {lang} short ({len(short)} chars): {short}")
                print(f"readback {lang} full ({len(full)} chars)")
                want = listings[lang]
                if (
                    title != want["title"]
                    or short != want["shortDescription"]
                    or full != want["fullDescription"]
                ):
                    print(f"readback {lang}: MISMATCH vs {args.file}", file=sys.stderr)
                    ok = False
        finally:
            service.edits().delete(packageName=args.package, editId=vid).execute()
            print("verification edit discarded")
    except HttpError as exc:
        print(f"READBACK API ERROR: {exc}", file=sys.stderr)
        sys.exit(3)

    if not ok:
        print("READBACK MISMATCH", file=sys.stderr)
        sys.exit(4)
    print("OK: listing text committed and verified by API readback")


if __name__ == "__main__":
    main()
