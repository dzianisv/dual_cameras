#!/usr/bin/env python3
"""Assert the app is on the camera screen, tolerating a transient
SYSTEM ANR dialog (issue #146).

Usage:
  python3 tools/assert_camera_screen.py <ui-dump-path>

Dumps the uiautomator hierarchy to <ui-dump-path> (and a copy named
by its basename in the working directory, for artifact upload) and
passes when 'Start recording' is present in the dump. Up to 4 dumps
are taken. When a dump is the exact system ANR dialog ("Process
system isn't responding"), its Wait button (resource-id
android:id/aerr_wait) is tapped at its bounds centre and the
hierarchy is re-dumped, at most 3 dismissals — the loaded CI
emulator's system process can ANR under load and its dialog covers
the whole hierarchy while the app sits alive on the camera screen
behind it (gate run 48242760159 attempt 2, resume-after-1.png).

An APP ANR dialog is never dismissed: only the exact system dialog
is tapped, so app-locked detection (#81) is unchanged. A genuine
not-on-camera-screen state (fresh restart, wrong package, launcher)
has no system ANR dialog to dismiss and exhausts the attempts.

This lives in Python, not as shell functions in the workflow script:
android-emulator-runner executes each `script:` line as a separate
`sh -c`, so a multi-line function definition is a syntax error on
its first line and the step dies before adb install (Stage 4 FAIL,
PR #147 comment 7543565907; the workflow header's 2026-11-14 rule:
no variables, no functions, no multi-line shell constructs). Every
call site is therefore ONE self-contained line:
  python3 tools/assert_camera_screen.py /tmp/ui-resume.xml

Exit 0: camera screen confirmed. Exit 1: not confirmed after the
attempts — the verdict line distinguishes a genuine not-on-camera-
screen state from a DUMP FAILED exhaustion (no dump ever succeeded,
so the screen state is unknown; issue #155) and from an ANR UNKNOWN
exhaustion (every successful dump was covered by the system ANR
dialog, so the screen state behind it is unknown). Exit 2: bad usage.
"""

import os
import shutil
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

SYSTEM_ANR_TEXT = "Process system isn't responding"
WAIT_RESOURCE_ID = "android:id/aerr_wait"
CAMERA_MARKER = "Start recording"
MAX_DUMPS = 4
MAX_DISMISSALS = 3
DEVICE_DUMP = "/data/local/tmp/ui.xml"


def dump_ui(path):
    """One uiautomator dump to `path`, mirroring the workflow's other
    dumps: delete the device file and the local file first so a dump
    that writes nothing fails loudly instead of serving a stale tree,
    dump to /data/local/tmp (the emulator sdcard is not mounted when
    the workflow runs), pull, and copy to the basename in the working
    directory for artifact upload. Returns True on success."""
    subprocess.run(["adb", "shell", "rm", "-f", DEVICE_DUMP],
                   capture_output=True)
    try:
        os.remove(path)
    except OSError:
        pass
    dump = subprocess.run(
        ["adb", "shell", "uiautomator", "dump", DEVICE_DUMP],
        capture_output=True, text=True)
    if dump.returncode != 0:
        print(f"assert_camera_screen: uiautomator dump failed "
              f"(exit {dump.returncode}): "
              f"{(dump.stdout + dump.stderr).strip()}")
        return False
    pull = subprocess.run(["adb", "pull", DEVICE_DUMP, path],
                          capture_output=True, text=True)
    if pull.returncode != 0:
        print(f"assert_camera_screen: adb pull failed "
              f"(exit {pull.returncode}): "
              f"{(pull.stdout + pull.stderr).strip()}")
        return False
    # A pulled file that is empty or unreadable is no observation at
    # all — the workflow's inline dump loops require `test -s` for
    # the same reason (issue #155 R1). Count it as a failed dump so
    # an all-empty run takes the DUMP FAILED path, not a product
    # verdict on a dump that never observed anything.
    try:
        size = os.path.getsize(path)
    except OSError as e:
        print(f"assert_camera_screen: cannot stat pulled dump "
              f"{path}: {e}")
        return False
    if not os.path.isfile(path):
        print(f"assert_camera_screen: pulled dump {path} is not a "
              f"regular file - no observation")
        return False
    if size == 0:
        print(f"assert_camera_screen: pulled dump {path} is empty "
              f"(0 bytes) - no observation")
        return False
    try:
        shutil.copy(path, os.path.basename(path))
    except OSError:
        pass
    return True


def wait_button_centre(path):
    """Centre (x, y) of the system ANR dialog's Wait button in the
    dump at `path`, or None when the node or its bounds are absent."""
    try:
        root = ET.parse(path).getroot()
    except (ET.ParseError, OSError) as e:
        print(f"assert_camera_screen: cannot parse dump {path}: {e}")
        return None
    for node in root.iter("node"):
        if node.get("resource-id") != WAIT_RESOURCE_ID:
            continue
        bounds = (node.get("bounds") or "").replace("][", ",").strip("[]")
        try:
            x1, y1, x2, y2 = (int(v) for v in bounds.split(","))
        except ValueError:
            return None
        return (x1 + x2) // 2, (y1 + y2) // 2
    return None


def dismiss_system_anr(path, content):
    """Tap Wait when the dump at `path` is the exact system ANR
    dialog. Returns True when a dismissal was performed. The tap
    retries once after 2 s (the input service is briefly unreachable
    on the loaded emulator), then waits 5 s for the dialog to clear
    before the re-dump."""
    if SYSTEM_ANR_TEXT not in content:
        return False
    centre = wait_button_centre(path)
    if centre is None:
        print("ANR TOLERANCE (#146): system ANR dialog present but no "
              f"{WAIT_RESOURCE_ID} node with bounds - cannot dismiss")
        return False
    x, y = centre
    print("ANR TOLERANCE (#146): system ANR dialog present - "
          f"tapping Wait at {x},{y}")
    tap = subprocess.run(["adb", "shell", "input", "tap", str(x), str(y)],
                         capture_output=True, text=True)
    if tap.returncode != 0:
        print(f"assert_camera_screen: Wait tap failed "
              f"(exit {tap.returncode}) - retrying once after 2 s")
        time.sleep(2)
        subprocess.run(["adb", "shell", "input", "tap", str(x), str(y)],
                       capture_output=True, text=True)
    time.sleep(5)
    return True


def main(argv):
    if len(argv) != 1:
        print(__doc__)
        return 2
    path = argv[0]
    dismissals = 0
    successful_dumps = 0
    non_system_anr_dumps = 0
    for attempt in range(1, MAX_DUMPS + 1):
        if not dump_ui(path):
            print(f"assert_camera_screen: attempt {attempt}/{MAX_DUMPS}: "
                  f"dump failed")
            if attempt < MAX_DUMPS:
                time.sleep(5)
            continue
        # Guard the read (issue #155 R2): a file that vanished or
        # became unreadable between pull and open must report as a
        # failed dump, not traceback into the wrappers' product
        # branch with no verdict line. The dump counts as successful
        # only once its content is actually in hand (and non-empty).
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                content = f.read()
        except OSError as e:
            print(f"assert_camera_screen: attempt {attempt}/{MAX_DUMPS}: "
                  f"dump failed (cannot read {path}: {e})")
            if attempt < MAX_DUMPS:
                time.sleep(5)
            continue
        if not content:
            print(f"assert_camera_screen: attempt {attempt}/{MAX_DUMPS}: "
                  f"dump failed (empty dump at {path})")
            if attempt < MAX_DUMPS:
                time.sleep(5)
            continue
        successful_dumps += 1
        if SYSTEM_ANR_TEXT not in content:
            non_system_anr_dumps += 1
        if CAMERA_MARKER in content:
            print(f"assert_camera_screen: PASS ({CAMERA_MARKER!r} present "
                  f"in {path}, attempt {attempt}/{MAX_DUMPS}, "
                  f"{dismissals} system ANR dismissal(s))")
            return 0
        if dismissals < MAX_DISMISSALS and dismiss_system_anr(path, content):
            dismissals += 1
            continue
        if SYSTEM_ANR_TEXT in content:
            print(f"assert_camera_screen: attempt {attempt}/{MAX_DUMPS}: "
                  f"system ANR dialog still present after "
                  f"{dismissals} dismissal(s) - not dismissing further")
        elif "isn't responding" in content:
            print(f"assert_camera_screen: attempt {attempt}/{MAX_DUMPS}: "
                  f"ANR dialog present but not the system dialog - "
                  f"not dismissing (app ANR detection unchanged)")
        else:
            print(f"assert_camera_screen: attempt {attempt}/{MAX_DUMPS}: "
                  f"{CAMERA_MARKER!r} not in dump")
        if attempt < MAX_DUMPS:
            time.sleep(5)
    if successful_dumps == 0:
        # No dump ever succeeded, so the screen state is unknown:
        # this is an emulator dump failure, not a camera-screen
        # verdict (issue #155; same treatment as
        # tools/emulator_tap.py --ensure-switch-on and
        # tools/enable_captions.py). Exit stays 1 — the gate still
        # fails, only the wording changes.
        print(f"assert_camera_screen: DUMP FAILED ({CAMERA_MARKER!r} "
              f"presence unknown after {MAX_DUMPS} dumps, 0 "
              f"successful dumps, {dismissals} system ANR "
              f"dismissal(s)) - camera screen state unknown "
              f"(uiautomator dump failed on all attempts, emulator "
              f"failure, not a camera-screen verdict)")
    elif non_system_anr_dumps == 0:
        # Every successful dump was the system ANR dialog and it
        # never cleared, so the app screen behind it was never
        # observed (issue #155 R3). Headline the unknown, not a
        # not-on-camera-screen verdict; the wrappers branch on the
        # ANR UNKNOWN marker like DUMP FAILED. Exit stays 1.
        print(f"assert_camera_screen: ANR UNKNOWN ({CAMERA_MARKER!r} "
              f"presence unknown after {MAX_DUMPS} dumps, "
              f"{successful_dumps} successful dumps, all covered by "
              f"the system ANR dialog, {dismissals} system ANR "
              f"dismissal(s)) - camera screen state unknown behind "
              f"system ANR dialog (emulator failure, not a "
              f"camera-screen verdict)")
    else:
        print(f"assert_camera_screen: FAIL ({CAMERA_MARKER!r} not "
              f"present after {MAX_DUMPS} dumps, {dismissals} system "
              f"ANR dismissal(s)) - not on the camera screen")
    return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
