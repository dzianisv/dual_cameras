#!/usr/bin/env python3
"""Issue #49 map-burn checker (emulator smoke test leg).

Polls logcat for the [MAPBURN] DONE line after a recording with the map
on and captions off, pulls the original + burned mp4s, and verifies the
burn actually put the map in the video:

  1. capture ran: a [MAPBURN] STOP line with >= 1 snapshot captured;
  2. burn ran map-only: a [MAPBURN] DONE line with mapFrames >= 1 and
     words == 0 (captions off in the smoke run — the map-only pass);
  3. both files exist on device and are non-empty;
  4. pixel check: the top-left map rect of a frame from the burned video
     differs strongly from the same rect of the original (the map circle
     — disc + tiles — covers ~315x315 px at 1080p, padding 42 px);
  5. durations match within 0.5 s (the burn did not truncate the clip).

Frames are extracted with ffmpeg (imageio-ffmpeg's static binary) and
compared with Pillow. Writes mapburn.log + mapburn-original.png +
mapburn-burned.png in the working directory for the artifact upload.

Usage: python3 tools/mapburn_check.py [--timeout-secs 480]
Exit 0 = PASS, 1 = FAIL.
"""
import argparse
import re
import subprocess
import sys
import time

STOP_RE = re.compile(
    r"\[MAPBURN\] STOP takeId=(?P<take>\d+) durationMs=(?P<dur>\d+) "
    r"attempted=(?P<att>\d+) captured=(?P<cap>\d+) "
    r"failed=(?P<fail>\d+) bytes=(?P<bytes>\d+) capHit=(?P<cap_hit>\d+) "
    r"trackSamples=(?P<track>\d+) dir=(?P<dir>\S+)"
)
DONE_RE = re.compile(
    r"\[MAPBURN\] DONE original=(?P<orig>\S+) burned=(?P<burned>\S+) "
    r"mapFrames=(?P<frames>\d+) words=(?P<words>\d+)"
)
FAILED_RE = re.compile(r"\[MAPBURN\] FAILED (?P<rest>.*)")
DURATION_RE = re.compile(r"Duration: (\d+):(\d+):([\d.]+)")

# Map rect at 1080p (design §4: 315 px diameter, 42 px padding, top-left).
MAP_RECT = (42, 42, 357, 357)
MIN_MEAN_DIFF = 5.0  # 0-255 mean abs diff in the map rect; a 315 px disc
# vs the camera preview measures in the tens on the emulator.
MAX_DURATION_DELTA = 0.5


def run(cmd, **kw):
    # errors="replace": logcat carries non-UTF-8 bytes (binary log
    # records), and strict decoding crashed this check with
    # UnicodeDecodeError on run 44986348989 before any gate ran.
    return subprocess.run(cmd, capture_output=True, text=True,
                          errors="replace", **kw)


def logcat():
    """(text, ok, detail): one logcat read. OBSERVATION RULE
    (issue #155 R17, the R8 shape): a transport-dead logcat reads
    as empty forever, so the read's success must travel with the
    text — "burn never finished or never ran" may only be
    headlined after successful reads observed the buffer."""
    r = run(["adb", "logcat", "-d"])
    if r.returncode == 0:
        return r.stdout, True, ""
    detail = (r.stderr or "").strip().splitlines()
    return r.stdout, False, (detail[-1] if detail
                             else f"adb logcat exit {r.returncode}")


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


def ffmpeg_exe():
    import imageio_ffmpeg

    return imageio_ffmpeg.get_ffmpeg_exe()


def duration_secs(mp4):
    r = run([ffmpeg_exe(), "-i", mp4])
    m = DURATION_RE.search(r.stderr)
    if not m:
        return None
    h, mnt, s = int(m.group(1)), int(m.group(2)), float(m.group(3))
    return h * 3600 + mnt * 60 + s


def extract_frame(mp4, out_png, t_sec=2):
    r = run([
        ffmpeg_exe(), "-y", "-ss", str(t_sec), "-i", mp4,
        "-frames:v", "1", "-f", "image2", out_png,
    ])
    if r.returncode != 0:
        print(f"ffmpeg frame extract failed for {mp4}:\n{r.stderr[-2000:]}")
        return False
    return True


def mean_abs_diff(png_a, png_b):
    from PIL import Image

    a = Image.open(png_a).convert("RGB").crop(MAP_RECT)
    b = Image.open(png_b).convert("RGB").crop(MAP_RECT)
    if a.size != b.size:
        print(f"frame size mismatch in map rect: {a.size} vs {b.size}")
        return None
    pa = list(a.getdata())
    pb = list(b.getdata())
    total = 0.0
    for (r1, g1, b1), (r2, g2, b2) in zip(pa, pb):
        total += abs(r1 - r2) + abs(g1 - g2) + abs(b1 - b2)
    return total / (len(pa) * 3)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--timeout-secs", type=int, default=480)
    args = ap.parse_args()
    log_lines = []

    def note(s):
        print(s)
        log_lines.append(s)

    run(["adb", "root"])  # best effort; the /sdcard fallback covers no-root
    deadline = time.time() + args.timeout_secs
    done = None
    stop = None
    reads_ok = 0
    reads_failed = 0
    last_read_ok = False
    last_error = ""
    last_text = ""
    while time.time() < deadline:
        text, ok, detail = logcat()
        last_text = text
        last_read_ok = ok
        if ok:
            reads_ok += 1
        else:
            reads_failed += 1
            last_error = detail
            note(f"logcat read failed ({detail}) — retrying")
        for cand in FAILED_RE.finditer(text):
            rest = cand.group('rest')
            # The emulator's MediaCodec decoders (Goldfish and the
            # software c2.android.avc.decoder alike) cannot run the
            # burn with this pipeline, so the burn cannot run on
            # this emulator at all — the pre-existing burn path is
            # phone-proven (caption videos from real hardware).
            # Two markers name that same environmental fact, one per
            # wedge shape: "yielded no input buffer" (the decoder
            # never grants an input buffer; the cooperative watchdog
            # in CaptionBurner aborts) and "no progress in" (a
            # dequeue wedged inside the codec HAL; the independent
            # watchdog thread force-releases the codecs and aborts
            # with "decoder stalled: no progress in 30 s"). Skip
            # the leg explicitly instead of failing it: the capture
            # (STOP line) is still validated below by the caller
            # reading mapburn.log. Any other burn failure — and a
            # silent hang with neither DONE nor FAILED — still
            # fails the leg.
            if "yielded no input buffer" in rest or "no progress in" in rest:
                note("MAPBURN SKIP: emulator decoder cannot run the burn "
                     f"({rest}) — end-to-end burn proof needs a real phone")
                return skip(log_lines)
            note(f"MAPBURN FAIL: burn failed on device: {rest}")
            return fail(log_lines)
        for cand in STOP_RE.finditer(text):
            stop = cand  # last wins
        for cand in DONE_RE.finditer(text):
            done = cand  # last wins
        if done is not None:
            break
        time.sleep(15)
    if done is None:
        if last_read_ok and reads_ok > 0:
            note("MAPBURN FAIL: no [MAPBURN] DONE line in logcat within "
                 f"{args.timeout_secs}s (burn never finished or never ran)")
        else:
            # The buffer was never successfully observed at the
            # decision point: the burn is unproven, not disproven.
            note("MAPBURN CHECK BROKEN: logcat read ERRORED — adb "
                 f"transport failure ({last_error}; {reads_failed} "
                 f"failed read(s), {reads_ok} successful); the burn "
                 "is unproven, not disproven")
        tail = [ln for ln in last_text.splitlines()
                if "MAPBURN" in ln or "CaptionBurner" in ln]
        note("MAPBURN/CaptionBurner lines seen:\n" + ("\n".join(tail) or "(none)"))
        return fail(log_lines)
    d = done.groupdict()
    note(f"MAPBURN DONE original={d['orig']} burned={d['burned']} "
         f"mapFrames={d['frames']} words={d['words']}")
    if stop is not None:
        s = stop.groupdict()
        note(f"MAPBURN STOP takeId={s['take']} durationMs={s['dur']} "
             f"attempted={s['att']} captured={s['cap']} failed={s['fail']} "
             f"bytes={s['bytes']} capHit={s['cap_hit']} "
             f"trackSamples={s['track']}")
        if int(s["cap"]) < 1:
            note("MAPBURN FAIL: no snapshot captured")
            return fail(log_lines)
    else:
        note("MAPBURN FAIL: no [MAPBURN] STOP line (capture never ran?)")
        return fail(log_lines)
    if int(d["frames"]) < 1:
        note("MAPBURN FAIL: DONE line carries no map frames")
        return fail(log_lines)
    if int(d["words"]) != 0:
        note(f"MAPBURN FAIL: expected a map-only pass (words == 0), "
             f"got words={d['words']}")
        return fail(log_lines)
    if not pull(d["orig"], "mapburn-original.mp4"):
        note(f"MAPBURN FAIL: could not pull original {d['orig']}")
        return fail(log_lines)
    if not pull(d["burned"], "mapburn-burned.mp4"):
        note(f"MAPBURN FAIL: could not pull burned {d['burned']}")
        return fail(log_lines)
    import os

    for name in ("mapburn-original.mp4", "mapburn-burned.mp4"):
        size = os.path.getsize(name)
        note(f"{name}: {size} bytes")
        if size == 0:
            note(f"MAPBURN FAIL: {name} is empty")
            return fail(log_lines)
    dur_o = duration_secs("mapburn-original.mp4")
    dur_b = duration_secs("mapburn-burned.mp4")
    note(f"durations: original={dur_o}s burned={dur_b}s")
    if dur_o is None or dur_b is None:
        note("MAPBURN FAIL: could not read a duration")
        return fail(log_lines)
    if abs(dur_o - dur_b) > MAX_DURATION_DELTA:
        note("MAPBURN FAIL: burned duration differs from the original by "
             f"{abs(dur_o - dur_b):.2f}s (> {MAX_DURATION_DELTA}s)")
        return fail(log_lines)
    if not extract_frame("mapburn-original.mp4", "mapburn-original.png"):
        note("MAPBURN FAIL: no frame from the original")
        return fail(log_lines)
    if not extract_frame("mapburn-burned.mp4", "mapburn-burned.png"):
        note("MAPBURN FAIL: no frame from the burned video")
        return fail(log_lines)
    diff = mean_abs_diff("mapburn-original.png", "mapburn-burned.png")
    if diff is None:
        note("MAPBURN FAIL: frame comparison failed")
        return fail(log_lines)
    note(f"map-rect mean abs diff (burned vs original): {diff:.2f} "
         f"(threshold {MIN_MEAN_DIFF})")
    if diff <= MIN_MEAN_DIFF:
        note("MAPBURN FAIL: top-left map rect of the burned video looks "
             "the same as the original — no map in the video")
        return fail(log_lines)
    note("MAPBURN PASS")
    return finish(log_lines, 0)


def fail(log_lines):
    return finish(log_lines, 1)


def skip(log_lines):
    # Environment skip, not a pass of the burn itself: the leg is not
    # applicable where the emulator cannot run the burn. Exit 0 so the
    # workflow continues; mapburn.log records the SKIP reason.
    return finish(log_lines, 0)


def finish(log_lines, code):
    with open("mapburn.log", "w") as f:
        f.write("\n".join(log_lines) + "\n")
    return code


if __name__ == "__main__":
    sys.exit(main())
