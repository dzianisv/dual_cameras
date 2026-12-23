#!/usr/bin/env python3
"""Long-recording gate (issues #81 + #87) — permanent emulator leg.

Runs after a recording in the smoke test and FAILS the run unless the
take actually produced a saved, playable video. This is the check that
did not exist when 0.5.15 shipped recording no files at all (#87): the
old legs proved only the 'Video saved to gallery' status text.

Checks, in order (exit 1 on the first failure, exit 0 = PASS):

  1. [MAPBURN] STOP line (last one in logcat): the take ran at least
     --min-duration-secs and the map tick kept producing snapshots
     for the whole take (map on). Snapshots are single-flight on a
     500 ms tick — a tick that finds one in flight is skipped and
     counted in snapOverruns — so the captured count alone measures
     snapshot latency on slow devices, not tick health. The gate
     therefore requires a capture floor (--min-captured, capped at
     40 for long takes), tick liveness (attempted + overruns vs the
     500 ms cadence), and capture health (captured/attempted >= 0.9
     allowing one stop-edge drop, failed count low). Also reports
     snapMaxMs from the #81 _mapTick instrumentation when present.
  2. MediaStore: the newest video row (content://media/external/video/
     media, by date_added) exists, is recent (<= 900 s old), has size > 0
     and duration >= --min-duration-secs (2 s tolerance). This is the
     gallery listing itself — NOT the status text, NOT a screenshot,
     NOT the pulled file alone.
  3. No ANR / FATAL / 'not responding' line in logcat mentions
     app.storycam (the #81 lock shape).
  4. With --pull: the newest original recording (StoryCam_<timestamp>.mp4,
     lever 52; legacy dcr_*.mp4) is pulled from the device cache
     and ffprobe-verified (duration >= --min-duration-secs, size > 0) —
     the file is listed AND playable.

Usage:
  python3 tools/longrec_check.py --min-duration-secs 30 --min-captured 40 \\
      --label long --pull        # 40 s take: all gates
  python3 tools/longrec_check.py --min-duration-secs 5 --min-captured 5 \\
      --label 6s                 # 6 s take: MediaStore gate, no pull

Writes longrec-check-<label>.log in the working directory.
Exit 0 = PASS, 1 = FAIL.
"""
import argparse
import os
import re
import subprocess
import sys
import time

STOP_RE = re.compile(
    r"\[MAPBURN\] STOP takeId=(?P<take>\d+) "
    r"durationMs=(?P<dur>\d+) attempted=(?P<att>\d+) "
    r"captured=(?P<cap>\d+) failed=(?P<fail>\d+) "
    r"bytes=(?P<bytes>\d+) capHit=(?P<cap_hit>\d+)"
)
SNAP_MAX_RE = re.compile(r"snapMaxMs=(\d+)")
OVERRUNS_RE = re.compile(r"snapOverruns=(\d+)")
DURATION_RE = re.compile(r"Duration: (\d+):(\d+):([\d.]+)")

# MediaStore recency: the saved file must be from this run, not a stale
# row from an earlier take. 900 s covers stop + mapburn settle + checks.
MAX_ROW_AGE_SECS = 900
# MediaStore/ffprobe duration tolerance: the recorded length vs the
# gate threshold, in seconds (tap latency makes takes run long, never
# short by more than a tap).
DURATION_TOL_SECS = 2

# Single-flight snapshot gate (check 1). Map snapshots run one at a
# time on a 500 ms tick; a tick that finds a snapshot in flight is
# skipped and counted in snapOverruns, so captured measures snapshot
# latency on slow devices, not tick health. The gate judges liveness
# by ticks fired (attempted + overruns vs the cadence), health by
# captured/attempted and the failed count, plus a capture floor that
# single-flight can meet (run 48377901017: 51 captured of 52
# attempted, 80 overruns, 0 failed, snapMaxMs=2358 over a 67.7 s
# take — healthy, but below the old absolute 60).
TICK_MS = 500
TICK_LIVENESS_FRACTION = 0.8
MIN_CAPTURE_RATIO = 0.9
# Stop-edge slack: the last snapshot can outlive the 2 s stop flush
# and be dropped as stale (attempted but neither captured nor
# failed), so one missing capture never fails the ratio on its own.
STOP_EDGE_SLACK = 1
# Failed stays low: at most 10% of attempted, with a small absolute
# slack so short takes are not failed by a single failure.
FAILED_SLACK = 2
# Long-take capture floor: a --min-captured above this is the
# nominal full-cadence count, not a single-flight requirement.
SINGLE_FLIGHT_FLOOR = 40


def stop_snapshot_gate(dur_ms, att, cap, fail_n, ovr, cap_hit,
                       min_captured):
    """Snapshot verdict for one [MAPBURN] STOP line.

    Returns (passed, detail). Duration is gated by the caller; this
    judges only whether the map tick kept producing snapshots:
    captured at or above the floor, ticks fired at or above 80% of
    the 500 ms cadence (attempted stopped growing = stalled tick;
    skipped when the byte cap stopped the tick by design), and
    capture health (ratio >= 0.9 allowing one stop-edge drop,
    failed <= max(2, 10% of attempted)).
    """
    floor = min(SINGLE_FLIGHT_FLOOR, min_captured)
    expected_ticks = dur_ms / TICK_MS
    ticks = att + ovr
    ratio = cap / att if att else 0.0
    max_failed = max(FAILED_SLACK, (att + 9) // 10)
    if cap < floor:
        return False, (f"only {cap} snapshots captured "
                       f"(< {floor} floor, attempted={att}, "
                       f"overruns={ovr}, failed={fail_n} — "
                       f"map tick stalled or snapshots failing?)")
    if not cap_hit and ticks < expected_ticks * TICK_LIVENESS_FRACTION:
        return False, (f"map tick stalled: {ticks} ticks fired "
                       f"(attempted={att} + overruns={ovr}) vs "
                       f"~{expected_ticks:.0f} expected over "
                       f"{dur_ms / 1000:.1f}s — attempted stopped "
                       f"growing (captured={cap}, failed={fail_n})")
    healthy = cap >= att - STOP_EDGE_SLACK or ratio >= MIN_CAPTURE_RATIO
    if not healthy or fail_n > max_failed:
        return False, (f"snapshot health poor: captured {cap}/{att} "
                       f"attempted (ratio {ratio:.2f}), "
                       f"failed={fail_n}, overruns={ovr} — "
                       f"snapshots failing, not just slow?")
    return True, (f"{cap} captured of {att} attempted "
                  f"(ratio {ratio:.2f}), {ticks} ticks vs "
                  f"~{expected_ticks:.0f} expected, failed={fail_n}"
                  + (" (byte cap hit; tick stopped by design)"
                     if cap_hit else ""))


def run(cmd, **kw):
    # errors="replace": logcat carries non-UTF-8 bytes (binary log
    # records), and strict decoding crashed this check with
    # UnicodeDecodeError on run 44986348989 before any gate ran.
    return subprocess.run(cmd, capture_output=True, text=True,
                          errors="replace", **kw)


def ffmpeg_exe():
    import imageio_ffmpeg

    return imageio_ffmpeg.get_ffmpeg_exe()


def duration_secs(mp4):
    r = run([ffmpeg_exe(), "-i", mp4])
    m = DURATION_RE.search(r.stderr)
    if not m:
        return None
    return int(m.group(1)) * 3600 + int(m.group(2)) * 60 + float(m.group(3))


def pull(device_path, local_name):
    """adb pull, falling back to a copy via /sdcard (cache dir needs root
    on some images; the sdcard copy works without it)."""
    r = run(["adb", "pull", device_path, local_name])
    if r.returncode == 0:
        return True
    base = device_path.rsplit("/", 1)[-1]
    run(["adb", "shell", "cp", device_path, f"/sdcard/{base}"])
    r = run(["adb", "pull", f"/sdcard/{base}", local_name])
    return r.returncode == 0


def mediastore_newest():
    """Newest video row in MediaStore, or None. Returns (row, raw,
    adb_exit): row is a dict with display_name, duration_ms, size,
    date_added (epoch secs) or None; raw is the combined adb output;
    adb_exit is the adb return code, so the caller can tell an adb
    transport failure (no rows because the query never ran) from a
    successful query that found no rows (issue #155 R7)."""
    # No --sort: adb shell re-splits args on the device, so a
    # "date_added DESC" value arrives as two words and the content
    # command rejects the stray DESC ("[ERROR] Unsupported argument:
    # DESC", run 43818765878). Rows are sorted in Python below.
    # Column names are the MediaStore constants: _size, NOT size
    # ("Invalid column size", run 43820264460).
    r = run([
        "adb", "shell", "content", "query",
        "--uri", "content://media/external/video/media",
        "--projection", "_display_name:duration:_size:date_added",
    ])
    out = (r.stdout or "") + (r.stderr or "")
    rows = []
    for line in out.splitlines():
        line = line.strip()
        if not line.startswith("Row:"):
            continue
        dur = re.search(r"duration=(\d+)", line)
        size = re.search(r"_size=(\d+)", line)
        added = re.search(r"date_added=(\d+)", line)
        name = re.search(r"_display_name=(.*?),", line)
        if dur is None or size is None or added is None:
            continue
        rows.append({
            "display_name": name.group(1).strip() if name else "(unknown)",
            "duration_ms": int(dur.group(1)),
            "size": int(size.group(1)),
            "date_added": int(added.group(1)),
        })
    if not rows:
        return None, out, r.returncode
    rows.sort(key=lambda row: row["date_added"], reverse=True)
    return rows[0], out, r.returncode


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--min-duration-secs", type=int, default=30)
    ap.add_argument("--min-captured", type=int, default=40,
                    help="capture floor for the STOP gate; values "
                    "above 40 are the nominal full-cadence count — "
                    "the single-flight floor is 40 (see "
                    "stop_snapshot_gate)")
    ap.add_argument("--label", default="long")
    ap.add_argument("--pull", action="store_true",
                    help="also pull the newest original recording and ffprobe it")
    ap.add_argument("--skip-stop-line", action="store_true",
                    help="skip the [MAPBURN] STOP-line gate (check 1). "
                    "Only for legs where the app is launched by "
                    "`flutter test`: its [MAPBURN] prints go to the "
                    "flutter tool's output, not logcat, so no STOP "
                    "line is findable there (issue #79 Track B, "
                    "camflow leg, run 43875116667). The in-test "
                    "assertion + the MediaStore/pull gates below are "
                    "the proof there.")
    args = ap.parse_args()
    log_lines = []

    def note(s):
        print(s)
        log_lines.append(s)

    def fail(msg):
        note(f"LONGREC CHECK {args.label}: FAIL — {msg}")
        return finish(log_lines, args.label, 1)

    run(["adb", "root"])  # best effort; the /sdcard fallback covers no-root
    note(f"=== LONGREC CHECK {args.label} "
         f"(min-duration {args.min_duration_secs}s, "
         f"min-captured {args.min_captured}, pull={args.pull}) ===")

    # Logcat dump, shared by the STOP-line gate (check 1) and the ANR
    # gate (check 3). Fetched once up front so --skip-stop-line (which
    # skips check 1) still leaves check 3 with its input — fetching it
    # inside check 1 crashed check 3 with UnboundLocalError when
    # skipped (run 43882036897).
    lc = run(["adb", "logcat", "-d"])
    text = lc.stdout or ""
    # A failed logcat read (adb transport death) leaves `text`
    # empty, which would otherwise headline as "no STOP line"
    # (check 1) and pass the ANR gate by emptiness (check 3) —
    # absence in a logcat that was never read is not a product
    # verdict (issue #155 R8). The check is broken, the take is
    # unproven; genuine wording below requires a successful read.
    lc_err = ((lc.stderr or "") + " " + text).lower()
    if (lc.returncode != 0
            or "no devices/emulators" in lc_err
            or "device offline" in lc_err
            or "device not found" in lc_err
            or "cannot connect to daemon" in lc_err
            or "error: no devices" in lc_err):
        return fail("logcat read ERRORED \u2014 adb transport "
                    f"failure (adb exit {lc.returncode}), the check "
                    "itself is broken, the take is unproven, "
                    "not disproven")

    # 1. [MAPBURN] STOP line: the take ran long enough, map tick ran.
    # Skipped with --skip-stop-line (camflow leg only): see the flag's
    # help. When skipped, the take length is proven by the in-test
    # duration assertion + the MediaStore/pull gates below.
    if args.skip_stop_line:
        note("STOP gate: SKIPPED (--skip-stop-line, flutter-test launch)")
    else:
        stops = list(STOP_RE.finditer(text))
        if not stops:
            return fail("no [MAPBURN] STOP line in logcat (capture never ran?)")
        stop = stops[-1].groupdict()
        stop_line = stops[-1].group(0)
        snap_max = SNAP_MAX_RE.search(text[stops[-1].start():stops[-1].end() + 200])
        overruns = OVERRUNS_RE.search(text[stops[-1].start():stops[-1].end() + 200])
        note(f"MAPBURN STOP takeId={stop['take']} "
             f"durationMs={stop['dur']} attempted={stop['att']} "
             f"captured={stop['cap']} failed={stop['fail']} "
             f"bytes={stop['bytes']} capHit={stop['cap_hit']}"
             + (f" snapMaxMs={snap_max.group(1)}" if snap_max else "")
             + (f" snapOverruns={overruns.group(1)}" if overruns else ""))
        if int(stop["dur"]) < args.min_duration_secs * 1000:
            return fail(f"take lasted {stop['dur']} ms "
                        f"(< {args.min_duration_secs * 1000} ms — stopped early?)")
        # Single-flight snapshots (issue #176): a tick that fires
        # while the previous snapshot is in flight is skipped and
        # counted as an overrun, so on a slow device captured
        # below the full-cadence count is the DESIGNED outcome,
        # not a stall. The gate's purpose (#81) is "the map tick
        # kept producing snapshots for the whole take", judged by
        # stop_snapshot_gate: capture floor, tick liveness
        # (attempted + overruns vs the 500 ms cadence), and
        # capture health (ratio + failed count). The previous
        # captured == attempted / failed == 0 rule rejected the
        # healthy run 48377901017 take (51/52 captured, 0 failed:
        # one stop-edge drop) and an absolute 60 rejected every
        # slow-emulator take single-flight can produce.
        ok, detail = stop_snapshot_gate(
            int(stop["dur"]), int(stop["att"]), int(stop["cap"]),
            int(stop["fail"]),
            int(overruns.group(1)) if overruns else 0,
            int(stop["cap_hit"]), args.min_captured)
        if not ok:
            return fail(detail)
        note(f"STOP gate (single-flight): {detail}")
        note(f"STOP gate: take {int(stop['dur']) / 1000:.1f}s, "
             f"{stop['cap']} snapshots captured")

    # 2. MediaStore: the video file EXISTS in the gallery with duration.
    row, raw, query_rc = mediastore_newest()
    if row is None:
        note("MediaStore query returned no video rows. Raw output:\n"
             + (raw.strip()[-2000:] or "(empty)"))
        if ("Error while accessing provider" in raw
                or "IllegalArgumentException" in raw):
            return fail("MediaStore query ERRORED — the check itself "
                        "is broken (projection/columns), the save is "
                        "unproven, not disproven")
        # An adb transport failure also yields no rows, but the
        # query never ran — that is check-broken/unproven, not a
        # not-saved verdict (issue #155 R7). "No video" below is
        # reserved for a successful query with no rows.
        raw_lower = raw.lower()
        if (query_rc != 0
                or "no devices/emulators" in raw_lower
                or "device offline" in raw_lower
                or "device not found" in raw_lower
                or "cannot connect to daemon" in raw_lower
                or "error: no devices" in raw_lower):
            return fail("MediaStore query ERRORED — adb transport "
                        f"failure (adb exit {query_rc}), the check "
                        "itself is broken, the save is unproven, "
                        "not disproven")
        return fail("no video in MediaStore — the take was not saved "
                    "(issue #87: status text is not proof)")
    now = int(time.time())
    age = now - row["date_added"]
    note(f"MediaStore newest: {row['display_name']} "
         f"duration={row['duration_ms'] / 1000:.1f}s size={row['size']} B "
         f"date_added={row['date_added']} (age {age}s)")
    if age > MAX_ROW_AGE_SECS or age < -60:
        return fail(f"newest MediaStore video is {age}s old "
                    f"(not this take — expected <= {MAX_ROW_AGE_SECS}s)")
    if row["size"] == 0:
        return fail("newest MediaStore video has size 0")
    if row["duration_ms"] < (args.min_duration_secs - DURATION_TOL_SECS) * 1000:
        return fail(f"MediaStore duration "
                    f"{row['duration_ms'] / 1000:.1f}s "
                    f"(< {args.min_duration_secs - DURATION_TOL_SECS}s)")
    note(f"MediaStore gate: file listed, "
         f"{row['duration_ms'] / 1000:.1f}s, {row['size']} B")

    # 3. No ANR / crash signal mentioning the app (the #81 lock shape).
    bad = [ln for ln in text.splitlines()
           if re.search(r"ANR|not responding|FATAL|AndroidRuntime", ln, re.I)
           and "storycam" in ln.lower()]
    if bad:
        note(f"ANR/FATAL lines mentioning app.storycam: {len(bad)}")
        for ln in bad[:10]:
            note(f"  ANR: {ln.strip()[-300:]}")
        return fail("ANR/crash signal in logcat (app locked?)")
    note("logcat gate: no ANR/FATAL line mentions app.storycam")

    # 4. With --pull: the file is playable (ffprobe duration + size).
    if args.pull:
        local_name = f"longrec-take-{args.label}.mp4"
        r = run(["adb", "shell",
                 "ls -t /data/data/app.storycam/cache/StoryCam_*.mp4 "
                 "/data/data/app.storycam/cache/dcr_*.mp4"])
        # Originals only (lever 52): the burned twin
        # (StoryCam_..._captions.mp4 / _map.mp4) may still be
        # encoding when this runs, so it must never be the pull
        # target. Legacy dcr_*.mp4 stays accepted for old builds.
        original_re = re.compile(
            r"/(StoryCam_\d{8}_\d{6}_\d{3}(_\d+)?|dcr_[^/]+)\.mp4$")
        newest = [x.strip() for x in (r.stdout or "").splitlines()
                  if original_re.search(x.strip())]
        # An adb transport failure also yields an empty listing,
        # but the listing never ran (issue #155 R13): the absence
        # headline below is reserved for a listing that actually
        # ran. Decide ERRORED by whether the listing ran, not by
        # an allowlist of transport error texts — real adb texts
        # such as `error: closed` and `error: device
        # unauthorized.` are not enumerable in advance. A genuine
        # no-match `ls` exits nonzero too, but its stderr carries
        # "No such file or directory", which proves the listing
        # ran; any other stderr on a nonzero exit means it did
        # not. The transport-pattern matches stay as a backstop
        # for error text that arrives on stdout.
        ls_err = ((r.stderr or "") + " " + (r.stdout or "")).lower()
        ls_stderr = (r.stderr or "").strip()
        listing_did_not_run = (
            r.returncode != 0
            and bool(ls_stderr)
            and "no such file" not in ls_stderr.lower()
        )
        if (not newest
                and (listing_did_not_run
                     or "no devices/emulators" in ls_err
                     or "device offline" in ls_err
                     or "device not found" in ls_err
                     or "cannot connect to daemon" in ls_err
                     or "error: no devices" in ls_err)):
            return fail("device cache listing ERRORED \u2014 adb "
                        "transport failure, the check itself is "
                        "broken, the save is unproven, "
                        "not disproven")
        if not newest:
            return fail("no original recording (StoryCam_*.mp4 / dcr_*.mp4) "
                        "in the device app cache to pull")
        note(f"device cache newest: {newest[0]}")
        if not pull(newest[0], local_name):
            return fail(f"could not pull {newest[0]}")
        size = os.path.getsize(local_name)
        dur = duration_secs(local_name)
        if dur is not None:
            note(f"pulled {local_name}: {size} B, duration {dur:.1f}s")
        else:
            note(f"pulled {local_name}: {size} B, duration UNKNOWN")
        if size == 0:
            return fail(f"pulled file {local_name} is empty")
        if dur is None:
            return fail(f"could not read a duration from {local_name} "
                        f"(truncated/corrupt?)")
        if dur < args.min_duration_secs - DURATION_TOL_SECS:
            return fail(f"pulled video is {dur:.1f}s "
                        f"(< {args.min_duration_secs - DURATION_TOL_SECS}s)")
        note(f"pull gate: {local_name} {size} B, {dur:.1f}s, playable")

    note(f"LONGREC CHECK {args.label}: PASS")
    return finish(log_lines, args.label, 0)


def finish(log_lines, label, code):
    with open(f"longrec-check-{label}.log", "w") as f:
        f.write("\n".join(log_lines) + "\n")
    return code


if __name__ == "__main__":
    sys.exit(main())
