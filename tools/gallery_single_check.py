#!/usr/bin/env python3
"""Issue #284 single-gallery-video checker (emulator smoke test leg).

Runs after tools/mapburn_check.py in the smoke job's main leg. The
map-burn check proves the burn itself (cache files: the burned video
carries the map); this check proves the DELIVERY: after one recording
with the map on, the gallery must hold exactly ONE new video, and
that video — not a second one — must be the one carrying the map.

  1. a [MAPBURN] DONE line exists (the burn finished; original path
     taken from it);
  2. MediaStore holds exactly one video row with date_added >= the
     recording start (rows are polled until the set settles, so a
     late duplicate insert is still caught);
  3. that row's file, pulled from the device, differs from the
     original cache file in the top-left map rect (mean abs diff
     > 5.0, same gate as mapburn_check) — i.e. the single gallery
     video IS the burned one.

SKIP (exit 0) only in the mapburn_check environment case: the
emulator's decoders cannot run the burn at all (a [MAPBURN] FAILED
line carrying "yielded no input buffer" or "no progress in") and no
DONE line exists. Any other outcome without a DONE line fails.

Usage: python3 tools/gallery_single_check.py \
    --rec-start-file /tmp/smoke-rec-start.txt [--timeout-secs 180]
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

# Map rect at 1080p and diff floor: same gate as tools/mapburn_check.py
# (design §4: 315 px diameter, 42 px padding, top-left).
MAP_RECT = (42, 42, 357, 357)
MIN_MEAN_DIFF = 5.0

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


def mediastore_rows():
    """All video rows in MediaStore, or None when the query itself
    failed (adb/provider error) — a failed query proves nothing
    about the gallery (issue #155 R7). No --sort: adb shell re-splits
    args (see longrec_check.py)."""
    r = run([
        "adb", "shell", "content", "query",
        "--uri", "content://media/external/video/media",
        "--projection", "_id:_data:duration:_size:date_added",
    ])
    if r.returncode != 0:
        return None
    rows = []
    out = (r.stdout or "") + (r.stderr or "")
    for line in out.splitlines():
        line = line.strip()
        if not line.startswith("Row:"):
            continue
        rid = re.search(r"_id=(\d+)", line)
        data = re.search(r"_data=(\S+?),", line)
        added = re.search(r"date_added=(\d+)", line)
        size = re.search(r"_size=(\d+)", line)
        if rid is None or data is None or added is None:
            continue
        rows.append({
            "id": int(rid.group(1)),
            "data": data.group(1),
            "date_added": int(added.group(1)),
            "size": int(size.group(1)) if size else 0,
        })
    return rows


def pull(device_path, local_name):
    """adb pull, falling back to a copy via /sdcard (same as
    mapburn_check.py)."""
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
    ap.add_argument("--rec-start-file", default="/tmp/smoke-rec-start.txt",
                    help="file holding the recording-start epoch seconds "
                    "(written by the workflow before the Start tap)")
    ap.add_argument("--timeout-secs", type=int, default=180)
    ap.add_argument("--settle-secs", type=int, default=30)
    args = ap.parse_args()
    log_lines = []

    def note(s):
        print(s)
        log_lines.append(s)

    try:
        with open(args.rec_start_file) as f:
            rec_start = int(f.read().strip())
    except Exception as e:
        note(f"GALLERY-SINGLE FAIL: cannot read rec-start file "
             f"{args.rec_start_file}: {e}")
        return finish(log_lines, 1)
    note(f"recording start epoch: {rec_start}")

    run(["adb", "root"])  # best effort; the /sdcard fallback covers no-root
    deadline = time.time() + args.timeout_secs
    done = None
    wedge = None
    reads_ok = 0
    last_read_ok = False
    last_error = ""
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
            note("GALLERY-SINGLE SKIP: emulator decoder cannot run the "
                 f"burn ({wedge}) — single-video delivery proof needs "
                 "a burn that can run (see mapburn_check.py)")
            return finish(log_lines, 0)
        if last_read_ok and reads_ok > 0:
            note("GALLERY-SINGLE FAIL: no [MAPBURN] DONE line and no "
                 "decoder-wedge FAILED line — the burn neither "
                 "finished nor hit the known emulator wedge")
        else:
            note("GALLERY-SINGLE CHECK BROKEN: logcat read ERRORED — "
                 f"adb transport failure ({last_error}); the burn is "
                 "unproven, not disproven")
        return finish(log_lines, 1)
    d = done.groupdict()
    note(f"MAPBURN DONE original={d['orig']} burned={d['burned']} "
         f"mapFrames={d['frames']} words={d['words']}")

    # Poll MediaStore until the set of rows from this recording is
    # stable across two consecutive reads (or the settle window
    # ends): the pre-#284 duplicate was inserted by the burn itself,
    # so the count is only meaningful once inserts have stopped.
    settle_deadline = time.time() + args.settle_secs
    prev_ids = None
    fresh = None
    while True:
        rows = mediastore_rows()
        if rows is None:
            note("GALLERY-SINGLE CHECK BROKEN: MediaStore query "
                 "ERRORED — adb/provider failure; the gallery state "
                 "is unproven, not disproven")
            return finish(log_lines, 1)
        fresh = [r for r in rows if r["date_added"] >= rec_start]
        ids = sorted(r["id"] for r in fresh)
        if ids == prev_ids or time.time() >= settle_deadline:
            break
        prev_ids = ids
        time.sleep(5)
    note(f"gallery rows with date_added >= rec-start: {len(fresh)}")
    for r in fresh:
        note(f"  row id={r['id']} data={r['data']} size={r['size']} "
             f"date_added={r['date_added']}")
    if len(fresh) != 1:
        note(f"GALLERY-SINGLE FAIL: expected exactly 1 gallery video "
             f"for this recording, found {len(fresh)} — the take "
             "landed in the gallery more than once (issue #284) or "
             "not at all")
        return finish(log_lines, 1)
    row = fresh[0]
    if row["size"] == 0:
        note("GALLERY-SINGLE FAIL: the single gallery row is empty")
        return finish(log_lines, 1)
    if not pull(row["data"], "gallery-single.mp4"):
        note(f"GALLERY-SINGLE FAIL: could not pull gallery file "
             f"{row['data']}")
        return finish(log_lines, 1)
    if not pull(d["orig"], "gallery-single-original.mp4"):
        note(f"GALLERY-SINGLE FAIL: could not pull original {d['orig']}")
        return finish(log_lines, 1)
    if not extract_frame("gallery-single.mp4", "gallery-single.png"):
        note("GALLERY-SINGLE FAIL: no frame from the gallery video")
        return finish(log_lines, 1)
    if not extract_frame("gallery-single-original.mp4",
                         "gallery-single-original.png"):
        note("GALLERY-SINGLE FAIL: no frame from the original")
        return finish(log_lines, 1)
    diff = mean_abs_diff("gallery-single.png", "gallery-single-original.png")
    if diff is None:
        note("GALLERY-SINGLE FAIL: frame comparison failed")
        return finish(log_lines, 1)
    note(f"map-rect mean abs diff (gallery video vs original): "
         f"{diff:.2f} (threshold {MIN_MEAN_DIFF})")
    if diff <= MIN_MEAN_DIFF:
        note("GALLERY-SINGLE FAIL: the single gallery video's map "
             "rect looks the same as the original — the gallery kept "
             "the no-map video (issue #284)")
        return finish(log_lines, 1)
    note("GALLERY-SINGLE PASS: exactly one gallery video for the "
         "recording, and it carries the map")
    return finish(log_lines, 0)


def finish(log_lines, code):
    with open("gallery-single.log", "w") as f:
        f.write("\n".join(log_lines) + "\n")
    return code


if __name__ == "__main__":
    sys.exit(main())
