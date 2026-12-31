# Video defects (issue #302): start lag, static tail, map aspect — design

**Status:** Stage 2 design PASS (verdict 8242697364, head `452f94f`),
merged to main `a5b186b`; Stage 3 implemented in PR #305, emulator
proof run 52921405994 (head `892228a`): 6 s raw+burned and long-take
video-defects gates PASS (numbers below). Stage 4 FAIL verdict
8248082641 (head `2810117`) findings addressed on the PR branch
(guarded forced submits/EOS signals, start-state reset, docs
aligned); re-proof run 52929099763 on head `ecad80a` fully green
(all jobs success): 6 s raw+burned containerEnd=25.680 s,
videoEnd=25.671 s, audioStart=0.016 s, audioEnd=25.680 s, snapshot
315x315, gate B diff 0.008 s, submitted=written, dropped/clamp=0;
long take containerEnd=videoEnd=63.529 s, audioStart=0.009 s,
audioEnd=63.519 s, gate B diff 0.010 s; gallery duration=25680.
Issue stays open for the Stage 6 phone check · **Issue:** #302 · **Base:** main `395a7e6` ·
**Skill:** eng-workflow (inheriting lead c4bcd26e claim comment
8241737299; no re-claim)

**Implementation amendments from smoke evidence (PR #305):**
(1) §A3 buffer-and-flush enabled: run 52895041502 proved
`muxerDroppedAudio=48` (video output format ~1 s after epoch on the
emulator; dropping those samples was the remaining head offset,
0.964 s) — pre-start samples are now buffered (16 MB cap) and flushed
in PTS order at muxer start. (2) Encoder backlog pacing: same run
submitted 133 video frames, wrote 124, file video end 25.50 s vs last
submitted PTS 27.13 s — the unbounded input-surface queue drops tail
frames inside the codec, so GL submits skip when submitted runs
ahead of encoder output consumption (`videoSkippedBacklog` logged;
cap tightened to 2 in amendment 4).
(3) §A4 map mask aspect is scene-dependent: white tiles on a white
test pattern gave mask 291×224 (aspect 1.299) on the correct fix, so
geometry is hard-gated on the logged snapshot being exactly square
(+ mask inside dest rect), with mask aspect advisory when snapshot
evidence exists and hard [0.95, 1.05] without it (negative control
unchanged: aspect 1.198 FAIL). (4) Cadence-bound pacing + forced
first/final frames: pacing alone starved submits into 0.53-0.75 s
PTS gaps (runs 52897801596, 52903151435) and left the last submitted
frame ~0.5 s old at stop (duration diff 0.404 s), so a submit is
forced at least every 400 ms, the current composite is submitted at
the epoch (firstSubmitPts 4-7 µs), a final frame is submitted at
stop, and backlog cap is 2 (run 52917216756: videoDrainTimeout with
cap 4). (5) Duplicate final frame +2 ms: MediaMuxer derives the
last sample duration from the previous interval, inflating video end
past audio end by 0.406 s at emulator frame rates (run 52917216756);
the duplicate caps the final interval at 2 ms. (6) Long-leg gate
selects the last AUDIO-SYNC in logcat-full.txt (`--take-index -1`):
the 6 s take's lines rotate out of the logcat buffer (run
52907801542).

**Proof numbers (run 52921405994, head `892228a`):** 6 s raw+burned
containerEnd=videoEnd=25.972 s, audioStart=0.005 s, audioEnd=25.967 s,
snapshot 315×315, desync gates A/B/D/E PASS (gate B diff 0.004 s),
submitted=written; long take containerEnd=videoEnd=64.477 s,
audioStart=0.007 s, audioEnd=64.412 s, gate B diff 0.059 s,
submitted=written. Gallery proof, MAPBURN and LONGREC PASS in the
same run; the smoke job's only failure was the camera-flow leg
cancelled (`The operation was canceled`). Negative control on run
52879972726 artifacts FAILs with the Stage A numbers (audio offset
0.986-1.868 s, container-video tail 1.665-3.202 s, map aspect
1.198, missing AUDIO-SYNC/VIDEO-START).

**Merge note (PR #305 conflict resolution vs main `faa2c0d`):** main
shipped the earlier PR #303 approach in v0.5.35+42 (merge `205a7c4b`)
and recorded it as-built in `ARCHITECTURE.md` §13; issue #302 was
closed on that ship. PR #305 implements this design instead and
supersedes the #303 mechanisms (rate-fit PTS, muxer audio bound,
stop ceiling) where they overlap; §13 remains the v0.5.35 record.
Both smoke gates run: `video_defects_check.py` (this design) and
main's `video_timing_check.py`.

Den's report on 0.5.34 (Pixel): first seconds lag/static, end of video
static, map circle ratio broken. All three reproduce in the existing
emulator smoke artifact — no new diagnostic run was needed.

Amendment map (review findings 1–6 → sections below): 1 → §A1, 2 → §A2,
3 → §A3, 4 → §A4, 5 → §A5, 6 → §A6. Map fix, drain defect list, gate
thresholds, docs plan, 0.5.35 + Stage 6 phone check are unchanged from the
reviewed head except where §A1–§A6 explicitly supersede them.

## As-built outcome in v0.5.35 (PR #303 — superseded by PR #305)

PR #305 implements the §A1–§A6 plan and supersedes this section;
it remains as the v0.5.35 record. In v0.5.35 the shipped fix was
**not** the §A1–§A6 plan. Implementation measurement
killed the plan's premise: packet inspection showed the first audio
sample *in the file* at PTS 0.7476 s under two different PTS schemes —
`Muxer` was dropping every audio sample written before `muxer.start()`
(the audio codec is ready ~0.75 s before the video track), so the loss
was in the muxer, not only in the clock. Shipped instead (ARCHITECTURE.md
§13 is the full record):

- **Audio PTS:** epoch-anchored **rate fit** in `AudioEncoder.kt`
  (frame 0 = the shared epoch; ns-per-frame fitted from first/latest
  (frames, `System.nanoTime`) read pairs). The §A1 capture-before-epoch
  + discard/trim scheme and the §A2 frame-count PTS were not built; the
  §A6 drain-to-EOS rework was not needed.
- **Stop ceiling:** `RenderThread.stopRecordingResult` passes the last
  stamped video PTS + 100 ms to `AudioEncoder.stop(ceilingUs)`.
- **Muxer bound:** `Muxer.kt` queues audio samples and flushes each
  only once the video track's last written PTS covers it (+300 ms
  slack); at stop, queued samples past the bound are dropped. Head and
  tail alignment are file-level guarantees, independent of HAL clocks.
- **Map:** as planned in Fix 3 — `MapCircle.boundaryKey` wraps the
  circle only; snapshot 315×420 → **315×315**; `[MAPBURN] STOP` logs
  `snapSize=WxH` as the durable gate evidence.
- **Gate:** shipped as `tools/video_timing_check.py` (T1 audio start
  ≤0.50 s, T2 A/V end delta ≤0.60 s, T3 overhang ≤0.60 s, T4–T6
  first-frame/early-gap/last-frame guards, M1 snapshot square within
  2%, M2 in-frame map presence), not the planned
  `video_defects_check.py`; it runs in the smoke leg after the MAPBURN /
  GALLERY-SINGLE / BURN-PROGRESS checks.

Post-fix measurements (smoke run 52900809969; baseline run 52879972726):
audio start offset +1.87 s → **−0.06 s**; A/V end delta +2.54 s →
**+0.23 s**; file overhang +2.54 s → **+0.23 s**.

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
  Snapshot tick starts only after `startRecording` returns
  (`main.dart:3500-3503`), with an immediate first snapshot.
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

**Amendment (§A1):** the reviewed head's remedy — re-anchor when the
anchor is >250 ms from the epoch — is withdrawn. It is correct only if
the anchor is erroneous; if capture genuinely started late, shifting PTS
to ~0 makes audio early by the true start delay and breaks lip-sync
while the offset gate passes by construction. §A1 replaces it with
capture started before the epoch plus a per-take runtime discriminator.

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

### A1. Audio start: capture before epoch, discriminator, desync gate (finding 1)

No blind re-anchor. Audio PTS is never shifted by an amount that is not
proven by measured capture timing on that take.

**Capture starts in `prepare()`, pre-epoch audio is discarded.**
`startRecording` order becomes: build `Muxer`; `AudioEncoder.prepare()`
(configure/start codec, build `AudioRecord`, `startRecording()`, start
the read loop in discard mode); build/start `VideoEncoder`; then take
the epoch and call `AudioEncoder.begin(epoch)`. Video-encoder setup time
is therefore HAL start latency absorbed before the epoch, not after it.
The discard-mode loop reads and counts frames, timestamps every read
return (`System.nanoTime()`), and queues nothing to the codec. It does
NOT make the AAC output format arrive before the epoch: the loop never
drains the codec in discard mode, and `Muxer.addAudioTrack` is only
called from `drain()` on `INFO_OUTPUT_FORMAT_CHANGED`
(`AudioEncoder.kt:186-192`), so no format can be received pre-epoch.
The design therefore does not rely on pre-epoch `addAudioTrack` (no
`drain()` polling is added to discard mode): the audio track is added
after the first retained chunk is queued post-epoch, the same timing
as today, and any sample dropped before muxer start is caught by the
drop-counter gate (§A1(d)/§A3), not assumed away.

**Bounded flowing-wait before the epoch.** After video setup, if no
discard read has returned yet, wait for the first discard read up to
**300 ms** (poll a volatile flag / latch await with timeout on the GL
handler; log `audioFlowingWaitMs`). Trade-off, explicit: worst case the
preview freezes ≤300 ms at the record press, before the epoch, so no
A/V offset is created; the alternative (epoch first, hope HAL is fast)
is the defect. If the wait times out, proceed anyway on the fallback
path below — never block longer, never shift PTS to hide it.

**PTS from frame count, anchor demoted to cross-check.** On the flowing
path (≥1 discard read returned before the epoch), audio PTS is pure
frame-count position relative to the epoch (§A2 trim), independent of
`getTimestamp`. The anchor is still sampled once and logged
(`anchorFramePosition`, `anchorNanos`, implied frame-0 delta vs epoch)
as a cross-check only; it never moves PTS. A large anchor delta on the
flowing path is then proven anchor error for that take (capture was
measurably flowing before the epoch), recorded in the log, and harmless.

**Fallback path (capture not flowing by epoch + 300 ms): honest measured
PTS, no shift.** First retained chunk PTS =
`max(0, firstReadReturnNanos − framesInFirstRead/sampleRate − epoch)`
in µs; later chunks are frame-count offsets from that first chunk.
This is the latest capture-start consistent with the first read return,
so audio is never made early; residual sync error is bounded by HAL
buffering delay, not by the full start latency. The take is logged
`audioLateStart=true` and the offset gate (§A4/§A5) FAILs it visibly if
the offset exceeds 0.25 s — a late HAL start surfaces as a failed gate
to fix (earlier capture start), never as silent desync.

**Discriminator evidence, logged every take** (one `AUDIO-SYNC` line at
stop carrying the final value of every field below, plus the
first-read fields at begin). Exact field definitions — name, unit, and
when captured; retained and discarded frame counters are separate and
never summed into a gate input:

- `epochNanos` (ns, `System.nanoTime()` clock): the shared A/V epoch,
  captured when taken after video setup, before `begin(epoch)`.
- `prepareStartNanos` (ns): entry to `AudioEncoder.prepare()`.
- `startRecordingReturnNanos` (ns): return of
  `AudioRecord.startRecording()` inside `prepare()`.
- `firstReadReturnNanos` (ns): return of the first discard-mode read
  that returned >0 frames; 0 if none returned before the epoch.
- `audioFlowingWaitMs` (ms, duration): time spent in the bounded
  flowing-wait above; 0 if capture was already flowing.
- `audioLateStart` (bool): true on the fallback path (capture not
  flowing by epoch + 300 ms), false on the flowing path.
- `sampleRate` (Hz): configured capture rate (48000 today).
- `readSizeBytes` (bytes): the read buffer size (`readSize`,
  `AudioEncoder.kt:39,120`); bounds HAL buffer lag (§A2).
- `discardedFramesPreEpoch` (frames): frames read and NOT retained —
  every whole chunk whose read returned at/before the epoch, plus the
  `preEpochFrames` trimmed from the straddling chunk's head (§A2).
  Incremented as each discard/trim happens. This is the only counter
  the discard window (video-encoder setup time, unbounded by design)
  can grow.
- `retainedFrames` (frames): frames retained for the take — the
  straddling chunk's post-epoch remainder plus every frame of every
  later read (including the final partial chunk), counted when read,
  before queueing. Excludes everything in `discardedFramesPreEpoch`
  by construction. A chunk later dropped by the §A2 clamp rule was
  counted here when read; that take FAILs on gate (d) regardless.
- `totalFramesRead` (frames): the existing counter
  (`AudioEncoder.kt:59,149-150`), every frame of every read, retained
  and discarded. Diagnostic only — never a gate input (see gate (b)).
  Invariant, asserted by the checker:
  `totalFramesRead == discardedFramesPreEpoch + retainedFrames`.
- `framesInFirstRetainedRead` (frames): total frames `n` in the read
  containing the first retained frame, before the §A2 head trim (the
  retained portion of that read is `n − preEpochFrames` on the flowing
  path, `n` on the fallback path).
- `firstRetainedPtsUs` (µs, media time): PTS assigned to the first
  retained frame (§A2 flowing path, §A1 fallback offset otherwise).
- `lastReadReturnNanos` (ns): return of the last read that returned
  >0 frames (including the final partial chunk), captured in the loop
  before queueing; 0 if no retained read ever returned.
- `stopCallNanos` (ns): when stop was signalled to the audio encoder.
- `anchorFramePosition` (frames), `anchorNanos` (ns),
  `anchorFrame0DeltaMs` (ms, signed): the once-sampled `getTimestamp`
  anchor and its implied frame-0 time minus the epoch; cross-check
  only, never moves PTS.
- `videoSubmitted` / `videoWritten` (frames): GL encoder blits while
  recording vs samples written to the muxer, final counts at stop
  after drain.
- `firstVideoPtsUs` / `lastVideoPtsUs` (µs, media time): first/last
  submitted video PTS.
- `muxerDroppedVideo` / `muxerDroppedAudio` (samples): muxer
  dropped-sample counters (§A3), final counts at stop.
- `clampCount` (chunks): §A2 monotonic-clamp drops, final count.

Reset `encoderFrameCount` in `startRecording` so the first-video-frame
proof logs every take (unchanged from reviewed head).

**Desync gate (smoke, logcat + mp4; offset alone is not proof).** The
checker parses `AUDIO-SYNC` for the smoke takes and hard-FAILs unless
all hold: (a) `discardedFramesPreEpoch > 0` OR
`firstReadReturn − epoch ≤ 250 ms` (capture proven flowing at/near the
epoch — a PTS shift over a genuinely late capture cannot satisfy this);
(b) retained-duration vs wall:
`|retainedFrames/sampleRate − (lastReadReturnNanos −
captureStartEstimateNanos)/1e9| ≤ 0.35 s`, where
`captureStartEstimateNanos` is `epochNanos` on the flowing path and
`epochNanos + firstRetainedPtsUs×1000` on the fallback path (catches
frame-count/PTS compression). Gate (b) uses RETAINED frames only:
`totalFramesRead` includes pre-epoch discarded frames
(`AudioEncoder.kt:59,149-150`) while the wall interval starts at the
epoch, and the discard window is video-encoder setup time —
unbounded by design and routinely >0.35 s on the emulator — so gating
on `totalFramesRead` would hard-FAIL a correct, in-sync take by
exactly the discard duration. The discard window is therefore
accounted for by exclusion from both sides of (b) (retained frames
against the post-epoch wall interval; residual difference is HAL
read lag, bounded by the `readSizeBytes×2` buffer, §A2), carries no
threshold of its own, and is reported for diagnosis as
`discardedFramesPreEpoch/sampleRate` seconds. The checker also
asserts the counter invariant
`totalFramesRead == discardedFramesPreEpoch + retainedFrames`;
a violated invariant is FAIL (inconsistent evidence).
(c) `|audioDuration − videoDuration| ≤ 0.35 s` from the mp4 (§A5
definitions; catches tail/head asymmetry); (d) clamp count = 0 and
muxer dropped counts = 0 (§A2/§A3); (e) video submitted−written ≤
max(2, 1% of submitted). Missing `AUDIO-SYNC` line = FAIL (missing
evidence), not CHECK BROKEN and not a pass. On the Pixel, Stage 6
includes the same line if logcat is captured, plus Den's controlled
clap/speech sync check (§A3); emulator proof alone does not close #302.

### A2. Pre-epoch / negative-PTS handling: trim, never compress (finding 2)

Exact policy, sample-granular (48 kHz mono PCM16, 2 bytes/frame):

- Chunks whose read returns at or before the epoch are discarded whole
  and counted in `discardedFramesPreEpoch`.
- The straddling chunk (read returns after the epoch, capture interval
  estimated as `[readReturn − n/sampleRate, readReturn]`): drop
  `preEpochFrames = clamp(round((epoch − (readReturn − n/sampleRate))
  × sampleRate), 0, n)` frames from its head (byte offset
  `preEpochFrames × 2`, always frame-aligned); queue only the remainder,
  whose first frame PTS is `(epoch − epoch) = 0` plus any whole frames
  the estimate places after the epoch — i.e. PTS is frame-count position
  of the first retained frame relative to the epoch, in `[0, chunk
  duration)`. If the remainder is 0 frames, drop the chunk and apply
  the same rule to the next. Residual error is HAL buffer lag (frames
  captured pre-epoch but read post-epoch), bounded by the AudioRecord
  buffer (`readSizeBytes × 2` bytes; §A1 logs `readSizeBytes`), and is
  inside the 0.25 s offset tolerance; it is not corrected by shifting.
- Every later chunk: `ptsUs = retainedFrameIndex × 1_000_000 /
  sampleRate`, where `retainedFrameIndex` counts retained frames from
  the epoch (fallback path: plus the §A1 first-chunk offset). EOS chunk
  PTS uses the same formula at the final retained frame count.
- No negative PTS is ever generated, on either path. The existing
  monotonic clamp `if (ptsUs <= lastPtsUs) ptsUs = lastPtsUs + 1`
  (`AudioEncoder.kt:54,170-173`) is replaced: if a computed PTS is
  ≤ `lastPtsUs` (a bug, by construction), the chunk is dropped, the
  clamp counter increments, and the smoke gate FAILs on clamp count > 0
  (§A1). Clamping with +1 µs spacing — which compresses ~250 ms of audio
  into µs increments — is explicitly forbidden; frame-duration spacing
  is also not used, because dropping + failing loudly is the honest
  signal and the construction makes it unreachable.
- AAC priming (~1024 samples ≈ 21 ms) is not trimmed; any resulting
  small `elst`/offset is inside the 0.25 s gate tolerance (§A5).

### A3. First-second motion: explicit deviation + content gate (finding 3)

**Deviation from the issue method, stated plainly:** an unconditional
pixel-motion hard gate on the first second is not adopted for the
emulator, because the emulated pattern has still gaps ≥3 s — a still
phase covering t=0–1 s FAILs a correct fix, and today's t0→0.5
near-static diff (0.226) is scene-consistent, so pixel diff cannot
distinguish defect from scene in that window. What replaces it must
still fail on today's artifact and must still prove first-second
content on a controlled scene (the Pixel, Stage 6).

**Evidence on the visual hypothesis.** In today's artifact the video
track itself moves by 0.5–1.0 s (mean diff 8.944, 13.73% changed, raw
and burned alike) while audio/container start is offset 0.99–1.87 s —
sufficient to explain a perceived few-seconds start lag (player
sync/hold against the empty edit + silent head) without any visual
freeze beyond ~0.5 s. This does not prove the Pixel symptom is fully
explained: there is no Pixel frame data, and snapshot/GL load at take
start is unmeasured on device. So the design also measures and bounds
that path instead of assuming it away:

- **Scene-independent first-second content gate (hard, logcat):** GL
  thread logs per take `VIDEO-START`: first encoder-submit PTS,
  submitted count with PTS ≤1 s, distinct back-camera
  `SurfaceTexture.timestamp` values among frames submitted with PTS
  ≤1 s, max gap between successive distinct-timestamp submits in the
  first 1 s, and muxer-written count with PTS ≤1 s. Hard FAIL unless:
  first submit PTS ≤100 ms; distinct camera timestamps in first 1 s
  ≥3 (emulator floor; Pixel 30 fps expects ~30); max distinct-frame
  submit gap in first 1 s ≤500 ms (emulator; cadence today 0.331 s max
  gap first 3 s); written-with-PTS≤1 s = submitted-with-PTS≤1 s
  exactly, counted at stop after drain (no early frames silently
  dropped pre-muxer-start; this is the same bound as §A1(d)
  dropped = 0, the stricter bound — there is no minus-1 allowance).
  Distinct camera timestamps are the point: the GL loop re-submits the
  composited frame every draw, so PTS cadence alone passes even if the
  camera image is frozen; distinct source timestamps prove new visual
  content reached the encoder in the first second.
- **Muxer drop counters:** `Muxer.write` counts dropped video/audio
  samples instead of dropping silently; counts are in
  `AUDIO-SYNC`/`VIDEO-START` and gated = 0 in smoke (§A1).
  As amended (amendment 1, run 52895041502): pre-start samples are
  buffered (16 MB cap) and flushed in PTS order at muxer start; only
  beyond-cap/after-stop samples count as dropped.
- **Combined start-lag gate fails today:** audio offset ≤0.25 s AND
  audio-track empty edit ≤0.25 s (§A5) AND the content gate above
  with evidence
  present. Today's artifact FAILs on offset (0.99–1.87 s) and has no
  `VIDEO-START`/`AUDIO-SYNC` evidence — FAIL, not pass-by-absence.
- **Snapshot/GL-load hypothesis:** the snapshot tick starting after
  Dart's `startRecording` returns does NOT prove it cannot affect the
  epoch or the first second: the plugin posts to the GL handler and
  returns immediately (`DualCamerasPlugin.kt:190-192`), the epoch is
  taken inside that handler post (`RenderThread.kt:223`), so the tick
  (`main.dart:3502-3504`, first tick `main.dart:1631`) can run during
  encoder setup and the first second, and Dart has no epoch signal to
  log against or defer from. The `VIDEO-START` distinct-frame gap
  measurement above still covers the effect. The map boundary fix
  (§Fix 3) shrinks each snapshot from the full Column to the 120×120
  circle, reducing `toImage()` cost. Log per take: first snapshot
  start/duration relative to the Dart record call (the only Dart-side
  reference available) and `snapMaxMs` (existing) alongside
  `VIDEO-START`; if the distinct-frame submit gap in the first 1 s
  exceeds 500 ms on emulator or 100 ms in a Pixel log, the follow-up
  fix is to defer the first snapshot tick to epoch+750 ms, which first
  requires plumbing a native epoch signal to Dart — recorded here as
  the pre-decided remedy, not improvised later. No deferral is shipped
  pre-emptively: it would remove the map from the burned first second,
  a user-visible regression bought with unproven benefit.
- **Stage 6 controlled-motion proof (Pixel):** Den starts a take and
  immediately moves a hand/phone in frame during the first second,
  claps once visibly+audibly near start and once near end; playback
  must show the motion inside the first second, claps aligned, no
  static tail. This is the issue's first/last-second motion acceptance
  on a scene Den controls, where it is deterministic.

### A4. End gate: scene-independent primary, defined diffs (finding 4)

The reviewed head's hard end-motion pixel-diff gate is withdrawn: with
still gaps ≥3 s, a still phase covering container_end−2.5 s…−0.5 s
FAILs a correct fix. Replacement hard gates, all scene-independent:

- container end − video end ≤ **0.35 s** and |audio end − video end| ≤
  0.35 s (§A5 definitions; today 1.67–3.20 s → FAIL).
- Frame extraction at container_end−0.5 s must yield a frame (existence,
  not diff; today extraction at end−2.3 s already yields nothing →
  FAIL), and at video_end−0.1 s must yield a frame.
- ≥2 video frames with PTS in the last 1.0 s of the video track, and
  max video PTS gap in the last 2 s of video ≤0.50 s (cadence at the
  tail; today 0.349 s → regression guard). Frames are submitted every
  GL draw regardless of scene stillness, so cadence/existence cannot
  false-FAIL on a still phase; a genuinely truncated tail fails the
  end-offset and extraction gates above.
- Pixel diff between end−2.5 s and end−0.5 s frames is printed as an
  advisory metric only (mean abs diff, threshold 0.2 noted in output),
  never a hard FAIL, for the still-gap reason above. Last-second
  motion acceptance on a controlled scene is the Stage 6 end clap
  (§A3).

**Diff/mask definitions (map gate + advisory diffs), exact:** frames
extracted at the same PTS from raw and burned; per-pixel diff =
max over R,G,B of absolute channel difference (0–255); mask pixel =
diff > **32**; region = top-left square of side `min(600, frameWidth)`
scaled by frameWidth/1080. Robust bbox: a row/column counts only if it
contains ≥5 mask pixels (rejects specks/compression noise); bbox =
extreme counting rows/columns; require mask pixel count ≥1% of region
area else CHECK BROKEN (map absent, gate cannot judge). Map aspect =
robust bbox width/height, width within ±5% of
`1080×120/412 = 315` scaled by frameWidth/1080 (today 1.198 → FAIL).
As amended (amendment 3): geometry is hard-gated on the logged
snapshot being exactly square (+ mask bbox inside dest rect); mask
aspect is advisory when snapshot-square evidence exists and hard
[0.95, 1.05] without it.
These definitions are validated by the §A5 negative control reproducing
aspect 1.198 ±0.03 on today's artifact; if they do not, the checker is
CHECK BROKEN and must be recalibrated before any PASS counts.

### A5. Checker definitions + negative control (finding 5)

`tools/video_defects_check.py` (pure-python mp4 box parser:
`elst`/`mdhd`/`stts`/`ctts`/`stsz`; ffmpeg via imageio for frames — no
new CI deps), hard (no `|| echo`) on `mapburn-original.mp4`,
`mapburn-burned.mp4`, `longrec-take-long.mp4`. Exit codes: 0 = PASS,
1 = gate FAIL, 2 = CHECK BROKEN (parse/tool failure, never a pass).
Every metric printed.

**Exact definitions.** Per track: sample composition PTS = cumulative
`stts` decoding time + `ctts` offset (v0/v1; absent `ctts` = 0), in
track timescale (`mdhd`). Track start = min composition PTS + empty-edit
duration (`elst` segment with media_time = −1, converted from movie
timescale). Track end = max over samples of (composition PTS + that
sample's `stts` duration) + empty-edit duration — i.e. **last PTS +
sample duration**, not last PTS alone (at emulator 5–6 fps the last
sample duration is ~0.17 s, half the 0.35 s threshold; the static tail
is measured to the end of the last frame's display, so duration is
included by design). Audio end likewise (AAC sample 1024/48000 ≈
21 ms). Container end = `mvhd` duration / movie timescale. Audio start
offset = audio track start − video track start. Supported `elst`
shapes: no edit list, or a single empty edit followed by media_time = 0;
any other shape (media_time > 0, multiple segments) = CHECK BROKEN,
fail closed rather than guess. Sample count from `stsz` must equal
sum of `stts` counts, else CHECK BROKEN.

**Negative control, before any fix-head PASS counts.** Implementer runs
the checker on the run 52879972726 artifacts (`gh run download
52879972726`; mapburn raw/burned, longrec long, camflow if present) and
pastes output in the fix PR. Required: exit 1 (FAIL) on each, with
audio start 1.868/1.868/1.330/0.986 s ±0.05, container end
25.335/25.335/65.500/27.098 s ±0.05, video end 22.797/22.797/62.298/
25.433 s ±0.20 (tolerance covers the Stage A measurement's unstated
end definition vs §A5's), map aspect 1.198 ±0.03 on burned. If the run
artifact has expired, fallback is a synthetic fixture generated by the
checker's self-test (minimal mp4 boxes built in code, no binary
committed) with known empty-edit/stts values asserting exact parser
output and FAIL on a 1.868 s offset case plus PASS on a zero-offset
case; the substitution and reason are recorded in the PR. A checker
that has not reproduced the negative control cannot PASS the fix head.

**Hard gates (thresholds unchanged from reviewed head):**
- audio start offset ≤ **0.25 s**; audio-track empty edit ≤0.25 s
  (now 0.99–1.87)
- container end − video end ≤ **0.35 s** (now 1.67–3.20)
- |audio end − video end| ≤ **0.35 s**
- first video PTS ≤0.10 s; ≥3 frames in first 1 s; max video PTS gap
  in first 3 s and last 2 s of video ≤ **0.50 s** (regression guards)
- §A3 first-second content gate + §A1 desync gate (logcat evidence)
- §A4 end existence/cadence gates; advisory end diff printed only
- map geometry as amended (§A4): exactly-square snapshot (width
  ±5%) + mask inside dest rect hard; mask aspect advisory with
  snapshot evidence, hard [0.95, 1.05] without it
Existing MAPBURN mean-diff gate stays.

### A6. Drain-to-EOS threading + completion contract (finding 6)

Bounded drain (2 s) is retained; the contract around it is now explicit.

**Record stop.** `stopRecordingResult(done)` on the GL handler does
only: `recording=false` (same handler queue serializes after the last
frame draw, so no frame is submitted after stop), capture
venc/encSurface/mux/aenc into locals and null the fields (existing
v0.5.2 guard), signal audio stop and video EOS (below), post teardown
to a dedicated single-thread teardown executor, return. The GL thread
never blocks on drain; preview continues. Teardown thread, in order:
(1) wait for audio-done and video-done latches against a **common 2 s
deadline** from the stop signal (parallel waits, not sequential);
(2) `mux.stopAndRelease()` — only after both latches or deadline
expiry, logging which track timed out and submitted/written counts;
(3) release encoders; post EGL encoder-surface release back to the GL
handler without waiting (EGL surface is GL-context-owned); (4) invoke
`done(path)` **exactly once, in a `finally`** (AtomicBoolean guard),
on timeout and on exception alike. `done` gates save-first
(`main.dart:1997-2046`): worst-case added save delay is the 2 s
deadline, and save can never be skipped by a drain hang. A second
`startRecording` during teardown operates on fresh fields/locals and
cannot be released by the old teardown (locals rule above).

**Audio EOS + blocked `read()`.** `requestStop()` (called from GL
handler, non-blocking): `running=false`, then `record.stop()` from the
calling thread to unblock a `rec.read()` parked in the HAL — setting
`running=false` alone does not unblock it. The audio loop, on read
return: if it returned >0 frames read before stop, queue that final
partial chunk (frame-count PTS, §A2) before EOS; if it returns ≤0 or
throws after `running=false`, go straight to EOS. Then queue EOS input,
drain output until the EOS flag (dequeue with timeout, reschedule/
continue on `TRY_AGAIN_LATER` — never return early on it), count down
audio-done in a `finally`. `read()` returning an error code while
`running` is true: log and exit loop to EOS (no busy-spin `continue`).
If audio-done misses the deadline, teardown force-releases codec +
record cross-thread (existing #139 pattern; the blocked codec call
throws in the audio loop, which is caught and exits), logs
`audioDrainTimeout`, and proceeds — `done(path)` still fires.

**Video EOS.** `signalEndOfStream()` sets `endOfStream`, signals codec
EOS, schedules drain. Drain loop: on `TRY_AGAIN_LATER` with EOS set,
reschedule after 4 ms and continue until the EOS output flag (today it
returns and never reschedules, `VideoEncoder.kt:117-120` — that is the
defect); count down video-done in a `finally` when the loop exits (EOS
flag, exception, or force-release). `release()` quits the drain thread
before codec stop on the normal path; on deadline expiry teardown
force-releases the codec cross-thread to unblock a wedged dequeue,
the drain loop catches and exits, and teardown proceeds.

**Ordering invariant:** audio-EOS and video-EOS are signalled
concurrently; muxer stop happens only after both drain latches or the
common deadline; encoder release after muxer stop (force-release on
timeout excepted, logged); `done(path)` last, always. Muxer writes
remain serialized under the existing `Muxer` lock; samples arriving
after muxer stop are counted as dropped (§A3), never written.

**Burn drain.** `CaptionBurner.drainEncoder(endOfStream=true)` loops
dequeue (existing 10 ms timeout) until the EOS output flag; on
`TRY_AGAIN_LATER` it must **not** call `markProgress()` — progress is
encoder output received only (existing `outIndex >= 0` branch). Each
`TRY_AGAIN_LATER` iteration checks the watchdog `stalled` flag and
elapsed since last encoder output; **5 s without encoder output during
EOS drain throws** a legible `IllegalStateException` (well under the
30 s watchdog, which remains the backstop for a dequeue wedged inside
the HAL). Throwing — not looping, not marking progress — is what lets
the burn caller's `finally` release its job lock and fall back to the
already-saved raw video (save-first); a `TRY_AGAIN_LATER` progress mark
would keep resetting the 30 s watchdog and hang the burn/job lock
indefinitely. Same rule for any decoder-side EOS wait added in the fix:
no progress mark without a real buffer.

### Fix 3. Map geometry (unchanged from reviewed head)
Boundary wraps the 120×120 circle only (pill + attribution stay
preview-only, as documented; boundary key plumbed into `MapCircle` so
preview layout is unchanged); defense in depth: `MapRenderer` draws
with a square source rect (top square of the bitmap) so a future
non-square snapshot can never distort. Snapshot size logged on START.

## Docs/diagrams to update in the fix PR
- `ARCHITECTURE.md` §5 (capture-before-epoch + discard/trim, frame-count
  audio PTS with anchor as cross-check, start/end alignment invariant,
  first-second content gate) and §12 (drain-to-EOS threading/completion
  contract incl. blocked-read and burn-watchdog rules, non-square
  snapshot gotcha, monotonic-clamp compression gotcha).
- This doc: status → implemented, with post-fix gate numbers and the
  negative-control output.
- Smoke workflow header: new gate, thresholds, calibration run.
- `map_circle.dart` / `MapRenderer.kt` comments made true (pill
  preview-only). No PRD change (no user-visible promise changes; the
  map in video becomes the documented circle). No diagram exists for
  this pipeline in `docs/`; the ARCHITECTURE.md §2/§5 text is the record.

## Acceptance criteria
- [x] Negative control (§A5): checker reproduces run 52879972726 numbers
      within tolerance and FAILs there (output in fix PR), before the
      fix-head PASS is counted. (Proof numbers above.)
- [x] Smoke run on fix head: `video_defects_check` PASS on raw, burned,
      long takes with metrics printed, incl. §A1 desync gate and §A3
      first-second content gate from logcat; MAPBURN/GALLERY-SINGLE/BURN
      PROGRESS/longrec gates unchanged green. (Run 52921405994, head
      `892228a`; Stage 4 fix head `ecad80a` re-proof run 52929099763
      fully green, numbers in Status above.)
- [x] Logcat: `AUDIO-SYNC` + `VIDEO-START` every take; first audio PTS
      and first video PTS ≤250 ms; clamp count 0; muxer dropped 0.
      (Run 52921405994: audioStart 0.005/0.007 s, submitted=written,
      dropped/clamp=0.)
- [x] Map geometry as amended (amendment 3) in the same run's artifact:
      snapshot exactly square (315×315, width ±5% gated) + mask inside
      dest rect hard-gated; mask aspect advisory with snapshot
      evidence, hard [0.95, 1.05] without it.
- [ ] Stage 4 PASS on exact head; ship as 0.5.35 per issue; Den phone
      check is Stage 6 (critical user-facing defect) incl. §A3
      controlled first-second motion + start/end clap sync; issue stays
      open until then.
