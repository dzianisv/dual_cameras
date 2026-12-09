#!/usr/bin/env python3
"""Turn ON the Auto-captions switch in the open Settings sheet.

The long-recording leg (issues #81 + #87) records with map ON and
captions ON — the exact stop path that can throw before the save
(_mapStopCapture() awaited inside the try in _stop(), before
Gal.putVideo). Captions on/off (_captions, main.dart) is in-memory
only: CameraSettings / camera_settings.json has no captions key, so
no settings-file preset can enable it. The UI toggle is the only
route (scratch run 43807173448 proved it works once).

The Settings sheet rebuilds continuously (issue #86), so a single
tap can miss: up to 3 attempts — re-dump, read the switch state,
tap via tools/emulator_tap.py when off, re-check. Exit 0 only when
the switch reads checked=true; exit 1 when it cannot be turned on,
so the leg fails loudly instead of silently running captions-off.

Usage (Settings sheet already open at the Captions section):
  python3 tools/enable_captions.py
"""
import subprocess
import sys
import time
import os
import xml.etree.ElementTree as ET

NEEDLE = "Auto-captions"
# OBSERVATION RULE (issue #155 R18, the R9 shape): a successful
# dump covered by the SYSTEM ANR dialog (exact text) observed the
# dialog, not the switch — "could not be turned on" may only be
# headlined after at least one successful dump that was not
# ANR-covered.
SYSTEM_ANR_TEXT = "Process system isn't responding"
UI_XML = "/tmp/ui-captions.xml"
MAX_ATTEMPTS = 3
DUMP_MAX_ATTEMPTS = 5
DUMP_RETRY_SLEEP_SECS = 4


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def switch_checked():
    """(checked, detail, anr_covered): checked state of the
    Auto-captions switch, or None if not found; anr_covered marks a
    successful dump that held the system ANR dialog instead of the
    app (the switch was not observed on that dump).

    A SwitchListTile exposes its title+subtitle as the Switch node's
    content-desc; prefer a node that actually carries a checked
    attribute (the Switch itself) over a plain text node.
    """
    # FRESHNESS RULE (runs 43842797586 + 43846063070, issue #79):
    # `uiautomator dump` exits 0 WITHOUT writing the file when it
    # cannot get idle state — the pull then fetches a STALE device
    # file and this reads a tree from before the sheet opened.
    # Delete both files first, so a dump that writes nothing fails
    # loudly here instead of silently serving a stale tree.
    # DUMP-RETRY RULE (issue #146): a dump FAILURE (non-zero exit
    # including the guest-memory SIGKILL 137, missing/empty pulled
    # file, unparseable XML) is not evidence the switch is absent,
    # so the dump itself retries up to DUMP_MAX_ATTEMPTS times,
    # logging each retry with its exit code, before the failure
    # reaches main's attempt loop (same treatment as
    # tools/emulator_tap.py).
    root = None
    for dump_attempt in range(1, DUMP_MAX_ATTEMPTS + 1):
        try:
            run(["adb", "shell", "rm", "-f", "/data/local/tmp/ui.xml"])
            try:
                os.remove(UI_XML)
            except FileNotFoundError:
                pass
            run(["adb", "shell", "uiautomator", "dump",
                 "/data/local/tmp/ui.xml"], check=True)
            run(["adb", "pull", "/data/local/tmp/ui.xml", UI_XML],
                check=True)
            if not os.path.exists(UI_XML) or os.path.getsize(UI_XML) == 0:
                raise subprocess.CalledProcessError(
                    1, ["adb", "pull", "/data/local/tmp/ui.xml", UI_XML],
                    output="pulled ui.xml is missing or empty")
            root = ET.parse(UI_XML).getroot()
            break
        except (subprocess.CalledProcessError, ET.ParseError,
                OSError) as e:
            code = getattr(e, "returncode", None)
            detail = (f"exit {code}" if code is not None
                      else f"{type(e).__name__}: {e}")
            if dump_attempt >= DUMP_MAX_ATTEMPTS:
                print(f"uiautomator dump failed: {detail} — giving "
                      f"up after {DUMP_MAX_ATTEMPTS} dump attempts")
                raise
            print(f"uiautomator dump failed: {detail} — dump retry "
                  f"{dump_attempt + 1}/{DUMP_MAX_ATTEMPTS} after "
                  f"{DUMP_RETRY_SLEEP_SECS} s")
            time.sleep(DUMP_RETRY_SLEEP_SECS)
    anr_covered = any(SYSTEM_ANR_TEXT in (n.get("text") or "")
                      or SYSTEM_ANR_TEXT in (n.get("content-desc") or "")
                      for n in root.iter("node"))
    matches = []
    for node in root.iter("node"):
        text = node.get("text") or ""
        desc = node.get("content-desc") or ""
        if text.startswith(NEEDLE) or desc.startswith(NEEDLE):
            matches.append(node)
    if not matches:
        return None, "not found in UI dump", anr_covered
    for node in matches:
        if node.get("checked") is not None:
            return node.get("checked"), (
                f"class={node.get('class')} "
                f"text={node.get('text')!r} "
                f"desc={node.get('content-desc')!r}"), anr_covered
    node = matches[0]
    return None, (f"matched node carries no checked state: "
                  f"class={node.get('class')} "
                  f"text={node.get('text')!r} "
                  f"desc={node.get('content-desc')!r}"), anr_covered


def main() -> int:
    successful_dumps = 0
    observed_dumps = 0
    # A tap that landed but was never followed by a non-ANR dump
    # observing the switch leaves the final state unknown: the tap
    # may have turned it ON behind the dialog (issue #155 R18).
    tap_unverified = False
    post_tap_blocker = None
    verified_tap_cycles = 0
    for attempt in range(1, MAX_ATTEMPTS + 1):
        try:
            checked, detail, anr_covered = switch_checked()
        except Exception as e:  # dump/parse failed — retry, sheet may be mid-rebuild
            print(f"CAPTIONS attempt {attempt}/{MAX_ATTEMPTS}: "
                  f"UI dump failed ({e})")
            if tap_unverified:
                post_tap_blocker = "dump"
            time.sleep(2)
            continue
        successful_dumps += 1
        if not anr_covered:
            observed_dumps += 1
            if checked is not None:
                if tap_unverified:
                    verified_tap_cycles += 1
                tap_unverified = False
        elif tap_unverified:
            post_tap_blocker = "anr"
        print(f"CAPTIONS attempt {attempt}/{MAX_ATTEMPTS}: "
              f"Auto-captions checked={checked} ({detail})"
              + (" [dump covered by system ANR dialog — switch "
                 "unobserved]" if anr_covered else ""))
        if checked == "true":
            print("CAPTIONS: Auto-captions is ON")
            return 0
        r = run([sys.executable, "tools/emulator_tap.py", NEEDLE])
        print(f"CAPTIONS: tap result (rc={r.returncode}): "
              f"{(r.stdout or '').strip()[-200:]}")
        if r.returncode == 0:
            tap_unverified = True
        time.sleep(2)
    if successful_dumps == 0:
        # No dump ever succeeded, so the switch state is unknown:
        # this is an emulator dump failure, not the issue #86
        # sheet-rebuild miss (issue #155, #146 Stage 5.6 finding B).
        print("CAPTIONS: DUMP FAILED — Auto-captions switch state "
              f"unknown after {MAX_ATTEMPTS} attempts (emulator dump "
              "failure, not issue #86)")
    elif observed_dumps == 0:
        # Every successful dump was covered by the system ANR
        # dialog: the switch was never observed (issue #155 R18;
        # ANR UNKNOWN marker, branched on by the smoke wrapper).
        print("CAPTIONS: ANR UNKNOWN — Auto-captions switch state "
              "unknown: system ANR dialog covered the screen on "
              "every successful dump (emulator failure, not "
              "issue #86)")
    elif tap_unverified and verified_tap_cycles == 0 and post_tap_blocker == "anr":
        print("CAPTIONS: ANR UNKNOWN — Auto-captions switch state "
              "unknown: switch was tapped but every later dump "
              "was covered by the system ANR dialog, so the "
              "post-tap state was never observed (emulator "
              "failure, not issue #86)")
    elif tap_unverified and verified_tap_cycles == 0:
        print("CAPTIONS: DUMP FAILED — Auto-captions switch state "
              "unknown: switch was tapped but no later dump "
              "observed it (emulator failure, not issue #86)")
    else:
        print("CAPTIONS: FAILED — Auto-captions switch could not be "
              f"turned on after {MAX_ATTEMPTS} attempts "
              "(see issue #86)")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
