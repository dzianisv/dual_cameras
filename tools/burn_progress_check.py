#!/usr/bin/env python3
"""Issue #291 burn-progress checker (emulator smoke test leg).

Runs after tools/gallery_single_check.py in the smoke job's main
leg. The map-burn and single-gallery checks prove the burn and its
delivery; this check proves the burn was VISIBLE while it ran: the
progress bar Den asked for must move during the burn instead of
sitting at the burn stage's base (75) until the job completes.

Evidence is the worker's own logcat lines (CaptionJobs tag): the
worker logs every distinct stage/progress the Dart runner reports,
and those same values drive the foreground notification, the
WorkManager progress and the in-app job card.

  1. a [MAPBURN] DONE line exists (the burn finished);
  2. at least one progress line with a burn stage ("Adding map to
     video" / "Adding captions to video") and a value strictly
     between 75 and 100 — an intermediate the burn itself reported
     (frame PTS / source duration), not a stage boundary;
  3. the terminal completed state: the worker's `complete` line for
     the job (that store write is the one that sets progress 100).

SKIP (exit 0) only in the mapburn_check environment case: the
emulator's decoders cannot run the burn at all (a [MAPBURN] FAILED
line carrying "yielded no input buffer" or "no progress in") and
no DONE line exists. Any other outcome without a DONE line fails.

Usage: python3 tools/burn_progress_check.py [--timeout-secs 180]
Exit 0 = PASS or SKIP, 1 = FAIL.
"""
import argparse
import re
import subprocess
import sys
import time

DONE_RE = re.compile(
    r"\[MAPBURN\] DONE original=(?P<orig>\S+) burned=(?P<burned>\S+) "
    r"mapFrames=(?P<frames>\d+) words=(?P<words>\d+)"
)
FAILED_RE = re.compile(r"\[MAPBURN\] FAILED (?P<rest>.*)")
PROGRESS_RE = re.compile(
    r"caption job \S+ progress stage=(?P<stage>.+?) progress=(?P<progress>\d+)"
)
COMPLETE_RE = re.compile(r"caption job \S+ complete ")

BURN_STAGES = ("Adding map to video", "Adding captions to video")
BURN_BASE = 75

WEDGE_MARKERS = ("yielded no input buffer", "no progress in")


def run(cmd, **kw):
    # errors="replace": logcat carries non-UTF-8 bytes (see
    # mapburn_check.py, run 44986348989).
    return subprocess.run(cmd, capture_output=True, text=True,
                          errors="replace", **kw)


def logcat():
    """(text, ok, detail) — same observation rule as mapburn_check:
    a transport-dead logcat reads as empty forever, so the read's
    success travels with the text."""
    r = run(["adb", "logcat", "-d"])
    if r.returncode == 0:
        return r.stdout, True, ""
    detail = (r.stderr or "").strip().splitlines()
    return r.stdout, False, (detail[-1] if detail
                             else f"adb logcat exit {r.returncode}")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--timeout-secs", type=int, default=180)
    args = ap.parse_args()
    log_lines = []

    def note(s):
        print(s)
        log_lines.append(s)

    deadline = time.time() + args.timeout_secs
    done = None
    wedge = None
    reads_ok = 0
    last_read_ok = False
    last_error = ""
    text = ""
    while time.time() < deadline:
        text, ok, detail = logcat()
        last_read_ok = ok
        if ok:
            reads_ok += 1
        else:
            last_error = detail
            note(f"logcat read failed ({detail}) — retrying")
        for cand in FAILED_RE.finditer(text):
            rest = cand.group("rest")
            if any(m in rest for m in WEDGE_MARKERS):
                wedge = rest
        for cand in DONE_RE.finditer(text):
            done = cand  # last wins
        if done is not None:
            break
        time.sleep(10)
    if done is None:
        if wedge is not None:
            note("BURN-PROGRESS SKIP: emulator decoder cannot run "
                 f"the burn ({wedge}) — burn progress proof needs a "
                 "burn that can run (see mapburn_check.py)")
            return finish(log_lines, 0)
        if last_read_ok and reads_ok > 0:
            note("BURN-PROGRESS FAIL: no [MAPBURN] DONE line and "
                 "no decoder-wedge FAILED line — the burn neither "
                 "finished nor hit the known emulator wedge")
        else:
            note("BURN-PROGRESS CHECK BROKEN: logcat read ERRORED "
                 f"— adb transport failure ({last_error}); the burn "
                 "is unproven, not disproven")
        return finish(log_lines, 1)
    d = done.groupdict()
    note(f"MAPBURN DONE original={d['orig']} burned={d['burned']} "
         f"mapFrames={d['frames']} words={d['words']}")

    burn_values = []
    for m in PROGRESS_RE.finditer(text):
        stage = m.group("stage")
        value = int(m.group("progress"))
        if stage in BURN_STAGES and BURN_BASE < value < 100:
            burn_values.append(value)
    note(f"burn-stage intermediate progress values: {burn_values}")
    if not burn_values:
        note("BURN-PROGRESS FAIL: no burn-stage progress strictly "
             f"between {BURN_BASE} and 100 — the bar sat at the "
             "burn stage's base for the whole encode (issue #291)")
        return finish(log_lines, 1)
    if not COMPLETE_RE.search(text):
        note("BURN-PROGRESS FAIL: intermediate burn progress was "
             "reported but the worker never logged the job's "
             "terminal `complete` — the completed state (progress "
             "100) is unproven")
        return finish(log_lines, 1)
    note("BURN-PROGRESS PASS: burn reported intermediate progress "
         f"{burn_values} and the job reached its terminal "
         "completed state (progress 100)")
    return finish(log_lines, 0)


def finish(log_lines, code):
    with open("burn-progress.log", "w") as f:
        f.write("\n".join(log_lines) + "\n")
    return code


if __name__ == "__main__":
    sys.exit(main())
