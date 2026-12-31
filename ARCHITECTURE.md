# dual_cameras — Engine Architecture & Performance

**Status:** design locked, pre-build · **Date:** 2026-06-28
**Companion to:** [`MASTER_PLAN.md`](MASTER_PLAN.md) (what to build / phasing) and [`SCOPE.md`](SCOPE.md) (product). This doc is the **deep engine design** — the real-time pipeline, the performance discipline, and the threading/sync model that make it lag-free. It is the binding reference when the high-level plan and the hot path disagree: **the hot path wins.**

> **Design decision (locked):** a **unified manual GPU compositor** — GLES on Android, Metal on iOS — is the single rendering core for **preview, video, and photo** on both platforms. We do **not** use CameraX `CompositionSettings` to composite or mux. We own the compositor, the encoder (`MediaCodec` / `AVAssetWriter`), the muxer (`MediaMuxer` / built-in), and audio/video sync. Chosen deliberately for **performance + quality + one mental model over a smaller codebase** (Roman's explicit call). The two platforms become mirror images of each other: capture → external texture → one GPU composite → fan out.

---

## 1. The invariant (the whole architecture in five lines)

```
  cam A (back)  ─┐   external      ┌──────────────► ENCODER  (MediaCodec surface-in / AVAssetWriter adaptor)
                 ├─ texture ─► ONE GPU COMPOSITE ──┼──────────────► PREVIEW  (SurfaceProducer / FlutterTexture)
  cam B (front) ─┘   (zero-copy)   (FBO / IOSurface)└──(on shutter)► PHOTO   (hi-res re-render of same shaders)
            mic ─► audio encode ──────────────────────────────────► muxed with video on ONE monotonic clock
```

**Composite exactly once per frame; never touch the CPU with pixels after capture; never block the capture thread.** Everything below is the disciplined execution of those three sentences.

---

## 2. Per-platform data flow

### Android (GLES + MediaCodec + MediaMuxer)
```
back  cam ─ SurfaceTexture A (GL_TEXTURE_EXTERNAL_OES) ─┐
front cam ─ SurfaceTexture B (GL_TEXTURE_EXTERNAL_OES) ─┤   [ GL THREAD · 1 shared EGLContext ]
                                                        ├─► updateTexImage×2, getTransformMatrix×2 (re-query!)
                                                        └─► composite → offscreen FBO (one scene render)
                                                                 │
   eglMakeCurrent(encoderWinSurface) → draw FBO quad → eglPresentationTimeANDROID(ns) → swapBuffers ─► MediaCodec(H.264) ─┐
   eglMakeCurrent(flutterWinSurface) → draw FBO quad → swapBuffers ─► preview                                            │
                                                                                                                         ├─► MediaMuxer(mp4)
   mic ─► AudioRecord ─► AAC MediaCodec ─────── PTS = frame-count from epoch (capture starts pre-epoch, discard mode) ─┘
```
Cameras are **texture sources only** (CameraX concurrent `Preview`×2 into *our* `SurfaceTexture`s, or Camera2 for control). We ignore `CompositionSettings` entirely.

### iOS (Metal + AVAssetWriter)
```
back  cam ─ AVCaptureVideoDataOutput ─┐
front cam ─ AVCaptureVideoDataOutput ─┤  latch front, drive on back frame (PTS source)
                                      ├─► Metal pass: CVMetalTextureCache (R8 luma + RG8 chroma, zero-copy)
                                      └─► composite → IOSurface-backed BGRA CVPixelBuffer (from adaptor.pixelBufferPool)
                                               │
                                               ├─► AVAssetWriterInputPixelBufferAdaptor.append(_, withPTS: backPTS)
                                               └─► FlutterTexture.copyPixelBuffer (same IOSurface)
   mic ─► AVCaptureAudioDataOutput ─── pass-through, capture-clock PTS ─► AVAssetWriter audio input (A/V synced for free)
```
`AVCaptureMultiCamSession` with manual connection wiring (`addInputWithNoConnections` + explicit `AVCaptureConnection`).

---

## 3. Performance principles (the discipline)

Each is a hard rule. Violating one is how you get jank. (iOS / Android mechanism in parentheses.)

1. **The frame never touches the CPU after capture.** No `glReadPixels`/`memcpy`/CPU-map of composited pixels on the hot path — readback forces a pipeline stall (~3 frames + DMA). *(iOS: `CVMetalTextureCache` in, IOSurface `CVPixelBufferPool` out, `appendPixelBuffer`. Android: external-OES in, `MediaCodec.createInputSurface()` EGLSurface out.)*
2. **Composite once, present to many.** One render → blit to encoder **and** preview (**and** photo on shutter). Re-rendering preview doubles bandwidth and lets recorded/previewed pixels drift. *(iOS: one IOSurface served to writer + `copyPixelBuffer`. Android: one FBO, `eglMakeCurrent` per consumer surface — Grafika `RecordFBOActivity`.)*
3. **Sample native YUV in-shader; never force BGRA out of the camera.** NV12 4:2:0 is **12 bpp** vs BGRA **32 bpp** → forcing BGRA capture is **2.67× the memory bandwidth** *plus* an extra ISP conversion pass. Bandwidth is the thermal budget (~120 mW per GB/s on Mali; memory traffic is the #1 GPU power cost). *(iOS: capture `420YpCbCr8BiPlanarVideoRange`, bind plane0=R8/plane1=RG8, matrix in fragment shader. Android: `samplerExternalOES` does YUV→RGB in the driver sampler.)*
4. **Color range + matrix must match the source.** BT.709 + limited range (16–235) is the HD/720p default; decoding limited as full washes out, full as limited crushes. Tag the output file. *(iOS: pick shader coefficients per Video/FullRange. Android: set `KEY_COLOR_RANGE`/`KEY_COLOR_STANDARD`/`KEY_COLOR_TRANSFER` on the encoder format.)*
5. **Zero allocation on the hot path.** No `new`/object creation inside capture or render callbacks — GC pauses (Android) and ARC churn (iOS) = dropped frames. Pre-allocate matrices, `BufferInfo`, PCM buffers, pools at init. *(iOS: reuse `MTLTexture`/`MTLBuffer`, `CVPixelBufferPool`. Android: `BufferQueue` recycles; pre-create FBOs/programs/Surface.)*
6. **Buffer pool depth 2–4.** Double-buffer for latency, triple to absorb camera/display jitter; deeper only adds latency. *(iOS: `CAMetalLayer.maximumDrawableCount` 2–3 + in-flight semaphore. Android: triple-buffered FBO rotation.)*
7. **Capture never stalls — drop at the encoder boundary only.** Capture/preview free-run; if the writer isn't ready, drop the frame (the mp4 just gets slightly lower effective fps — **PTS still comes from the real capture timestamp, so no desync**). *(iOS: gate on `isReadyForMoreMediaData`, `alwaysDiscardsLateVideoFrames=true`. Android: async `MediaCodec`, skip when saturated.)*
8. **Never block the GPU per frame.** Async submit + completion handlers; no synchronous GPU wait. *(iOS: `addCompletedHandler`, **never `waitUntilCompleted`**; acquire `nextDrawable()` late. Android: single GL thread, **never `glFinish`**.)*
9. **Pre-compile and cache all pipeline state at init.** First-use shader/PSO compilation is a cold-start hitch. *(iOS: build `MTLRenderPipelineState` once + ship a `MTLBinaryArchive`. Android: compile GLES programs + create `EGLContext` once.)*
10. **One GL/Metal owner thread.** GL/EGL state is thread-local; Metal hot path stays off main. Camera `onFrameAvailable`/delegate callbacks do **zero** GPU work — they only signal the render thread. *(Android: dedicated `HandlerThread` owns the sole `EGLContext`; `onFrameAvailable` posts a message. iOS: dedicated serial capture + render queues.)*

---

## 4. Threading & frame-pacing model

**Three independent clocks that never cross-block: capture rate · display vsync · encoder drain.**

### Android thread topology
| Thread | Owns | Hot-path work | Hand-off |
|---|---|---|---|
| Camera/binder (HAL) | `onFrameAvailable` | **none** (no GL) | atomically signal GL `Handler` (coalesce to latest) |
| **GL render** (1, `HandlerThread`) | sole `EGLContext`, both `SurfaceTexture`s, FBO, encoder+Flutter `WindowSurface`s | `updateTexImage`×2, `getTransformMatrix`×2, composite→FBO, blit + `eglPresentationTimeANDROID` + `swapBuffers` ×2 | drives encoder via swap |
| Video drain | video `MediaCodec` async cb | `onOutputBufferAvailable` → muxer | lock → muxer |
| Audio capture+encode | `AudioRecord` + AAC codec | read PCM, stamp PTS, queue, drain | lock → muxer |
| Muxer (shared) | `MediaMuxer` | `addTrack`/`writeSampleData` | **single mutex** (MediaMuxer is not thread-safe) |

The **back camera's `onFrameAvailable` is the record clock.** Front is latched latest-available so a rate mismatch never stalls. Preview is decoupled — a busy encoder never freezes the viewfinder.

### iOS queue topology
- **Session/control queue** (serial, off-main): `startRunning()` blocks; batch all setup in one `beginConfiguration`/`commitConfiguration`.
- **Capture queue** (serial, `setSampleBufferDelegate(_:queue:)`): must finish within one frame interval; **never retain sample buffers** (AVF stops delivering). Watch `didDrop` + `DroppedFrameReason` for back-pressure telemetry.
- **Composite/encode:** Metal pass → `AVAssetWriter` gated by `isReadyForMoreMediaData`.
- **Preview:** clocked by `CADisplayLink`, reads the latest completed frame independent of capture rate.

---

## 5. A/V sync — one monotonic timebase (the part that desyncs if wrong)

### Android (we mux ourselves → this is the whole game)
**Alignment invariant (issue #302): audio and video start within 0.25 s and end within 0.35 s in the output file** — hard-gated in emulator smoke by `tools/video_defects_check.py` on raw/burned/long takes, calibrated by negative control on the pre-fix artifact (audio start offset 0.99–1.87 s, static tail 1.7–3.2 s). Design: `docs/video-defects-302-design.md`.
- **Capture before epoch:** `AudioEncoder.prepare()` starts `AudioRecord` capture in discard mode (reads counted, nothing queued) BEFORE video-encoder setup, so HAL start latency is absorbed pre-epoch. After video setup, a bounded flowing-wait (≤300 ms, GL handler, pre-epoch) waits for the first discard read; on timeout the take proceeds on honest measured PTS (`audioLateStart=true`), never shifted early to hide a late HAL.
- **Epoch:** one shared `startNanos` (`System.nanoTime()`, CLOCK_MONOTONIC) taken after setup + flowing-wait. **Video PTS** = `System.nanoTime() − startNanos` stamped via `eglPresentationTimeANDROID` before `swapBuffers()` (the camera `SurfaceTexture` clock is a different base on some devices). **Units: ns for EGL, µs for MediaCodec/Muxer.**
- **Audio PTS is frame-count, not anchor:** the chunk straddling the epoch is head-trimmed by exact pre-epoch frame count; every later chunk is `retainedFrameIndex · 1e6 / sampleRate` µs. `AudioRecord.getTimestamp(TIMEBASE_MONOTONIC)` is sampled once as a logged cross-check (`anchorFrame0DeltaMs` in `AUDIO-SYNC`) and never moves PTS — trusting it as-is was the #302 defect (anchor error became a permanent offset + empty `elst` edit). No negative PTS; a non-increasing computed PTS drops the chunk and increments `clampCount` (never `lastPts+1` clamp-compression).
- **Evidence per take:** `AUDIO-SYNC` (epoch/prepare/first-read times, discarded vs retained frames with `total == discarded + retained`, first/last PTS, anchor, muxer drop counters, clamp count) and `VIDEO-START` (first submit PTS, submitted/written in first 1 s, distinct back-camera `SurfaceTexture.timestamp` count + max distinct-frame gap in first 1 s) logged at stop after drain. Missing lines fail the smoke gate — absence is not a pass. Muxer pre-start samples are buffered (16 MB cap) and flushed in PTS order at muxer start — enabled after smoke run 52895041502 proved 48 audio samples dropped pre-start (video format ~1 s late on emulator) was the head offset; drops beyond cap/after stop are counted (`muxerDroppedVideo/Audio`), gated 0. GL encoder submits are backlog-paced (skip submit when submitted runs >2 ahead of encoder output consumption — `MAX_ENCODER_BACKLOG = 2` — unless 400 ms passed since the last submit, counted `videoSkippedBacklog`; first frame at the epoch and final + duplicate-final frames at stop are forced, each guarded so a submit throw never skips teardown or the exactly-once `done(path)`): an unbounded input-surface queue drops tail frames inside the codec (same run: submitted 133, written 124, file video end 1.6 s before last submitted PTS).
- **Map snapshots are square:** the `RepaintBoundary` wraps only the 120×120 map circle (place pill + OSM attribution are preview-only, outside the boundary); `MapRenderer` additionally draws with a square source rect so a non-square snapshot can never distort. Snapshot size is logged per take (`SNAPSHOT SIZE`, gated exactly square); the burned-frame diff-mask aspect is advisory when snapshot-square evidence exists (white tiles on a white test pattern shrink the mask to the colored-features band — aspect 1.299 on a correct fix, run 52895041502) and hard [0.95, 1.05] without it.

> **Amendment (v0.5.35, issue #302):** the audio-PTS bullet above — extrapolate from the `AudioRecord.getTimestamp` anchor — is **not what ships**. On the emulator smoke rig that anchor's `nanoTime` proved to be the HAL's own clock domain, not `System.nanoTime()`'s, and the HAL sample clock ran ~3.7% off the wall clock; every anchor-based scheme shipped a shifted or stretched audio track. Shipped audio PTS is an **epoch-anchored rate fit**, and the muxer bounds audio to the written video track. The §2 diagram's audio PTS label is superseded the same way. See **§13**. The video-PTS and monotonic-clamp bullets above stand. (PR #305 supersedes the rate-fit/muxer-bound mechanisms — see the §13 note.)

### iOS (AVAssetWriter shares the capture clock → mostly free)
- **Video PTS** = the **primary (back)** sample buffer's `CMSampleBufferGetPresentationTimeStamp` for the composited frame. Don't synthesize off a wall clock.
- **Audio:** pass `AVCaptureAudioDataOutput` buffers straight through; same session clock ⇒ A/V stay synced. Don't re-stamp.

---

## 6. Encoder tuning (thermal + latency)

**Default H.264 (AVC), not HEVC.** Lower per-frame encode complexity → lower media-engine duty cycle → cooler → more recording minutes before throttle, plus universal hardware encode. Two concurrent encoders share one media engine, so cheap-per-frame matters more than file size. HEVC is opt-in only when storage outweighs heat *and* a hardware HEVC encoder is confirmed. Always select a **hardware** encoder (Android: `MediaCodecInfo.isHardwareAccelerated()` + `getSupportedPerformancePoints()` covering `HD_30` for **two** sessions).

| Goal | iOS (VideoToolbox / AVAssetWriter) | Android (`MediaFormat`) |
|---|---|---|
| Realtime priority | `RealTime=true`; `EnableLowLatencyRateControl=true` | `KEY_PRIORITY=0`; `KEY_OPERATING_RATE≥fps` |
| No B-frames (latency) | `AllowFrameReordering=false` | `KEY_MAX_B_FRAMES=0` |
| Even thermal load | CBR (`ConstantBitRate`, iOS16+) | `KEY_BITRATE_MODE=CBR` |
| Keyframe interval | `MaxKeyFrameInterval≈1–2s` | `KEY_I_FRAME_INTERVAL≈1–2` |
| Bitrate @720p30 | ≈4 Mbps H.264 | `KEY_BIT_RATE≈4_000_000` |
| FPS hint | `AVVideoExpectedSourceFrameRateKey=30` | `KEY_FRAME_RATE=30` |
| Min latency | `PrioritizeEncodingSpeedOverQuality` | `KEY_LATENCY=1` |

*Why cooler buys minutes:* keyframes ≫ inter-frames (short GOP inflates bitrate/heat); B-frames add a reorder buffer (~100 ms latency) + compute; VBR spikes thermally — CBR gives the even, predictable load you want when two encoders share the engine.

---

## 7. The compositor pass (shared shaders, both platforms)

Single scene render: **back full-frame quad**, then **front PiP inset quad**. The PiP quad applies, in order: the camera OES/sensor transform, then the layout transform (offset/scale/corner/margin from the resolver), then **horizontal mirror** for the front lens, with **rounded corners via a signed-distance-field in the fragment shader** (`smoothstep` the alpha against a rounded-rect SDF — one pass, no stencil, no extra geometry). `swapPrimary()` just swaps which feed is the full-frame quad vs the inset.

**One layout resolver, computed in Dart**, emits normalized rects/flags passed to both natives so preview, recording, and the still are bit-identical and the two platforms can't drift. The natives are dumb renderers of that resolver output.

---

## 8. Photo path (same compositor, higher-res target)

Reuse the exact composite shaders into a **separate, larger FBO/texture** rendered on demand off the recording cadence — decouples photo resolution from the 720p video path. Then encode the still.
- **Android:** recommended = dedicated hi-res FBO render → read back (or PBO/`ImageReader`-backed async readback to avoid the `glReadPixels` stall). Avoid plain live-FBO `glReadPixels` except for a quick thumbnail (synchronous stall, drops video frames, 720p-capped).
- **iOS:** default = grab the latest composited buffer → HEIC/JPEG (zero extra hardware cost, WYSIWYG). Full-res individual stills (dual `AVCapturePhotoOutput`) only if the product needs them — raises `hardwareCost`, may force lower video res.

Front feed is mirrored in the shader, so the still matches preview automatically.

---

## 9. Cold-start (time-to-first-frame)

**iOS:** session setup + `startRunning()` on a serial off-main queue; one `begin/commitConfiguration`; build `MTLRenderPipelineState` once + harvest a `MTLBinaryArchive`; pre-create `CVMetalTextureCache` + pool; gate on `isMultiCamSupported`/`supportedMultiCamDeviceSets` first.
**Android:** `CameraXConfig.setAvailableCamerasLimiter(...)` (camera-open is hundreds-of-ms blocking IPC — the long pole; start early); create `EGLContext` + compile programs once; pre-create encoder + input Surface; pre-allocate FBOs/pool; keep the render thread spun up.

---

## 10. Measurement harness (how we *prove* lag-free)

Build a **debug HUD** in the example app fed from native: live **FPS**, **composite GPU ms** (target line 16 ms), **dropped-frame counter**, **encoder-not-ready count**, **thermal state**, and on iOS **hardwareCost / systemPressureCost** bars. This is the single most useful "are we lag-free" instrument.

| Metric | iOS | Android |
|---|---|---|
| GPU frame time | `MTLCommandBuffer.gpuEndTime − gpuStartTime` | AGI / Perfetto GPU counters |
| FPS / interval | `CADisplayLink` | `Choreographer.doFrame(frameTimeNanos)` |
| Dropped / jank | `didDrop` + `DroppedFrameReason` | `JankStats.isJank`/`frameOverrunNanos`; `dumpsys gfxinfo` |
| Encoder saturation | `isReadyForMoreMediaData` false-rate | persistent `INFO_TRY_AGAIN_LATER` |
| Thermal | `ProcessInfo.thermalState` + notification | `getThermalHeadroom()` (0.0–1.0+, **dimensionless not ms**, poll ≤1 Hz) + `addThermalStatusListener` |
| Dual-cam sustainability | `hardwareCost` & `systemPressureCost` (**>1.0 = unsustainable**) | `getSupportedPerformancePoints()` for 2 sessions |

**Targets defining "lag-free" at 720p30:** per-frame budget **33.3 ms**; **composite GPU < 16 ms** (one 60 Hz vsync); **zero** dropped/jank frames; encoder drains every frame; iOS `hardwareCost ≤ 1.0` **and** `systemPressureCost ≤ 1.0`; thermal ≤ `.fair` (iOS) / headroom < ~0.9 (Android) for sustained record — degrade res/fps proactively beyond that. Red line: any frame > **700 ms** = "app frozen."

---

## 11. How this maps to the codebase

Native side of each impl package, organized so the compositor is platform-mirrored and everything else is thin:

```
android/.../  CameraSource (CameraX/Camera2 → 2× SurfaceTexture)
              GlThread (sole EGLContext) · Compositor (FBO + SDF shaders) · LayoutResolver(in)
              VideoEncoder (MediaCodec surface-in) · AudioEncoder (AudioRecord+AAC) · Muxer (MediaMuxer, locked)
              PhotoCapturer (hi-res FBO) · FlutterSurfaceSink (SurfaceProducer) · CapabilityProbe · ThermalGovernor
ios/Classes/  CameraSource (AVCaptureMultiCamSession, manual connections)
              MetalCompositor (CVMetalTextureCache + pool + SDF shaders) · LayoutResolver(in)
              MovieWriter (AVAssetWriter + adaptor + audio) · PhotoCapturer
              FlutterTextureSink (copyPixelBuffer) · CapabilityProbe · ThermalGovernor
```
- **`LayoutResolver`** lives in Dart (shared); natives consume normalized rects/flags.
- **`ThermalGovernor`** is the proactive degrade controller (fps → res → shader cost), per §10 gates.
- Pigeon (`@HostApi` commands + `@EventChannelApi` for `onThermal`/`onCapabilityChanged`/`onError`) is the only cross-boundary surface; `initialize()` returns the texture id.

---

## 12. Gotchas (the ones that will actually bite)

1. **One `EGLContext`, one GL thread.** All `updateTexImage`/`getTransformMatrix`/draws there; camera callbacks do zero GL.
2. **Re-query the OES transform matrix every `updateTexImage()`** — it changes per frame; caching it tears/letterboxes.
3. **ns vs µs** — `eglPresentationTimeANDROID` is ns, `MediaCodec`/`MediaMuxer` PTS is µs. One slip = wrong duration / no audio.
4. **One monotonic timebase** for video + audio (one `startNanos` epoch; video PTS from `System.nanoTime() − startNanos`, audio PTS frame-count from the epoch — §5). Never `System.currentTimeMillis`, never trust the `getTimestamp` anchor to move audio PTS.
5. **Surface-input encoder has no `onInputBufferAvailable`** — feed via GL `swapBuffers`, end via `signalEndOfInputStream()`.
6. **MediaMuxer:** `addTrack` only on `INFO_OUTPUT_FORMAT_CHANGED`; `start()` only after both tracks; serialize all calls under one lock; `stop()` only after both EOS; skip `BUFFER_FLAG_CODEC_CONFIG` buffers. Else corrupt mp4. Pre-start samples are buffered (16 MB cap) and flushed in PTS order at muxer start; only beyond-cap/after-stop samples are counted as dropped (`muxerDroppedVideo/Audio`, gated 0), never silently discarded (issue #302 §A3 as amended).
7. **iOS: fix mirroring in the shader, not the preview connection** (preview-only fixes are the classic "right in preview, wrong in file").
8. **iOS: never retain capture sample buffers** and **never `waitUntilCompleted`** on the hot path.
9. **iOS Flutter texture wants BGRA/IOSurface** — composite YUV→ one BGRA IOSurface that serves both writer and `copyPixelBuffer`. Non-BGRA is misread.
10. **Flutter Android: `createSurfaceProducer()`**, call `getSurface()` fresh each draw (never cache), stop on `onSurfaceDestroyed` (backgrounding destroys it).
11. **Concurrency is hardware-gated** (~23% Android, 720p cap; iOS A12+) — probe first, degrade gracefully, handle `ERROR_MAX_CAMERAS_IN_USE` / `isMultiCamSupported==false`.
12. **Drain to EOS, never fixed-delay teardown (issue #302 §A6).** Record stop: GL handler only flips `recording=false`, captures encoders/muxer into locals, signals audio stop (`record.stop()` unblocks a parked `read()`; a flag alone does not) + video EOS concurrently, and posts teardown to a dedicated executor — the GL thread never blocks on drain. Teardown waits both drain latches against a common 2 s deadline, then `mux.stopAndRelease()`, then releases encoders (force-release cross-thread on timeout unblocks a wedged dequeue), posts the EGL encoder-surface release back to the GL handler, and invokes `done(path)` exactly once in a `finally` (it gates save-first; a drain hang must never skip the save). Drain loops reschedule/continue on `TRY_AGAIN_LATER` until the EOS output flag — returning on it loses tail frames. Burn drain (`CaptionBurner.drainEncoder(true)`): same loop, but `TRY_AGAIN_LATER` must NOT mark watchdog progress (progress = encoder output only, else the 30 s watchdog resets forever and the burn/job lock hangs); 5 s without encoder output during EOS drain throws so the caller falls back to the saved raw video.
13. **Non-square snapshot into a square rect distorts (issue #302).** A `RepaintBoundary` around a Column (circle + pill + attribution) snapshots ~120×160; drawing that into the square map dest rect squashed the disc to a 315×263 ellipse and burned the preview-only pill in. Boundary wraps the circle only; renderer uses a square source rect as defense.
14. **Monotonic-clamp compression (issue #302).** `if (pts <= lastPts) pts = lastPts + 1` compresses real audio into microsecond spacing and hides the bug that produced non-increasing PTS. Drop the chunk, count it, fail the gate instead.

---

## Sources
Consolidated in the four research briefs that produced this doc; the load-bearing primary sources:
**Android pipeline:** [AOSP SurfaceTexture](https://source.android.com/docs/core/graphics/arch-st) · [AOSP concurrent streaming](https://source.android.com/docs/core/camera/concurrent-streaming) · [MediaCodec](https://developer.android.com/reference/android/media/MediaCodec) · [Grafika](https://github.com/google/grafika) · [bigflake MediaCodec](https://bigflake.com/mediacodec/) · [AudioTimestamp](https://developer.android.com/reference/android/media/AudioTimestamp) · [Thermal API](https://developer.android.com/games/optimize/adpf/thermal) · [SurfaceProducer](https://docs.flutter.dev/release/breaking-changes/android-surface-plugins)
**iOS pipeline:** [AVMultiCamPiP](https://developer.apple.com/documentation/avfoundation/capture_setup/avmulticampip_capturing_from_multiple_cameras) · [WWDC19 s249 (cost model)](https://asciiwwdc.com/2019/sessions/249) · [CVMetalTextureCache](https://developer.apple.com/documentation/corevideo) · [TN2445 frame drops](https://developer.apple.com/library/archive/technotes/tn2445/_index.html) · [low-latency rate control (WWDC21)](https://developer.apple.com/videos/play/wwdc2021/10158/) · [FlutterTexture BGRA (#147242)](https://github.com/flutter/flutter/issues/147242)
**Bandwidth/color:** [Mali tile-based rendering / 120 mW per GB·s](https://developer.arm.com/community/arm-community-blogs/b/mobile-graphics-and-gaming-blog/posts/the-mali-gpu-an-abstract-machine-part-2---tile-based-rendering) · [8-bit YUV (NV12 12bpp, BT.601/709)](https://learn.microsoft.com/en-us/windows/win32/medfound/recommended-8-bit-yuv-formats-for-video-rendering) · [Android render perf / 16ms budget](https://developer.android.com/topic/performance/vitals/render)

---

## 13. As-built amendments — A/V timing, the muxer bound, map snapshot geometry (issue #302, shipped in v0.5.35)

§5 and §12 record the design as locked pre-build. This section records where the shipped code deliberately departs from it, and the invariants that now bind. **Where §13 and the earlier sections disagree, §13 is what the code does.** All mechanisms below are as read from the code on `main` at the v0.5.35 tag (`c3db9aa`): `pipeline/AudioEncoder.kt`, `pipeline/Muxer.kt`, `pipeline/RenderThread.kt`, `app/storycam/MapRenderer.kt`, `example/lib/main.dart`, `example/lib/ui/map_circle.dart`, `tools/video_timing_check.py`.

> **Superseded in part by PR #305 (issue #302 design implementation):**
> §13.2–§13.4 describe v0.5.35 as shipped. PR #305 replaces the
> rate-fit PTS, muxer audio bound, and stop ceiling with capture-
> before-epoch audio, frame-count PTS with head-trim, buffer-and-
> flush pre-start samples, and drain-to-EOS — see
> `docs/video-defects-302-design.md`. Invariant 4 (circle-only
> snapshot boundary) stands; both smoke gates
> (`video_defects_check.py`, `video_timing_check.py`) run.

### 13.1 Invariants (binding)

1. **One shared A/V epoch, taken after encoder setup; frame 0 equals it by construction.** `RenderThread` takes `startNanos` after both encoders are set up, immediately before `recording = true`; `AudioEncoder.begin(epoch)` starts capture at that moment, so the first audio chunk's PTS is ~0 exactly like the first video frame's. (Stands from §5 / PR #235 — the first-frame freeze rule.)
2. **Audio PTS comes from an epoch-anchored rate fit — never from `AudioRecord.getTimestamp`.** The HAL timestamp domain and the HAL sample clock are both untrusted (§13.2).
3. **Audio is never written to the muxer ahead of the video track's written PTS** (beyond the §13.3 slack), and samples written before `muxer.start()` are queued, not dropped. The file's timeline is defined by the video track.
4. **The map snapshot boundary wraps the circle only — never the `MapCircle` column.** The place pill and the OSM attribution are preview-only and must never enter a snapshot (§13.5).

### 13.2 Audio PTS — epoch-anchored rate fit (`AudioEncoder.kt`)

Three timestamp schemes were tried and killed by measurement on the smoke rig (baseline run 52879972726):

| Scheme | Result |
|---|---|
| Anchor latched lazily at the first `computePtsUs`, after the first `read()` returned (pre-#302) | Whole track shifted by the first-read delay: audio start **+1.87 s**, end **+2.54 s** vs video |
| Anchor latched in `begin()` | Head improved to +0.45 s, but the HAL sample clock runs ~3.7% fast vs the wall clock (24.43 s of samples inside a 23.56 s take), so frame counting still stretched the track +1.32 s past the video (run 52886629082) |
| Re-anchoring per chunk through `getTimestamp`'s (framePosition, nanoTime) | +0.82 s / +1.92 s (run 52892536950) — that `nanoTime` is the HAL's own clock domain on the emulator, not `System.nanoTime()`'s |

What ships: every `read()` return pairs the cumulative frame counter with `System.nanoTime()`. The ns-per-frame rate is fitted through the first and latest pairs and used once the fit window reaches 200 ms (the nominal rate is used before that; the first chunks span <200 ms, so the nominal-rate error there is bounded by the window). Frame 0 is the epoch itself by construction (invariant 1), so read latency and burst delivery cancel out of the slope; on a healthy device the fitted rate is the nominal one and the scheme reduces to the textbook formula. The per-track monotonic clamp (`pts = max(pts, lastPts + 1)`) from §5 is retained as a guard.

**Stop ceiling:** `stop(ceilingUs)` latches the ceiling before the read loop winds down; `computePtsUs` drops every chunk starting at or past it (returns −1, the chunk is never queued). §13.4 sets the ceiling.

### 13.3 The muxer bound — audio queued, flushed only under written video PTS (`Muxer.kt`)

The decisive defect was not a clock at all. Packet inspection of the baseline file showed the first audio sample **in the file** at PTS 0.7476 s under two different PTS schemes: `MediaMuxer` drops every sample written before `start()`, and the audio codec's output format arrives ~0.75 s before the video track's, so the earliest audio samples vanished and the track effectively started late. Symmetrically, the video track can end seconds before the take does (the camera HAL stops delivering; the encoder drops stamped frames), so no audio-side clock scheme can bound the tail either.

Shipped behavior:

- `writeAudio` copies each sample into a pending queue (bytes + PTS + flags); nothing is written to the muxer directly. Samples produced before `start()` survive in the queue.
- A queued sample is flushed only once the video track's last **written** PTS covers it, plus a 300 ms slack (`AUDIO_VIDEO_SLACK_US` — covers the last frame's own duration, unknown to the muxer: ~0.03 s at 30 fps, up to ~0.3 s on the crawling emulator, plus one AAC frame). The flush runs on muxer start, on every video write, and on every audio write.
- At `stopAndRelease`, the final flush **drops** queued samples past the bound instead of writing them. If no video sample was ever written, the final flush keeps everything (there is no picture timeline to bound against).
- Video samples are unchanged: written straight through once started, dropped before start (§12 rule 6 stands for video).

Head and tail alignment are therefore **file-level guarantees**, independent of HAL clock quality: the audio track can neither start after the first picture (its early samples are queued, not dropped) nor extend past the last picture by more than the slack.

### 13.4 Stop path — the ceiling at the source (`RenderThread.kt`)

`RenderThread` tracks `lastVideoPtsNs`, the PTS of the most recent frame handed to the encoder surface. `stopRecordingResult` passes `lastVideoPtsNs / 1000 + 100 ms` to `AudioEncoder.stop(ceilingUs = …)` — a first-line ceiling at the source. The §13.3 muxer bound is the guarantee behind it: even the samples already encoded cannot outrun the written video track in the file.

### 13.5 Map snapshot geometry (`main.dart`, `ui/map_circle.dart`, `MapRenderer.kt`)

The burn's `RepaintBoundary` used to wrap the whole `MapCircle` **column** — the 120 logical px circle plus the place pill plus the OSM attribution, ≈120×160 logical px, snapshot **315×420** — and `MapRenderer.draw` draws the bitmap (full-bitmap source) into the square design rect (padding `w·16/412`, diameter `d = w·120/412`, 315 px at 1080p). A non-square source in a square dest is a squashed disc (baseline burned disc ≈315 wide × 263 tall), with the preview-only pill and attribution baked in.

Shipped: `MapCircle` takes an optional `boundaryKey`; when set, the `RepaintBoundary` wraps **only the circle widget** inside the column (pill and attribution stay in the column, preview-only). `main.dart` passes its `_mapBoundaryKey` and captures through it. Snapshot is now **315×315**. `MapRenderer` does not crop or correct — snapshot squareness is the whole guarantee, which is why invariant 4 binds the boundary, not the renderer.

**Gate evidence:** the `[MAPBURN] STOP` log line carries `snapSize=WxH` (the take's first snapshot pixel size). A successful burn deletes the snapshot PNGs, so the logged size is the durable record the gate (M1, §13.6) asserts on.

### 13.6 The gate — `tools/video_timing_check.py`

Runs in the emulator smoke workflow's smoke leg (`emulator-smoke-test.yml`), immediately after the MAPBURN, GALLERY-SINGLE and BURN-PROGRESS checks, as a hard gate (non-zero exit fails the leg). Frame *content* cannot gate head/tail motion on the emulator (the test-pattern feed has still phases up to ~38 s), so the checker gates the file's **timing structure** — what a player actually shows as a frozen head or a static tail — on both the original and the burned file:

| Check | Rule | Threshold | Baseline |
|---|---|---|---|
| T1 | audio start offset (first audio PTS − first video PTS) | ≤ 0.50 s | +1.87 s |
| T2 | A/V end delta (audio end − video end) | ≤ 0.60 s | +2.54 s |
| T3 | file overhang (container duration − video end) | ≤ 0.60 s | +2.54 s |
| T4 | first-frame duration | ≤ 0.60 s | (Dec freeze guard) |
| T5 | max frame gap in the first 2 s | ≤ 0.75 s | (Dec freeze guard) |
| T6 | last-frame duration | ≤ 0.75 s | — |
| M1 | snapshot square: &#124;w−h&#124;/max(w,h) from `snapSize` on the `[MAPBURN] STOP` line; width within 20% of the design diameter | ≤ 2% skew | 315×420 (25% skew) |
| M2 | map presence: changed-pixel fraction inside the design square, burned vs original frame at t=2 s | ≥ 10% | 22% |

The checker failed on every unfixed variant and passes on the fix. The pre-existing gates stay alongside it: **MAPBURN** (`tools/mapburn_check.py`), **GALLERY-SINGLE** (`tools/gallery_single_check.py`), **BURN-PROGRESS** (`tools/burn_progress_check.py`).

### 13.7 Fix record (issue #302, PR #303, v0.5.35+42)

| Metric (raw + burned take) | Baseline (run 52879972726) | v0.5.35 (run 52900809969) |
|---|---|---|
| Audio start offset vs video | +1.87 s | **−0.06 s** |
| A/V end delta | +2.54 s | **+0.23 s** |
| File overhang past video end | +2.54 s | **+0.23 s** |
| Map snapshot | 315×420 (disc ≈315×263, pill burned in) | **315×315** (round disc, no pill) |

Process note: the shipped mechanism is **not** the Stage-2 plan in `docs/video-defects-302-design.md` (capture-before-epoch + discard/trim, frame-count PTS, drain-to-EOS rework, a `video_defects_check.py` at 0.25/0.35 s thresholds). Implementation measurement killed that plan's premise — the first in-file audio sample sat at PTS 0.7476 s under two different PTS schemes, proving sample loss in the muxer, not only clock error — so the fix bounds audio at the muxer (§13.3), fits the rate (§13.2), and ceilings at stop (§13.4); the gate shipped as `video_timing_check.py` with the thresholds in §13.6. The design doc is kept as the pre-implementation record; this section is the as-built one.
