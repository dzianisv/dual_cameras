#!/usr/bin/env python3
"""Assert the Android share sheet (chooser) is open on the emulator,
or that the last-video popup menu shows its items (issue #50).

Usage:
  python3 tools/assert_share_chooser.py          # chooser mode
  python3 tools/assert_share_chooser.py --menu   # menu mode

Chooser mode: run after tapping 'Share' in the screenshots workflow
(issue #14). Dumps the UI hierarchy (retried: the chooser's first cold
start on the slow CI emulator can take several seconds) and checks for
the chooser by any of:
  - any node from the system resolver package
    (com.android.intentresolver) — the chooser window itself;
  - the chooser title passed to Intent.createChooser ("Share video")
    in a node's text or content-description, on a node that is NOT
    the app's own (see below);
  - the empty-state text "No apps can perform this action" (bare
    emulator image, zero apps accept video/mp4), likewise off-app.
Any one proves the chooser opened without crashing the app; a target
list is NOT required (intent resolution matches action + type only,
not EXTRA_STREAM, so this check proves the intent fired — it does NOT
prove the video was attached; only the owner's real-phone test proves
that).

Menu mode (issue #50): run after tapping 'Last video' in the
screenshots workflow, while the popup menu is open. Dumps the UI
hierarchy (retried: the menu animates in) and checks that the menu
items 'Open', 'Delete' and 'Share' are all present as text or
content-desc nodes. The menu is the app's own overlay, so unlike the
chooser checks these nodes ARE expected in the app.storycam package.
Exits 1 when any item is missing, so the workflow fails loudly.

FALSE-POSITIVE RULE (run 43569645665): the app's own Share button
used to carry the semantics label "Share video" (required by the #14
design), so a bare title match fired on the app's own camera screen
with no chooser open at all. That button is gone in #50 — the
false-positive path disappeared with it — but the title/empty-state
signals still only count on nodes whose package is NOT app.storycam;
the resolver package is the primary signal.

NOTE: Flutter nodes expose their labels as content-description with
EMPTY text (see the emulator_tap.py 'Share' candidates), so this
script reads text AND content-desc — a text-only check sees nothing
on a pure-Flutter screen and would false-fail.

Prints every visible text / content-desc (with package) so the CI
log records the actual share-target list the chooser showed (or that
it was empty). On failure it also prints the app's status line (a
failed share surfaces as 'Could not open share sheet...' in the
status text) and the native Share log lines, so the log distinguishes
a real share defect from a slow chooser. Exits 1 when the chooser is
not visible, so the workflow fails loudly.
"""

import os
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

TITLE = "Share video"
EMPTY = "No apps can perform this action"
# OBSERVATION RULE (issue #155 R16, the R9 shape): a successful
# dump covered by the SYSTEM ANR dialog (exact text) observed the
# dialog, not the menu/chooser — absence may only be headlined
# after at least one successful dump that was not ANR-covered.
SYSTEM_ANR_TEXT = "Process system isn't responding"
RESOLVER = "intentresolver"
APP_PACKAGE = "app.storycam"
ATTEMPTS = 3
RETRY_SLEEP_S = 3
# Issue #50: the last-video popup menu items on Android, in order.
MENU_ITEMS = ("Open", "Delete", "Share")


DUMP_MAX_ATTEMPTS = 5
DUMP_RETRY_SLEEP_SECS = 4


def dump_ui() -> ET.Element:
    """One UI dump, with the dump-retry treatment of
    tools/emulator_tap.py (issue #146): a dump FAILURE (non-zero
    exit including the guest-memory SIGKILL 137, missing/empty
    pulled file, unparseable XML) is not evidence the chooser/menu
    is absent, so the dump itself retries up to DUMP_MAX_ATTEMPTS
    times, logging each retry with its exit code, before the
    failure reaches the callers' ATTEMPTS loop. Both files are
    deleted first (FRESHNESS RULE, runs 43842797586 + 43846063070):
    a dump that cannot get idle state exits 0 without writing, and
    the pull must never serve a stale tree. A dump that fails all
    attempts raises, failing the run loudly."""
    for dump_attempt in range(1, DUMP_MAX_ATTEMPTS + 1):
        try:
            subprocess.run(["adb", "shell", "rm", "-f",
                            "/data/local/tmp/ui.xml"],
                           capture_output=True)
            try:
                os.remove("/tmp/ui.xml")
            except FileNotFoundError:
                pass
            subprocess.run(
                ["adb", "shell", "uiautomator", "dump",
                 "/data/local/tmp/ui.xml"],
                check=True,
                capture_output=True,
            )
            subprocess.run(
                ["adb", "pull", "/data/local/tmp/ui.xml", "/tmp/ui.xml"],
                check=True,
                capture_output=True,
            )
            if (not os.path.exists("/tmp/ui.xml")
                    or os.path.getsize("/tmp/ui.xml") == 0):
                raise subprocess.CalledProcessError(
                    1, ["adb", "pull", "/data/local/tmp/ui.xml",
                        "/tmp/ui.xml"],
                    output="pulled ui.xml is missing or empty")
            return ET.parse("/tmp/ui.xml").getroot()
        except (subprocess.CalledProcessError, ET.ParseError,
                OSError) as e:
            code = getattr(e, "returncode", None)
            detail = (f"exit {code}" if code is not None
                      else f"{type(e).__name__}: {e}")
            if dump_attempt >= DUMP_MAX_ATTEMPTS:
                print(f"uiautomator dump failed: {detail} — giving "
                      f"up after {DUMP_MAX_ATTEMPTS} dump attempts")
                if isinstance(e, subprocess.CalledProcessError):
                    raise
                raise subprocess.CalledProcessError(
                    1, ["adb", "shell", "uiautomator", "dump",
                        "/data/local/tmp/ui.xml"]) from e
            print(f"uiautomator dump failed: {detail} — dump retry "
                  f"{dump_attempt + 1}/{DUMP_MAX_ATTEMPTS} after "
                  f"{DUMP_RETRY_SLEEP_SECS} s")
            time.sleep(DUMP_RETRY_SLEEP_SECS)


def anr_covered(root: ET.Element) -> bool:
    """True when the dump holds the system ANR dialog (exact text):
    the dump succeeded but observed the dialog, not the app."""
    return any(SYSTEM_ANR_TEXT in (n.get("text") or "")
               or SYSTEM_ANR_TEXT in (n.get("content-desc") or "")
               for n in root.iter("node"))


def collect_nodes(root: ET.Element) -> tuple[list[str], list[str], list[tuple[str, str, str]]]:
    texts: list[str] = []
    descs: list[str] = []
    entries: list[tuple[str, str, str]] = []
    for node in root.iter("node"):
        text = (node.get("text") or "").strip()
        desc = (node.get("content-desc") or "").strip()
        package = node.get("package") or ""
        if text or desc:
            entries.append((package, text, desc))
        if text:
            texts.append(text)
        if desc:
            descs.append(desc)
    return texts, descs, entries


def main_menu() -> int:
    """Issue #50: assert the last-video popup menu shows Open / Delete /
    Share (Android). The menu is the app's own overlay, so the items are
    expected in the app.storycam package."""
    entries: list[tuple[str, str, str]] = []
    missing = list(MENU_ITEMS)
    successful_dumps = 0
    observed_dumps = 0
    dump_failures = 0
    for attempt in range(1, ATTEMPTS + 1):
        try:
            root = dump_ui()
        except subprocess.CalledProcessError as e:
            dump_failures += 1
            print(f"attempt {attempt}/{ATTEMPTS}: dump failed "
                  f"(exit {e.returncode}) after dump retries")
            if attempt < ATTEMPTS:
                time.sleep(RETRY_SLEEP_S)
            continue
        successful_dumps += 1
        texts, descs, entries = collect_nodes(root)
        seen = set(texts) | set(descs)
        missing = [item for item in MENU_ITEMS if item not in seen]
        if not missing:
            print("MENU NODES (package | text | content-desc):")
            for package, text, desc in entries:
                print(f"  - {package} | {text!r} | {desc!r}")
            print(f"LAST-VIDEO MENU OPEN: {list(MENU_ITEMS)} all present")
            return 0
        if anr_covered(root):
            print(f"attempt {attempt}/{ATTEMPTS}: dump covered by "
                  f"system ANR dialog — menu state unobserved")
        else:
            observed_dumps += 1
            print(f"attempt {attempt}/{ATTEMPTS}: menu missing {missing}")
        if attempt < ATTEMPTS:
            time.sleep(RETRY_SLEEP_S)
    print("MENU NODES (package | text | content-desc):")
    for package, text, desc in entries:
        print(f"  - {package} | {text!r} | {desc!r}")
    if successful_dumps == 0:
        # Distinguish infrastructure failure from a genuinely absent
        # menu: no dump ever succeeded, so menu presence is unknown.
        print(f"MENU DUMP FAILED: uiautomator dump failed on all "
              f"{ATTEMPTS} attempts after dump retries - menu "
              f"presence unknown")
    elif observed_dumps == 0:
        # Every successful dump was ANR-covered: the menu was never
        # observed, so absence may not be headlined (issue #155 R16).
        print(f"MENU ANR UNKNOWN: system ANR dialog covered the "
              f"screen on every successful dump - menu presence "
              f"unknown behind it (emulator failure, not a menu "
              f"verdict)")
    else:
        print(f"MENU NOT FOUND: missing {missing} after "
              f"{successful_dumps} successful dumps "
              f"({dump_failures} dump failures)")
    return 1


def main() -> int:
    found = None
    texts: list[str] = []
    descs: list[str] = []
    entries: list[tuple[str, str, str]] = []
    successful_dumps = 0
    observed_dumps = 0
    dump_failures = 0
    for attempt in range(1, ATTEMPTS + 1):
        try:
            root = dump_ui()
        except subprocess.CalledProcessError as e:
            dump_failures += 1
            print(f"attempt {attempt}/{ATTEMPTS}: dump failed "
                  f"(exit {e.returncode}) after dump retries")
            if attempt < ATTEMPTS:
                time.sleep(RETRY_SLEEP_S)
            continue
        successful_dumps += 1
        if not anr_covered(root):
            observed_dumps += 1
        texts = []
        descs = []
        entries = []
        resolver_seen = False
        off_app_title = False
        off_app_empty = False
        for node in root.iter("node"):
            text = (node.get("text") or "").strip()
            desc = (node.get("content-desc") or "").strip()
            package = node.get("package") or ""
            if text or desc:
                entries.append((package, text, desc))
            if text:
                texts.append(text)
            if desc:
                descs.append(desc)
            if RESOLVER in package:
                resolver_seen = True
            if package != APP_PACKAGE:
                if TITLE in (text, desc):
                    off_app_title = True
                if EMPTY in (text, desc):
                    off_app_empty = True
        if resolver_seen:
            found = "system resolver window present"
            break
        if off_app_title:
            found = f"chooser title {TITLE!r} present off-app"
            break
        if off_app_empty:
            found = f"chooser open with no targets: {EMPTY!r} present off-app"
            break
        if anr_covered(root):
            print(f"attempt {attempt}/{ATTEMPTS}: dump covered by "
                  f"system ANR dialog — chooser state unobserved")
        else:
            print(f"attempt {attempt}/{ATTEMPTS}: chooser not visible yet")
        if attempt < ATTEMPTS:
            time.sleep(RETRY_SLEEP_S)
    print("SHARE CHOOSER NODES (package | text | content-desc):")
    for package, text, desc in entries:
        print(f"  - {package} | {text!r} | {desc!r}")
    if found:
        print(f"CHOOSER OPEN: {found}")
        return 0
    if successful_dumps == 0:
        # Distinguish infrastructure failure from a genuinely absent
        # chooser: no dump ever succeeded, so chooser presence is
        # unknown - do not report it as NOT FOUND.
        print(f"CHOOSER DUMP FAILED: uiautomator dump failed on all "
              f"{ATTEMPTS} attempts after dump retries - chooser "
              f"presence unknown")
        print("DIAGNOSIS: every dump failed (see dump retry lines "
              "above); this is an emulator/dump failure, not proof "
              "the share call failed.")
    elif observed_dumps == 0:
        # Every successful dump was ANR-covered: the chooser was
        # never observed, so absence may not be headlined (#155 R16).
        print(f"CHOOSER ANR UNKNOWN: system ANR dialog covered "
              f"the screen on every successful dump - chooser "
              f"presence unknown behind it (emulator failure, not "
              f"a share verdict)")
        print("DIAGNOSIS: every successful dump was covered by "
              "the system ANR dialog; this is an emulator "
              "failure, not proof the share call failed.")
    else:
        print(
            f"CHOOSER NOT FOUND: no {RESOLVER!r} window, no off-app "
            f"{TITLE!r}, no off-app {EMPTY!r} after "
            f"{successful_dumps} successful dumps "
            f"({dump_failures} dump failures)"
        )
    if observed_dumps and any("Could not open share sheet" in d for d in descs):
        print("DIAGNOSIS: app status reports the share call FAILED "
              "(native ShareChannel error) — real defect, not timing.")
    elif observed_dumps:
        print("DIAGNOSIS: no share-failure status visible; the chooser "
              "never appeared — check the Share log lines below.")
    logcat = subprocess.run(
        ["adb", "logcat", "-d", "-s", "Share"],
        capture_output=True,
        text=True,
    )
    print("LOGCAT (tag Share):")
    print(logcat.stdout or "(no Share lines)")
    return 1


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--menu":
        raise SystemExit(main_menu())
    raise SystemExit(main())
