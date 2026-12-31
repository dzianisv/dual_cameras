#!/usr/bin/env python3
"""Issue #302 video timing + map-geometry checker (emulator smoke leg).

Den's report on 0.5.34: "a lag, a few seconds in beginning; at the end
of static video; map ratio is kind of broken." Frame CONTENT on the
emulator's test-pattern feed moves in bursts with still phases up to
~38 s (see the smoke workflow header), so content diffs cannot gate
head/tail motion. What a player actually shows as a frozen head or a
static tail is the file's TIMING structure, which is deterministic.
Measured on the baseline run 52879972726 (unfixed main):

  - audio starts +1.87 s / +1.33 s / +0.99 s after video on the three
    takes — the AudioEncoder timestamp anchor was latched lazily at
    the first computePtsUs, after the first read() returned, so the
    whole audio track is shifted by the pipeline's first-read delay;
  - audio ends +2.54 s / +3.20 s / +1.67 s after video ends (the same
    shift plus the stop flush) — the file's last seconds have NO
    video frames, so every player holds the last frame frozen: the
    static tail;
  - the map snapshot is NOT square: the RepaintBoundary wrapped the
    whole MapCircle column (120 logical px circle + place pill +
    attribution text, ~120x160), and MapRenderer stretches that
    bitmap into the square design rect — the baseline burned frame
    shows the pill + attribution burned in (documented preview-only)
    and the disc squashed vertically (~315 px wide x ~263 px tall).

Checks (ffmpeg only — imageio-ffmpeg's static binary, as in
mapburn_check; the runner has no ffprobe):

  timing, on BOTH the original and the burned file:
    T1 audio start offset (first audio pts - first video pts)
    T2 A/V end delta (audio end - video end)
    T3 file overhang (container duration - video end)
    T4 first-frame duration; T5 max frame gap in the first 2 s;
    T6 last-frame duration (the Dec first-frame freeze guards)
  map:
    M1 the take's first snapshot PNG (pulled from the device using
       the [MAPBURN] STOP line's dir) is square within 2% — the burn
       draws snapshots into a square rect, so a non-square snapshot
       IS the broken map ratio;
    M2 in the burned t=2 s frame, the changed region inside the
       design square covers >= 10% of the square and its width
       matches the design diameter (w*120/412) within 20% — the map
       is present at design size.

Usage: python3 tools/video_timing_check.py \
    [--original mapburn-original.mp4] [--burned mapburn-burned.mp4]
Exit 0 = PASS, 1 = FAIL. Writes video-timing.log + frame strips
video-timing-{head,map,tail}.png for the artifact upload.
"""
import argparse
import re
import subprocess
import sys

MAX_AUDIO_START_OFFSET = 0.50   # s; baseline +1.87
MAX_AV_END_DELTA = 0.60         # s; baseline +2.54
MAX_FILE_OVERHANG = 0.60        # s; baseline +2.54
MAX_FIRST_FRAME_DUR = 0.60      # s
MAX_EARLY_GAP = 0.75            # s, within the first 2 s
MAX_LAST_FRAME_DUR = 0.75       # s
SNAPSHOT_ASPECT_TOL = 0.02      # |w-h| / max(w,h); baseline ~0.25
MAP_MIN_DIFF_FRACTION = 0.10    # baseline 0.22
MAP_DIAMETER_TOL = 0.20         # vs design diameter w*120/412

VFRAME_RE = re.compile(
    r"n:\s*\d+ pts:\s*\d+ pts_time:\s*([\d.]+)\s+duration:\s*\d+ "
    r"duration_time:\s*([\d.]+)")
AFRAME_RE = re.compile(
    r"n:\s*\d+ pts:\s*\d+ pts_time:\s*([\d.]+)\s+.*?rate:\s*(\d+)\s+"
    r"nb_samples:\s*(\d+)")
DURATION_RE = re.compile(r"Duration: (\d+):(\d+):([\d.]+)")
STOP_RE = re.compile(
    r"\[MAPBURN\] STOP takeId=(?P<take>\d+) durationMs=(?P<dur>\d+) "
    r"attempted=(?P<att>\d+) captured=(?P<cap>\d+) "
    r"failed=(?P<fail>\d+) bytes=(?P<bytes>\d+) capHit=(?P<cap_hit>\d+) "
    r"trackSamples=(?P<track>\d+) dir=(?P<dir>\S+)")


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True,
                          errors="replace", **kw)


def ffmpeg_exe():
    import imageio_ffmpeg

    return imageio_ffmpeg.get_ffmpeg_exe()


def frame_times(ff, mp4, stream):
    """[(pts, dur)] for every frame of the video or audio stream,
    via showinfo/ashowinfo on a null decode."""
    if stream == "v":
        r = run([ff, "-v", "info", "-i", mp4, "-map", "0:v:0",
                 "-vf", "showinfo", "-f", "null", "-"])
        return [(float(m.group(1)), float(m.group(2)))
                for m in VFRAME_RE.finditer(r.stderr)]
    r = run([ff, "-v", "info", "-i", mp4, "-map", "0:a:0",
             "-af", "ashowinfo", "-f", "null", "-"])
    return [(float(m.group(1)),
             int(m.group(3)) / int(m.group(2)))
            for m in AFRAME_RE.finditer(r.stderr)]


def format_duration(ff, mp4):
    r = run([ff, "-i", mp4])
    m = DURATION_RE.search(r.stderr)
    if not m:
        return None
    return int(m.group(1)) * 3600 + int(m.group(2)) * 60 + float(m.group(3))


def extract_frame(ff, mp4, out_png, t_sec):
    r = run([ff, "-y", "-v", "error", "-i", mp4, "-ss", str(t_sec),
             "-frames:v", "1", out_png])
    return r.returncode == 0


def check_timing(ff, mp4, label, note):
    ok = True
    v = frame_times(ff, mp4, "v")
    a = frame_times(ff, mp4, "a")
    dur = format_duration(ff, mp4)
    if len(v) < 2:
        note(f"TIMING FAIL ({label}): only {len(v)} video frames")
        return False
    if not a:
        note(f"TIMING FAIL ({label}): no audio frames")
        return False
    v_first = v[0][0]
    v_last_end = v[-1][0] + v[-1][1]
    a_first = a[0][0]
    a_last_end = a[-1][0] + a[-1][1]
    start_offset = a_first - v_first
    end_delta = a_last_end - v_last_end
    overhang = (dur - v_last_end) if dur is not None else None
    note(f"{label}: video {v_first:.3f}..{v_last_end:.3f} "
         f"({len(v)} frames), audio {a_first:.3f}..{a_last_end:.3f} "
         f"({len(a)} frames), file duration {dur}")
    note(f"{label}: audio start offset {start_offset:+.3f}s "
         f"(max {MAX_AUDIO_START_OFFSET}), A/V end delta "
         f"{end_delta:+.3f}s (max {MAX_AV_END_DELTA}), file overhang "
         f"{overhang if overhang is None else round(overhang, 3)}s "
         f"(max {MAX_FILE_OVERHANG})")
    if start_offset > MAX_AUDIO_START_OFFSET:
        note(f"TIMING FAIL ({label}): audio starts {start_offset:.2f}s "
             "after video — head A/V offset (issue #302 defect 1)")
        ok = False
    if end_delta > MAX_AV_END_DELTA:
        note(f"TIMING FAIL ({label}): audio ends {end_delta:.2f}s "
             "after video — the file tail has no video frames, "
             "players freeze the last frame (issue #302 defect 2)")
        ok = False
    if overhang is not None and overhang > MAX_FILE_OVERHANG:
        note(f"TIMING FAIL ({label}): file duration exceeds the "
             f"video track by {overhang:.2f}s (static tail)")
        ok = False
    first_dur = v[1][0] - v[0][0]
    note(f"{label}: first frame duration {first_dur:.3f}s "
         f"(max {MAX_FIRST_FRAME_DUR})")
    if first_dur > MAX_FIRST_FRAME_DUR:
        note(f"TIMING FAIL ({label}): first frame held "
             f"{first_dur:.2f}s (frozen head)")
        ok = False
    early = [p for p, _ in v if p <= 2.0]
    gaps = [early[i + 1] - early[i] for i in range(len(early) - 1)]
    max_gap = max(gaps) if gaps else 0.0
    note(f"{label}: max frame gap in first 2 s: {max_gap:.3f}s "
         f"(max {MAX_EARLY_GAP})")
    if max_gap > MAX_EARLY_GAP:
        note(f"TIMING FAIL ({label}): {max_gap:.2f}s frame gap in "
             "the first 2 s (frozen head)")
        ok = False
    last_dur = v[-1][1]
    note(f"{label}: last frame duration {last_dur:.3f}s "
         f"(max {MAX_LAST_FRAME_DUR})")
    if last_dur > MAX_LAST_FRAME_DUR:
        note(f"TIMING FAIL ({label}): last frame held "
             f"{last_dur:.2f}s (static tail)")
        ok = False
    return ok


def pull(device_path, local_name):
    """adb pull, falling back to a copy via /sdcard (same as
    mapburn_check: the app cache dir needs root on some images)."""
    r = run(["adb", "pull", device_path, local_name])
    if r.returncode == 0:
        return True
    base = device_path.rsplit("/", 1)[-1]
    run(["adb", "shell", "cp", device_path, f"/sdcard/{base}"])
    r = run(["adb", "pull", f"/sdcard/{base}", local_name])
    return r.returncode == 0


def first_snapshot(note):
    """Pull the take's first map snapshot PNG from the device.
    Returns the local path or None."""
    r = run(["adb", "logcat", "-d"])
    if r.returncode != 0:
        note("MAP CHECK BROKEN: logcat read failed (adb transport)")
        return None
    stops = list(STOP_RE.finditer(r.stdout))
    if not stops:
        note("MAP CHECK BROKEN: no [MAPBURN] STOP line in logcat")
        return None
    dir_path = stops[-1].group("dir")
    r = run(["adb", "shell", "ls", dir_path])
    names = []
    for ln in r.stdout.splitlines():
        m = re.fullmatch(r"map_(\d+)\.png", ln.strip())
        if m:
            names.append((int(m.group(1)), ln.strip()))
    if not names:
        note(f"MAP CHECK BROKEN: no map_*.png in {dir_path}")
        return None
    names.sort()
    src = f"{dir_path}/{names[0][1]}"
    if not pull(src, "video-timing-snapshot.png"):
        note(f"MAP CHECK BROKEN: could not pull snapshot {src}")
        return None
    return "video-timing-snapshot.png"


def check_map(ff, orig, burned, note):
    from PIL import Image

    ok = True
    snap = first_snapshot(note)
    if snap is None:
        return False
    im = Image.open(snap)
    w, h = im.size
    skew = abs(w - h) / max(w, h)
    note(f"map snapshot {snap}: {w}x{h}px, |w-h|/max {skew:.3f} "
         f"(tol {SNAPSHOT_ASPECT_TOL})")
    if skew > SNAPSHOT_ASPECT_TOL:
        note(f"MAP FAIL: map snapshot is {w}x{h}, not square — the "
             "burn stretches it into the square design rect, so the "
             "map circle lands squashed (issue #302 defect 3)")
        ok = False
    else:
        note("MAP snapshot is square (M1 pass)")

    if not extract_frame(ff, orig, "video-timing-map-orig.png", 2.0):
        note("MAP FAIL: no original frame at t=2s")
        return False
    if not extract_frame(ff, burned, "video-timing-map.png", 2.0):
        note("MAP FAIL: no burned frame at t=2s")
        return False
    a = Image.open("video-timing-map-orig.png").convert("RGB")
    b = Image.open("video-timing-map.png").convert("RGB")
    if a.size != b.size:
        note(f"MAP FAIL: frame sizes differ {a.size} vs {b.size}")
        return False
    W, _H = a.size
    d = int(round(W * 120 / 412.0))
    pad = int(round(W * 16 / 412.0))
    pa = list(a.crop((pad, pad, pad + d, pad + d)).getdata())
    pb = list(b.crop((pad, pad, pad + d, pad + d)).getdata())
    diff = [abs(p[0] - q[0]) + abs(p[1] - q[1]) + abs(p[2] - q[2])
            for p, q in zip(pa, pb)]
    frac = sum(1 for v in diff if v > 30) / len(diff)
    xs = [i % d for i, v in enumerate(diff) if v > 30]
    width = (max(xs) - min(xs) + 1) if xs else 0
    note(f"map in-frame: diff fraction in design square {frac:.3f} "
         f"(min {MAP_MIN_DIFF_FRACTION}), changed width {width}px "
         f"vs design diameter {d}px (tol {MAP_DIAMETER_TOL})")
    if frac < MAP_MIN_DIFF_FRACTION:
        note("MAP FAIL: burned frame's map square barely differs "
             "from the original — map missing or tiny")
        ok = False
    if xs and abs(width - d) > d * MAP_DIAMETER_TOL:
        note(f"MAP FAIL: map width {width}px vs design {d}px")
        ok = False
    if ok:
        note("MAP PASS: square snapshot, map present at design size")
    return ok


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--original", default="mapburn-original.mp4")
    ap.add_argument("--burned", default="mapburn-burned.mp4")
    args = ap.parse_args()
    lines = []

    def note(s):
        print(s)
        lines.append(s)

    ff = ffmpeg_exe()
    run(["adb", "root"])  # best effort, as in mapburn_check
    ok = True
    for path, label in ((args.original, "original"),
                        (args.burned, "burned")):
        try:
            if not check_timing(ff, path, label, note):
                ok = False
        except Exception as e:  # tool error: unproven, not a pass
            note(f"TIMING CHECK BROKEN ({label}): {e}")
            ok = False
    try:
        if not check_map(ff, args.original, args.burned, note):
            ok = False
    except Exception as e:
        note(f"MAP CHECK BROKEN: {e}")
        ok = False
    # Frame strips for the artifact (best effort evidence).
    try:
        extract_frame(ff, args.burned, "video-timing-head.png", 0.0)
        v = frame_times(ff, args.burned, "v")
        if v:
            extract_frame(ff, args.burned, "video-timing-tail.png",
                          max(0.0, v[-1][0] - 0.05))
    except Exception:
        pass
    note("VIDEO-TIMING " + ("PASS" if ok else "FAIL"))
    with open("video-timing.log", "w") as f:
        f.write("\n".join(lines) + "\n")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
