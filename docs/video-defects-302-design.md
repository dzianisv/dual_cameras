# Video defects (issue #302): start lag, static tail, map aspect — design

**Status:** Stage A design, awaiting review PASS before implementation ·
**Issue:** #302 · **Base:** main `395a7e6` · **Skill:** eng-workflow (Stage 1+2,
bug lane with design doc because the fix touches A/V sync invariants)

Den's report on 0.5.34 (Pixel): first seconds lag/static, end of video
static, map circle ratio broken. All three reproduce in the existing
emulator smoke artifact — no new diagnostic run was needed.

## Context brief

- **Recording:** Dart `_record()` (`example/lib/main.dart:3489`) →
  `RenderThread.startRecording` (GL thread): builds `Muxer`, surface-input
  `VideoEncoder`, `AudioEncoder.prepare()`, then takes the shared A/V epoch
  `startNanos` (`RenderThread.kt:223`, PR #235), `AudioEncoder.begin(epoch)`,
  `recording=true`. Each back-camera frame: `DualCompositor` composite →
  preview blit + encoder blit stamped `System.nanoTime()-startNanos`
  (`RenderThread.kt:402-404`). Audio: `AudioRecord` → AAC, PTS from
  `AudioRecord.getTimestamp(TIMEBASE_MONOTONIC)` anchor minus epoch
  (`AudioEncoder.kt:147-174`). `Muxer` starts only after BOTH track formats
  arrive; samples written before start are silently dropped (`Muxer.kt:54`).
  Stop: `recording=false`, `aenc.stop()`, `venc.signalEndOfStream()`, then a
  fixed 150 ms delay → `venc.release()` + `mux.stopAndRelease()`
  (`RenderThread.kt:245-270`).
- **Map capture:** 2 fps `RepaintBoundary.toImage(pixelRatio)` snapshots of
  the whole `MapCircle` widget (`main.dart:3589`, tick `main.dart:1632`),
  manifest of take-relative `tMs`. `MapCircle` is a `Column`: 120×120 circle
  + place-name pill + OSM attribution (`ui/map_circle.dart`, build()).
- **Burn:** `CaptionBurner` decodes raw mp4 (byte-buffer YUV), draws map
  snapshot (`MapRenderer.draw`, dest rect square `d×d`, `d=w*120/412`,
  `MapRenderer.kt:98-110`) + karaoke, re-encodes AVC preserving each frame's
  PTS (`CaptionBurner.kt:415`), audio samples passed through with original
  PTS (`CaptionBurner.kt:521`). Burn progress per PR #292. Delivery replaces
  the gallery row (PR #290) — delivery does not alter timestamps.
- **Smoke:** `.github/workflows/emulator-smoke-test.yml` (dispatch only):
  6 s map-on take → `tools/mapburn_check.py` (hard: DONE line, duration
  delta ≤0.5 s, map-rect mean diff >5 at t=2 s — the only pixel gate),
  `gallery_single_check.py`, `burn_progress_check.py`; 40 s long leg →
  `longrec_check.py --pull`; camflow leg. Artifacts include
  `mapburn-original.mp4`, `mapburn-burned.mp4`, `longrec-take-*.mp4`,
  `logcat-full.txt`. Emulated camera pattern moves in bursts with still
  gaps ≥3 s (up to ~38 s observed) — pixel motion alone cannot hard-gate.
- **Prior fixes:** PR #235 epoch after encoder setup (first-frame freeze);
  PR #292 burn progress; PR #290 gallery single-video/truncate-first.

## Reproduction evidence (smoke run 52879972726, head 395a7e6, success)

Measured from that run's artifact with ffprobe/ffmpeg + Pillow.

| take | audio start | video end | container end | static tail |
|---|---|---|---|---|
| mapburn raw | 1.868 s | 22.797 s | 25.335 s | **2.538 s** |
| mapburn burned | 1.868 s | 22.797 s | 25.335 s | **2.538 s** |
| longrec long | 1.330 s | 62.298 s | 65.500 s | **3.202 s** |
| camflow | 0.986 s | 25.433 s | 27.098 s | **1.665 s** |

- Audio track carries an empty edit (`elst`) of exactly its start offset
  (1.868 s in raw and burned): first audio sample PTS is 0.99–1.87 s after
  the epoch in every take, while first video PTS is 0.000 s. Burn
  propagates the offset unchanged (identical packet PTS raw vs burned:
  122 frames, first 0/0.157/0.287/0.447/0.582, last 22.625).
- Frame diffs (mean abs diff / changed px): raw t0→0.5 = 0.226/0.32%,
  0.5→1 = 8.944/13.73%, 1→2 = 6.608, 2→3 = 6.917; burned near-identical
  (1.522, 8.736, 6.601, 6.903). Extracting a frame at t=23 s from the
  25.33 s container yields **no frame** — video stream already ended.
  That is the static tail, in raw and burned alike.
- Map circle (burned vs raw diff mask, top-left 600×600, t=0.5/1/2/3):
  x 42..356 (**w=315**), y 61..323 (**h=263**), aspect **1.198** — a wide
  ellipse, with the place pill burned inside the square below it.
  MAPBURN still PASSed (mean diff 25.58 > 5.0): the gate cannot see it.
- `first ENCODER frame written ptsMs=282` (long leg) — above the 0–50 ms
  target in the code comment; map snapshot in-flight 472–497 ms,
  `snapMaxMs=677`. Emulator video is ~5–6 fps (median PTS gap 0.148–0.174 s,
  max gap first 3 s 0.331 s) — emulator cadence, not the Pixel defect.

## Root causes

### 1. Start lag — verified: audio PTS offset; hypothesis: snapshot/GL load
Verified: first audio PTS lands 0.99–1.87 s after the shared epoch in
every take (`AudioEncoder.computePtsUs`, `AudioEncoder.kt:147-174`): the
`getTimestamp` anchor is trusted as-is, so AudioRecord startup latency /
anchor frame-position error becomes a permanent A/V offset (empty edit at
container start; players sync/hold against it). PR #235 fixed the video
epoch; the audio anchor was never normalized to it. Contributing,
unproven on Pixel: first encoder frame at 282 ms on emulator and 2 fps
full-boundary `toImage()` snapshots (in-flight ~0.5 s) competing at take
start. Also `encoderFrameCount` is never reset (`RenderThread.kt:71,405`),
so the first-frame proof line logs only on the first take per process —
later takes are unmeasured. `Muxer.write` silently drops pre-start
samples (`Muxer.kt:54`): if either track format is late on a real device,
early frames vanish with no log.

### 2. Static tail — verified: audio offset + short video track; code defects in drain
Verified: container duration is set by the offset audio track; video ends
1.7–3.2 s earlier, so players hold the last frame. The burn preserves
both, so the delivered video inherits it; gallery replacement (PR #290)
is not implicated. Code defects that can add tail loss on real hardware:
stop uses a fixed 150 ms flush then releases the encoder
(`RenderThread.kt:264-269`); `VideoEncoder.drain` returns on
`TRY_AGAIN_LATER` once `endOfStream` is set and never reschedules
(`VideoEncoder.kt:117-120`), so EOS output arriving later is lost;
`AudioEncoder.stop()` stops the codec without draining EOS output
(`AudioEncoder.kt:203-220`); burn `drainEncoder(endOfStream=true)` breaks
on `TRY_AGAIN_LATER` instead of waiting for the EOS flag
(`CaptionBurner.kt:256-258`), dropping frames still in the encoder
(not triggered in this artifact: burned frame count/PTS = raw).

### 3. Map ratio — verified: non-square snapshot drawn into square rect
`RepaintBoundary` wraps the whole `MapCircle` Column (circle + pill +
attribution, `main.dart:3589`), so snapshots are ~120×144+ logical px,
not square. `MapRenderer.draw` draws the full bitmap into a square
`d×d` dest rect (`MapRenderer.kt:106-110`) → vertical squash (measured
315×263, aspect 1.198) and the "preview-only" pill/attribution are burned
in, contradicting the comments in `map_circle.dart`. `_mapPixelRatio`
(`main.dart:1556`) likewise assumes a 120 px square boundary.

Design gap: no invariant or gate anywhere states "audio and video start
within X, end within Y, map measures square" — MAPBURN checks presence
(mean diff), duration delta raw-vs-burned only, never A/V alignment or
geometry. `ARCHITECTURE.md` §5 describes the shared epoch but not the
audio anchor normalization or drain-to-EOS contract.

## Fix approach (Stage 3, after design PASS)

1. **Audio anchor normalization** (`AudioEncoder.kt`): validate the
   timestamp anchor against the epoch — implied frame-0 time
   `anchorNanos - anchorFrames*1e9/sampleRate` must be within 250 ms of
   `startNanos`, else re-anchor so the first chunk's PTS is its
   frame-count position from the epoch. Log first audio PTS and anchor
   delta every take. Reset `encoderFrameCount` in `startRecording` so
   the first-video-frame proof logs every take. Log (count) samples
   dropped pre-muxer-start in `Muxer.write` instead of silent drop;
   buffer-and-flush only if the count proves non-zero on device.
2. **Drain to EOS, bounded** (`RenderThread.kt`, `VideoEncoder.kt`,
   `AudioEncoder.kt`, `CaptionBurner.kt`): stop waits for encoder EOS
   output (poll until EOS flag, 2 s bound, log on timeout) before
   `muxer.stop()`; remove the fixed 150 ms. Audio loop drains EOS output
   before codec stop. Burn `drainEncoder(true)` waits for EOS flag with
   the existing watchdog as bound. No PTS rewriting in burn (fix at
   record; burn gate proves propagation stays clean).
3. **Map geometry** (`main.dart` / `map_circle.dart`, `MapRenderer.kt`):
   boundary wraps the 120×120 circle only (pill + attribution stay
   preview-only, as documented); defense in depth: `MapRenderer` draws
   with a square source rect (top square of the bitmap) so a future
   non-square snapshot can never distort. Snapshot size logged on START.
4. **Hard smoke gates** — new `tools/video_defects_check.py` (pure-python
   mp4 box parser: `elst`/`mdhd`/`stts`/`stsz`; ffmpeg via imageio for
   frames — no new CI deps), run hard (no `|| echo`) on
   `mapburn-original.mp4`, `mapburn-burned.mp4`, `longrec-take-long.mp4`:
   - audio start offset ≤ **0.25 s** (now 0.99–1.87 → FAIL today)
   - container end − video end ≤ **0.35 s** (now 1.67–3.20 → FAIL)
   - |audio end − video end| ≤ **0.35 s**
   - first video PTS ≤ 0.10 s; ≥3 frames in first 1 s (emulator floor;
     Pixel is 30 fps); max video PTS gap in first 3 s and in last 2 s
     of video ≤ **0.50 s** (now 0.331/0.349 → PASS, guards regression)
   - frame extraction at container_end−0.5 s and −2.5 s must both yield
     frames with mean abs diff > 0.2 (motion in the last second; today
     extraction at end−2.3 s already yields nothing → FAIL). Pixel
     motion uses a 2 s window because the emulated pattern has still
     gaps ≥3 s; cadence/offset gates above are the primary hard signal
     and do not depend on scene motion.
   - map diff-mask bbox (burned vs raw, t=2 s, top-left): aspect w/h in
     **[0.95, 1.05]**, width within ±5% of `1080*120/412=315` scaled by
     frame width (now 1.198 → FAIL). Existing MAPBURN mean-diff gate
     stays.
   Gate output prints every metric; a tool/parse failure is a distinct
   CHECK BROKEN verdict, never a pass (existing smoke convention).

## Docs/diagrams to update in the fix PR
- `ARCHITECTURE.md` §5 (audio anchor normalization + start/end alignment
  invariant) and §12 (drain-to-EOS gotcha, non-square snapshot gotcha).
- This doc: status → implemented, with post-fix gate numbers.
- Smoke workflow header: new gate, thresholds, calibration run.
- `map_circle.dart` / `MapRenderer.kt` comments made true (pill
  preview-only). No PRD change (no user-visible promise changes; the
  map in video becomes the documented circle). No diagram exists for
  this pipeline in `docs/`; the ARCHITECTURE.md §2/§5 text is the record.

## Acceptance criteria
- [ ] Smoke run on fix head: `video_defects_check` PASS on raw, burned,
      long takes with metrics printed; MAPBURN/GALLERY-SINGLE/BURN
      PROGRESS/longrec gates unchanged green.
- [ ] Logcat: first audio PTS and first video PTS ≤250 ms every take.
- [ ] Map mask aspect in [0.95, 1.05] in the same run's artifact.
- [ ] Stage 4 PASS on exact head; ship as 0.5.35 per issue; Den phone
      check is Stage 6 (critical user-facing defect), issue stays open
      until then.
