#!/usr/bin/env python3
"""Video-defects hard gate (issue #302, design docs/video-defects-302-design.md).

Pure-python mp4 box parser (elst/mdhd/stts/ctts/stsz/hdlr/mvhd) + ffmpeg
frame extraction (imageio-ffmpeg in CI, system ffmpeg fallback) + Pillow
map-mask geometry. No new CI deps.

Hard gates per file (design §A4/§A5):
  audio start offset <= 0.25 s; audio-track empty edit <= 0.25 s
  container end - video end <= 0.35 s; |audio end - video end| <= 0.35 s
  |audio duration - video duration| <= 0.35 s
  first video PTS <= 0.10 s; >= 3 video frames in first 1 s
  max video PTS gap in first 3 s and last 2 s of video <= 0.50 s
  >= 2 video frames with PTS in last 1.0 s of the video track
  frame extraction at container_end-0.5 s and video_end-0.1 s yields a frame
  advisory only: mean abs diff end-2.5 s vs end-0.5 s (threshold 0.2 noted)

Logcat gates (design §A1/§A3), when --take-index is given: the take's
AUDIO-SYNC + VIDEO-START lines (nth occurrence, 0-based) must exist
(missing evidence = FAIL, not CHECK BROKEN) and satisfy the desync gate
(a)-(e) and the first-second content gate. Gate (a) uses
firstReadReturnNanos with the 0 sentinel treated as absent.

Map geometry (design §A4, amended by smoke evidence run 52895041502),
when --pair RAW BURNED is given: the diff-mask bbox is printed, and
geometry is hard-gated on the snapshot being exactly square
([MAPBURN] SNAPSHOT SIZE in logcat, width == height, width within
+-5% of 1080*120/412 scaled) plus mask bbox inside the dest rect.
The mask bbox aspect alone is scene-dependent — white map tiles on a
white test pattern shrink the mask to the colored-features band
(291x224, aspect 1.299 on a correct fix) — so aspect is advisory when
snapshot-square evidence exists, and hard ([0.95, 1.05]) when it does
not (negative control: aspect 1.198 FAILs, snapshot line missing).

Definitions (§A5): sample composition PTS = cumulative stts decoding time
+ ctts offset (absent ctts = 0), track timescale from mdhd. Track start =
min composition PTS + empty-edit duration; track end = max(composition
PTS + that sample's stts duration) + empty-edit duration. Container end =
mvhd duration / movie timescale. Supported elst shapes: none, or a single
empty edit (media_time = -1) followed by media_time = 0; anything else is
CHECK BROKEN. stsz sample count must equal sum of stts counts.

Usage:
  video_defects_check.py FILE [FILE...] [--pair RAW BURNED]
      [--take-index N] [--logcat-file PATH]
  video_defects_check.py --self-test

Without --logcat-file, logcat is read via `adb logcat -d` (smoke leg).
Exit 0 = PASS, 1 = gate FAIL, 2 = CHECK BROKEN (parse/tool failure).
Every metric is printed.
"""
import argparse
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile

AUDIO_OFFSET_MAX = 0.25
EMPTY_EDIT_MAX = 0.25
END_GAP_MAX = 0.35
DURATION_DIFF_MAX = 0.35
FIRST_VIDEO_PTS_MAX = 0.10
MAX_PTS_GAP = 0.50
MAP_ASPECT_MIN, MAP_ASPECT_MAX = 0.95, 1.05
MAP_DIFF_THRESHOLD = 32
MAP_T_SEC = 2.0


class CheckBroken(Exception):
    pass


# ---------------------------------------------------------------- mp4 parse

def _boxes(data, start, end):
    """Yield (type, payload_start, payload_end) for boxes in data[start:end]."""
    pos = start
    while pos + 8 <= end:
        size = struct.unpack(">I", data[pos:pos + 4])[0]
        typ = data[pos + 4:pos + 8].decode("latin1")
        header = 8
        if size == 1:
            if pos + 16 > end:
                raise CheckBroken(f"truncated largesize box {typ}")
            size = struct.unpack(">Q", data[pos + 8:pos + 16])[0]
            header = 16
        elif size == 0:
            size = end - pos
        if size < header or pos + size > end:
            raise CheckBroken(f"box {typ} size {size} out of bounds")
        yield typ, pos + header, pos + size
        pos += size


def _find(data, start, end, typ):
    for t, s, e in _boxes(data, start, end):
        if t == typ:
            return s, e
    return None


def _parse_mvhd(data, s, e):
    version = data[s]
    if version == 1:
        timescale, duration = struct.unpack(">IQ", data[s + 20:s + 32])
    elif version == 0:
        timescale, duration = struct.unpack(">II", data[s + 12:s + 20])
    else:
        raise CheckBroken(f"mvhd version {version}")
    if timescale == 0:
        raise CheckBroken("mvhd timescale 0")
    return timescale, duration


def _parse_mdhd(data, s, e):
    version = data[s]
    if version == 1:
        timescale, duration = struct.unpack(">IQ", data[s + 20:s + 32])
    elif version == 0:
        timescale, duration = struct.unpack(">II", data[s + 12:s + 20])
    else:
        raise CheckBroken(f"mdhd version {version}")
    if timescale == 0:
        raise CheckBroken("mdhd timescale 0")
    return timescale, duration


def _parse_hdlr(data, s, e):
    # version/flags(4) pre_defined(4) handler_type(4)
    return data[s + 8:s + 12].decode("latin1")


def _parse_elst(data, s, e, movie_timescale):
    """Return empty-edit duration in seconds (0.0 if none). Fail closed
    on any shape other than: no entries, [empty], [empty, media_time=0],
    or [media_time=0]."""
    version = data[s]
    count = struct.unpack(">I", data[s + 4:s + 8])[0]
    pos = s + 8
    entries = []
    for _ in range(count):
        if version == 1:
            seg_dur, media_time = struct.unpack(">Qq", data[pos:pos + 16])
            pos += 20  # + rate integer/fraction (2+2)
        elif version == 0:
            seg_dur, media_time = struct.unpack(">Ii", data[pos:pos + 8])
            pos += 12
        else:
            raise CheckBroken(f"elst version {version}")
        entries.append((seg_dur, media_time))
    if not entries:
        return 0.0
    empty = 0.0
    rest = entries
    if entries[0][1] == -1:
        empty = entries[0][0] / movie_timescale
        rest = entries[1:]
    if len(rest) > 1 or (rest and rest[0][1] != 0):
        raise CheckBroken(f"unsupported elst shape {entries}")
    return empty


def _parse_stts(data, s, e):
    count = struct.unpack(">I", data[s + 4:s + 8])[0]
    pos = s + 8
    entries = []
    for _ in range(count):
        n, delta = struct.unpack(">II", data[pos:pos + 8])
        pos += 8
        entries.append((n, delta))
    return entries


def _parse_ctts(data, s, e):
    version = data[s]
    count = struct.unpack(">I", data[s + 4:s + 8])[0]
    pos = s + 8
    entries = []
    for _ in range(count):
        n = struct.unpack(">I", data[pos:pos + 4])[0]
        if version == 1:
            offset = struct.unpack(">i", data[pos + 4:pos + 8])[0]
        elif version == 0:
            offset = struct.unpack(">I", data[pos + 4:pos + 8])[0]
        else:
            raise CheckBroken(f"ctts version {version}")
        pos += 8
        entries.append((n, offset))
    return entries


def _parse_stsz_count(data, s, e):
    # version/flags(4) sample_size(4) sample_count(4)
    return struct.unpack(">I", data[s + 8:s + 12])[0]


class Track:
    def __init__(self, kind, timescale, empty_edit_s, pts_s, durations_s):
        self.kind = kind  # 'vide' / 'soun'
        self.timescale = timescale
        self.empty_edit_s = empty_edit_s
        self.pts_s = pts_s  # composition PTS, seconds, incl. empty edit
        self.durations_s = durations_s

    @property
    def start_s(self):
        return min(self.pts_s)

    @property
    def end_s(self):
        return max(p + d for p, d in zip(self.pts_s, self.durations_s))

    @property
    def duration_s(self):
        return self.end_s - self.start_s


def parse_mp4(path):
    """Return (container_end_s, {kind: Track}). Raises CheckBroken."""
    try:
        with open(path, "rb") as f:
            data = f.read()
    except OSError as exc:
        raise CheckBroken(f"cannot read {path}: {exc}")
    if len(data) < 8:
        raise CheckBroken(f"{path}: too small ({len(data)} bytes)")
    moov = _find(data, 0, len(data), "moov")
    if moov is None:
        raise CheckBroken(f"{path}: no moov box")
    mvhd = _find(data, moov[0], moov[1], "mvhd")
    if mvhd is None:
        raise CheckBroken(f"{path}: no mvhd box")
    movie_ts, movie_dur = _parse_mvhd(data, mvhd[0], mvhd[1])
    container_end = movie_dur / movie_ts

    tracks = {}
    for typ, ts, te in _boxes(data, moov[0], moov[1]):
        if typ != "trak":
            continue
        mdia = _find(data, ts, te, "mdia")
        if mdia is None:
            raise CheckBroken(f"{path}: trak without mdia")
        mdhd = _find(data, mdia[0], mdia[1], "mdhd")
        hdlr = _find(data, mdia[0], mdia[1], "hdlr")
        if mdhd is None or hdlr is None:
            raise CheckBroken(f"{path}: mdia without mdhd/hdlr")
        timescale, _ = _parse_mdhd(data, mdhd[0], mdhd[1])
        kind = _parse_hdlr(data, hdlr[0], hdlr[1])
        if kind not in ("vide", "soun"):
            continue
        if kind in tracks:
            raise CheckBroken(f"{path}: duplicate {kind} track")

        empty_edit = 0.0
        edts = _find(data, ts, te, "edts")
        if edts is not None:
            elst = _find(data, edts[0], edts[1], "elst")
            if elst is not None:
                empty_edit = _parse_elst(data, elst[0], elst[1], movie_ts)

        minf = _find(data, mdia[0], mdia[1], "minf")
        stbl = _find(data, minf[0], minf[1], "stbl") if minf else None
        if stbl is None:
            raise CheckBroken(f"{path}: {kind} track without stbl")
        stts_box = _find(data, stbl[0], stbl[1], "stts")
        stsz_box = _find(data, stbl[0], stbl[1], "stsz")
        if stts_box is None or stsz_box is None:
            raise CheckBroken(f"{path}: {kind} track without stts/stsz")
        stts = _parse_stts(data, stts_box[0], stts_box[1])
        sample_count = _parse_stsz_count(data, stsz_box[0], stsz_box[1])
        if sum(n for n, _ in stts) != sample_count:
            raise CheckBroken(
                f"{path}: {kind} stsz count {sample_count} != "
                f"stts sum {sum(n for n, _ in stts)}")
        if sample_count == 0:
            raise CheckBroken(f"{path}: {kind} track has 0 samples")

        ctts = []
        ctts_box = _find(data, stbl[0], stbl[1], "ctts")
        if ctts_box is not None:
            ctts = _parse_ctts(data, ctts_box[0], ctts_box[1])
            if sum(n for n, _ in ctts) != sample_count:
                raise CheckBroken(
                    f"{path}: {kind} ctts sum != stsz count {sample_count}")

        # Expand per-sample decode time, duration, composition offset.
        decode = []
        durations = []
        t = 0
        for n, delta in stts:
            for _ in range(n):
                decode.append(t)
                durations.append(delta)
                t += delta
        offsets = [0] * sample_count
        idx = 0
        for n, offset in ctts:
            for _ in range(n):
                offsets[idx] = offset
                idx += 1
        pts_s = [(d + o) / timescale + empty_edit
                 for d, o in zip(decode, offsets)]
        durations_s = [d / timescale for d in durations]
        tracks[kind] = Track(kind, timescale, empty_edit, pts_s, durations_s)

    if "vide" not in tracks:
        raise CheckBroken(f"{path}: no video track")
    return container_end, tracks


# ------------------------------------------------------------------- frames

def ffmpeg_exe():
    try:
        import imageio_ffmpeg
        return imageio_ffmpeg.get_ffmpeg_exe()
    except Exception:
        exe = shutil.which("ffmpeg")
        if exe:
            return exe
        raise CheckBroken("no ffmpeg (imageio-ffmpeg or system) available")


def extract_frame(mp4, out_png, t_sec):
    """Single frame at/after t_sec (ffmpeg -ss semantics: first frame
    with PTS >= t). True iff a non-empty PNG was written."""
    if os.path.exists(out_png):
        os.remove(out_png)
    r = subprocess.run(
        [ffmpeg_exe(), "-y", "-ss", f"{t_sec:.3f}", "-i", mp4,
         "-frames:v", "1", "-f", "image2", out_png],
        capture_output=True, text=True, errors="replace")
    return (r.returncode == 0 and os.path.exists(out_png)
            and os.path.getsize(out_png) > 0)


def extract_displayed_frame(mp4, out_png, t_sec, video):
    """Frame DISPLAYED at t_sec (design §A4 existence): a sample must
    cover t (PTS <= t < PTS+duration, from the parser) and extracting
    that sample must yield a frame. Plain `ffmpeg -ss t` cannot express
    this: it returns the first frame with PTS >= t, so at
    video_end-0.1 s (last frame duration ~0.17 s on the emulator) it
    yields nothing even on a correct file."""
    covering = None
    for pts, dur in zip(video.pts_s, video.durations_s):
        if pts <= t_sec < pts + dur and (covering is None or pts > covering):
            covering = pts
    if covering is None:
        return False
    return extract_frame(mp4, out_png, max(0.0, covering - 0.001))


def mean_abs_diff(png_a, png_b):
    from PIL import Image
    a = Image.open(png_a).convert("RGB")
    b = Image.open(png_b).convert("RGB")
    if a.size != b.size:
        raise CheckBroken(f"frame size mismatch {a.size} vs {b.size}")
    pa, pb = list(a.getdata()), list(b.getdata())
    total = sum(abs(x[0] - y[0]) + abs(x[1] - y[1]) + abs(x[2] - y[2])
                for x, y in zip(pa, pb))
    return total / (len(pa) * 3)


def map_mask_bbox(raw_png, burned_png):
    """Robust diff-mask bbox per design §A4. Returns (w, h, mask_px,
    region_area, frame_w) or raises CheckBroken when the map is absent
    (mask < 1% of region: gate cannot judge)."""
    from PIL import Image
    raw = Image.open(raw_png).convert("RGB")
    burned = Image.open(burned_png).convert("RGB")
    if raw.size != burned.size:
        raise CheckBroken(f"pair frame size mismatch {raw.size} vs {burned.size}")
    frame_w = raw.size[0]
    side = int(min(600, frame_w) * frame_w / 1080) if frame_w > 1080 \
        else min(600, frame_w)
    side = max(1, min(side, raw.size[0], raw.size[1]))
    raw = raw.crop((0, 0, side, side))
    burned = burned.crop((0, 0, side, side))
    rp, bp = list(raw.getdata()), list(burned.getdata())
    row_counts = [0] * side
    col_counts = [0] * side
    mask_px = 0
    for i, (x, y) in enumerate(zip(rp, bp)):
        if max(abs(x[0] - y[0]), abs(x[1] - y[1]),
               abs(x[2] - y[2])) > MAP_DIFF_THRESHOLD:
            mask_px += 1
            row_counts[i // side] += 1
            col_counts[i % side] += 1
    region_area = side * side
    if mask_px < 0.01 * region_area:
        raise CheckBroken(
            f"map mask {mask_px}px < 1% of region {region_area}px "
            f"(map absent, gate cannot judge)")
    rows = [r for r, c in enumerate(row_counts) if c >= 5]
    cols = [c for c, n in enumerate(col_counts) if n >= 5]
    if not rows or not cols:
        raise CheckBroken("map mask has no row/column with >=5 mask pixels")
    return (cols[-1] - cols[0] + 1, rows[-1] - rows[0] + 1,
            mask_px, region_area, frame_w)


# ------------------------------------------------------------------- logcat

KV_RE = re.compile(r"(\w+)=(-?\d+(?:\.\d+)?|true|false)")


def parse_kv_line(line):
    out = {}
    for k, v in KV_RE.findall(line):
        if v in ("true", "false"):
            out[k] = v == "true"
        elif "." in v:
            out[k] = float(v)
        else:
            out[k] = int(v)
    return out


def read_logcat(path):
    if path:
        try:
            with open(path, errors="replace") as f:
                return f.read()
        except OSError as exc:
            raise CheckBroken(f"cannot read logcat file {path}: {exc}")
    r = subprocess.run(["adb", "logcat", "-d"], capture_output=True,
                       text=True, errors="replace")
    if r.returncode != 0:
        raise CheckBroken(
            f"adb logcat failed exit {r.returncode}: "
            f"{(r.stderr or '').strip()[-200:]}")
    return r.stdout


def take_lines(logcat_text, marker, take_index):
    # take_index -1 = last occurrence: the long leg's logcat-full.txt
    # may have rotated the 6 s take's lines out of the buffer, so the
    # long take is the last (often only) AUDIO-SYNC present
    # (run 52907801542: 1 present, the long take's).
    lines = [ln for ln in logcat_text.splitlines() if marker in ln]
    if not lines:
        return None, 0
    if take_index == -1:
        return lines[-1], len(lines)
    if take_index >= len(lines):
        return None, len(lines)
    return lines[take_index], len(lines)


# --------------------------------------------------------------------- gate

class Gate:
    def __init__(self):
        self.failures = []

    def check(self, ok, label, detail):
        print(f"  {'PASS' if ok else 'FAIL'} {label}: {detail}")
        if not ok:
            self.failures.append(f"{label}: {detail}")
        return ok


def check_file(path, gate, tmpdir):
    print(f"== {path}")
    container_end, tracks = parse_mp4(path)
    video = tracks["vide"]
    audio = tracks.get("soun")
    vpts = sorted(video.pts_s)
    print(f"  containerEnd={container_end:.3f}s "
          f"videoStart={video.start_s:.3f}s videoEnd={video.end_s:.3f}s "
          f"videoFrames={len(vpts)} videoEmptyEdit={video.empty_edit_s:.3f}s")
    if audio is not None:
        print(f"  audioStart={audio.start_s:.3f}s audioEnd={audio.end_s:.3f}s "
              f"audioSamples={len(audio.pts_s)} "
              f"audioEmptyEdit={audio.empty_edit_s:.3f}s")
    else:
        print("  audio: NO AUDIO TRACK")

    gate.check(vpts[0] <= FIRST_VIDEO_PTS_MAX, "firstVideoPts",
               f"{vpts[0]:.3f}s <= {FIRST_VIDEO_PTS_MAX}s")
    first1 = sum(1 for p in vpts if p <= 1.0)
    gate.check(first1 >= 3, "framesFirst1s", f"{first1} >= 3")
    gaps_first3 = [b - a for a, b in zip(vpts, vpts[1:]) if a < 3.0]
    gate.check(not gaps_first3 or max(gaps_first3) <= MAX_PTS_GAP,
               "maxGapFirst3s",
               f"{max(gaps_first3) if gaps_first3 else 0:.3f}s <= {MAX_PTS_GAP}s")
    tail_start = video.end_s - 2.0
    gaps_last2 = [b - a for a, b in zip(vpts, vpts[1:]) if b > tail_start]
    gate.check(not gaps_last2 or max(gaps_last2) <= MAX_PTS_GAP,
               "maxGapLast2s",
               f"{max(gaps_last2) if gaps_last2 else 0:.3f}s <= {MAX_PTS_GAP}s")
    last1 = sum(1 for p in vpts if p > video.end_s - 1.0)
    gate.check(last1 >= 2, "framesLast1s", f"{last1} >= 2")

    gate.check(container_end - video.end_s <= END_GAP_MAX,
               "containerMinusVideoEnd",
               f"{container_end - video.end_s:.3f}s <= {END_GAP_MAX}s")
    if audio is None:
        gate.check(False, "audioPresent", "no audio track")
    else:
        offset = audio.start_s - video.start_s
        gate.check(abs(offset) <= AUDIO_OFFSET_MAX, "audioStartOffset",
                   f"{offset:.3f}s within +-{AUDIO_OFFSET_MAX}s")
        gate.check(audio.empty_edit_s <= EMPTY_EDIT_MAX, "audioEmptyEdit",
                   f"{audio.empty_edit_s:.3f}s <= {EMPTY_EDIT_MAX}s")
        gate.check(abs(audio.end_s - video.end_s) <= END_GAP_MAX,
                   "audioVideoEndDiff",
                   f"{abs(audio.end_s - video.end_s):.3f}s <= {END_GAP_MAX}s")
        gate.check(abs(audio.duration_s - video.duration_s) <= DURATION_DIFF_MAX,
                   "audioVideoDurationDiff",
                   f"{abs(audio.duration_s - video.duration_s):.3f}s "
                   f"<= {DURATION_DIFF_MAX}s")

    # Frame existence at the tail (design §A4) + advisory end diff.
    tag = re.sub(r"\W+", "_", os.path.basename(path))
    end_png = os.path.join(tmpdir, f"{tag}-end05.png")
    t_end = max(0.0, container_end - 0.5)
    gate.check(extract_displayed_frame(path, end_png, t_end, video),
               "frameAtContainerEnd-0.5",
               f"frame displayed at t={t_end:.3f}s exists")
    vend_png = os.path.join(tmpdir, f"{tag}-vend01.png")
    t_vend = max(0.0, video.end_s - 0.1)
    gate.check(extract_displayed_frame(path, vend_png, t_vend, video),
               "frameAtVideoEnd-0.1",
               f"frame displayed at t={t_vend:.3f}s exists")
    early_png = os.path.join(tmpdir, f"{tag}-end25.png")
    t_early = max(0.0, container_end - 2.5)
    if extract_displayed_frame(path, early_png, t_early, video) \
            and os.path.exists(end_png) and os.path.getsize(end_png) > 0:
        try:
            diff = mean_abs_diff(early_png, end_png)
            print(f"  ADVISORY endDiff(end-2.5 vs end-0.5)={diff:.3f} "
                  f"(threshold 0.2 noted; never a hard FAIL, design §A4)")
        except Exception as exc:
            print(f"  ADVISORY endDiff unavailable: {exc}")
    else:
        print("  ADVISORY endDiff unavailable: frame extraction failed")
    return container_end, tracks


def check_logcat(logcat_text, take_index, gate):
    print(f"== logcat takeIndex={take_index}")
    audio_line, n_audio = take_lines(logcat_text, "AUDIO-SYNC", take_index)
    video_line, n_video = take_lines(logcat_text, "VIDEO-START", take_index)
    print(f"  AUDIO-SYNC lines={n_audio} VIDEO-START lines={n_video}")
    if audio_line is None:
        gate.check(False, "audioSyncPresent",
                   f"missing AUDIO-SYNC for take {take_index} "
                   f"({n_audio} present) — missing evidence is FAIL")
        a = {}
    else:
        print(f"  {audio_line.strip()[-600:]}")
        a = parse_kv_line(audio_line)
    if video_line is None:
        gate.check(False, "videoStartPresent",
                   f"missing VIDEO-START for take {take_index} "
                   f"({n_video} present) — missing evidence is FAIL")
        v = {}
    else:
        print(f"  {video_line.strip()[-600:]}")
        v = parse_kv_line(video_line)
    if not a and not v:
        return

    def req(d, key, label):
        if key not in d:
            gate.check(False, label, f"field {key} missing")
            return None
        return d[key]

    if a:
        epoch = req(a, "epochNanos", "gateA")
        discarded = req(a, "discardedFramesPreEpoch", "gateA")
        first_read = a.get("firstReadReturnNanos", 0)
        # 0 sentinel = absent, never a timestamp (verdict implementer note).
        first_read_delta_ms = None
        if first_read:
            first_read_delta_ms = (first_read - epoch) / 1e6 if epoch else None
        gate_a = (discarded is not None and discarded > 0) or (
            first_read_delta_ms is not None and first_read_delta_ms <= 250)
        gate.check(bool(gate_a), "desyncGateA",
                   f"discardedFramesPreEpoch={discarded} "
                   f"firstReadReturnDeltaMs="
                   f"{'absent' if first_read_delta_ms is None else round(first_read_delta_ms, 1)} "
                   f"(need discarded>0 or delta<=250)")

        retained = req(a, "retainedFrames", "gateB")
        rate = req(a, "sampleRate", "gateB")
        last_read = req(a, "lastReadReturnNanos", "gateB")
        first_pts_us = req(a, "firstRetainedPtsUs", "gateB")
        late = a.get("audioLateStart")
        if None not in (retained, rate, last_read, first_pts_us, epoch) and rate:
            capture_start = epoch + (first_pts_us * 1000 if late else 0)
            retained_dur = retained / rate
            wall_dur = (last_read - capture_start) / 1e9
            gate.check(abs(retained_dur - wall_dur) <= 0.35, "desyncGateB",
                       f"|retained {retained_dur:.3f}s - wall {wall_dur:.3f}s| "
                       f"= {abs(retained_dur - wall_dur):.3f}s <= 0.35s "
                       f"(audioLateStart={late})")
        total = req(a, "totalFramesRead", "counterInvariant")
        if None not in (total, discarded, retained):
            gate.check(total == discarded + retained, "counterInvariant",
                       f"totalFramesRead={total} == discarded {discarded} "
                       f"+ retained {retained}")

        clamp = req(a, "clampCount", "gateD")
        drop_v = req(a, "muxerDroppedVideo", "gateD")
        drop_a = req(a, "muxerDroppedAudio", "gateD")
        input_dropped = a.get("inputBufferDropped", 0)
        gate.check(clamp == 0 and drop_v == 0 and drop_a == 0
                   and input_dropped == 0, "desyncGateD",
                   f"clampCount={clamp} muxerDroppedVideo={drop_v} "
                   f"muxerDroppedAudio={drop_a} "
                   f"inputBufferDropped={input_dropped} (all must be 0)")

        submitted = req(a, "videoSubmitted", "gateE")
        written = req(a, "videoWritten", "gateE")
        if None not in (submitted, written):
            allowance = max(2, 0.01 * submitted)
            gate.check(submitted - written <= allowance, "desyncGateE",
                       f"submitted-written={submitted - written} "
                       f"<= max(2,1%)={allowance:.1f}")

    if v:
        first_submit = req(v, "firstSubmitPtsUs", "videoStart")
        if first_submit is not None:
            gate.check(first_submit <= 100_000, "firstSubmitPts",
                       f"{first_submit}us <= 100000us")
        distinct = req(v, "distinctCamTsFirst1s", "videoStart")
        if distinct is not None:
            gate.check(distinct >= 3, "distinctCamTsFirst1s",
                       f"{distinct} >= 3")
        max_gap = req(v, "maxDistinctGapMsFirst1s", "videoStart")
        if max_gap is not None:
            gate.check(max_gap <= 500, "maxDistinctGapFirst1s",
                       f"{max_gap}ms <= 500ms")
        sub1 = req(v, "submittedFirst1s", "videoStart")
        wr1 = req(v, "writtenFirst1s", "videoStart")
        if None not in (sub1, wr1):
            gate.check(wr1 == sub1, "writtenEqualsSubmittedFirst1s",
                       f"writtenFirst1s={wr1} == submittedFirst1s={sub1}")


def snapshot_size(logcat_text, take_index):
    line, _ = take_lines(logcat_text, "SNAPSHOT SIZE", take_index)
    if line is None:
        return None
    kv = parse_kv_line(line)
    if "width" in kv and "height" in kv:
        return kv["width"], kv["height"]
    return None


def check_map_pair(raw, burned, gate, tmpdir, snap_size=None,
                   snapshot_required=False):
    print(f"== map pair raw={raw} burned={burned} t={MAP_T_SEC}s")
    raw_png = os.path.join(tmpdir, "map-raw.png")
    burned_png = os.path.join(tmpdir, "map-burned.png")
    if not extract_frame(raw, raw_png, MAP_T_SEC):
        raise CheckBroken(f"no frame from {raw} at t={MAP_T_SEC}")
    if not extract_frame(burned, burned_png, MAP_T_SEC):
        raise CheckBroken(f"no frame from {burned} at t={MAP_T_SEC}")
    w, h, mask_px, region_area, frame_w = map_mask_bbox(raw_png, burned_png)
    aspect = w / h
    expected_w = 1080 * 120 / 412 * frame_w / 1080
    print(f"  mask bbox w={w} h={h} aspect={aspect:.3f} maskPx={mask_px} "
          f"regionArea={region_area} frameWidth={frame_w} "
          f"expectedWidth={expected_w:.1f}")
    # Mask bbox must fit inside the square dest rect (a squashed or
    # oversized draw that overflows the rect still fails here).
    gate.check(w <= expected_w * 1.05 and h <= expected_w * 1.05,
               "mapMaskWithinDestRect",
               f"bbox {w}x{h} within dest {expected_w:.1f}x{expected_w:.1f} (+5%)")
    if snap_size is not None:
        snap_w, snap_h = snap_size
        print(f"  snapshot size {snap_w}x{snap_h}")
        gate.check(snap_w == snap_h, "snapshotSquare",
                   f"{snap_w}x{snap_h} exactly square")
        gate.check(abs(snap_w - expected_w) <= 0.05 * expected_w,
                   "snapshotWidth",
                   f"{snap_w} within +-5% of {expected_w:.1f}")
        print(f"  ADVISORY mapAspect={aspect:.3f} (mask is "
              f"scene-dependent; geometry proven by square snapshot + "
              f"square dest rect)")
    else:
        if snapshot_required:
            gate.check(False, "snapshotSquare",
                       "missing [MAPBURN] SNAPSHOT SIZE line for this "
                       "take — missing evidence is FAIL")
        gate.check(MAP_ASPECT_MIN <= aspect <= MAP_ASPECT_MAX, "mapAspect",
                   f"{aspect:.3f} in [{MAP_ASPECT_MIN}, {MAP_ASPECT_MAX}]")
        gate.check(abs(w - expected_w) <= 0.05 * expected_w, "mapWidth",
                   f"{w} within +-5% of {expected_w:.1f}")


# ----------------------------------------------------------------- self-test

def _box(typ, payload):
    return struct.pack(">I", 8 + len(payload)) + typ.encode() + payload


def _synthetic_mp4(audio_empty_edit_s, audio_first_pts_s=0.0):
    """Minimal mp4 boxes: 10 s video (300 frames @30fps, timescale 90000),
    10 s audio (AAC 1024/48000), optional audio empty edit. Parser only —
    no media data; frame gates are not exercised here."""
    movie_ts = 1000
    mvhd = _box("mvhd", b"\x00\x00\x00\x00" + struct.pack(
        ">IIII", 0, 0, movie_ts, 10000) + b"\x00" * 80)

    def trak(kind, timescale, stts_entries, empty_edit_s):
        mdhd = _box("mdhd", b"\x00\x00\x00\x00" + struct.pack(
            ">IIII", 0, 0, timescale, 0) + b"\x00" * 4)
        hdlr = _box("hdlr", b"\x00\x00\x00\x00" + struct.pack(">I", 0)
                    + kind.encode() + b"\x00" * 12)
        stts = _box("stts", b"\x00\x00\x00\x00" + struct.pack(
            ">I", len(stts_entries)) + b"".join(
            struct.pack(">II", n, d) for n, d in stts_entries))
        count = sum(n for n, _ in stts_entries)
        stsz = _box("stsz", b"\x00\x00\x00\x00" + struct.pack(">II", 0, count))
        stbl = _box("stbl", stts + stsz)
        minf = _box("minf", stbl)
        mdia = _box("mdia", mdhd + hdlr + minf)
        edts = b""
        if empty_edit_s > 0:
            elst = _box("elst", b"\x00\x00\x00\x00" + struct.pack(">I", 2)
                        + struct.pack(">Ii", int(empty_edit_s * movie_ts), -1)
                        + b"\x00\x01\x00\x00"
                        + struct.pack(">Ii", 10000, 0) + b"\x00\x01\x00\x00")
            edts = _box("edts", elst)
        return _box("trak", edts + mdia)

    video = trak("vide", 90000, [(300, 3000)], 0.0)
    # Audio samples all start at audio_first_pts_s via one long first delta
    # is not expressible; the empty edit carries the offset, as in the
    # real artifact. audio_first_pts_s kept for the caller's intent.
    audio = trak("soun", 48000, [(469, 1024)], audio_empty_edit_s)
    moov = _box("moov", mvhd + video + audio)
    ftyp = _box("ftyp", b"isom\x00\x00\x00\x00isomiso2")
    return ftyp + moov


def self_test():
    failures = []
    with tempfile.TemporaryDirectory() as td:
        for name, empty, expect_offset, expect_fail in (
                ("offset-1.868", 1.868, 1.868, True),
                ("zero-offset", 0.0, 0.0, False)):
            path = os.path.join(td, name + ".mp4")
            with open(path, "wb") as f:
                f.write(_synthetic_mp4(empty))
            container_end, tracks = parse_mp4(path)
            offset = tracks["soun"].start_s - tracks["vide"].start_s
            ok = abs(offset - expect_offset) < 0.001
            gate_fail = abs(offset) > AUDIO_OFFSET_MAX
            print(f"self-test {name}: containerEnd={container_end:.3f} "
                  f"audioStart={tracks['soun'].start_s:.3f} "
                  f"videoEnd={tracks['vide'].end_s:.3f} offset={offset:.3f} "
                  f"gateFail={gate_fail} expectedFail={expect_fail}")
            if not ok or gate_fail != expect_fail:
                failures.append(name)
    if failures:
        print(f"SELF-TEST FAIL: {failures}")
        return 1
    print("SELF-TEST PASS")
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("files", nargs="*")
    ap.add_argument("--pair", nargs=2, metavar=("RAW", "BURNED"))
    ap.add_argument("--take-index", type=int, default=None,
                    help="nth AUDIO-SYNC/VIDEO-START occurrence, "
                         "0-based; -1 = last")
    ap.add_argument("--logcat-file", default=None)
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()

    if args.self_test:
        try:
            return self_test()
        except CheckBroken as exc:
            print(f"VIDEO-DEFECTS CHECK BROKEN: {exc}")
            return 2
    if not args.files and not args.pair:
        ap.error("give at least one FILE or --pair RAW BURNED")

    gate = Gate()
    try:
        logcat_text = None
        if args.take_index is not None:
            logcat_text = read_logcat(args.logcat_file)
        with tempfile.TemporaryDirectory() as tmpdir:
            for path in args.files:
                check_file(path, gate, tmpdir)
            if args.pair:
                snap = (snapshot_size(logcat_text, args.take_index)
                        if logcat_text is not None else None)
                check_map_pair(args.pair[0], args.pair[1], gate, tmpdir,
                               snap_size=snap,
                               snapshot_required=args.take_index is not None)
            if args.take_index is not None:
                check_logcat(logcat_text, args.take_index, gate)
    except CheckBroken as exc:
        print(f"VIDEO-DEFECTS CHECK BROKEN: {exc}")
        return 2
    if gate.failures:
        print(f"VIDEO-DEFECTS FAIL ({len(gate.failures)} gate(s)):")
        for f in gate.failures:
            print(f"  - {f}")
        return 1
    print("VIDEO-DEFECTS PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
