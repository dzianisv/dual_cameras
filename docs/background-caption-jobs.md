# Background caption jobs

Android runs caption/map burns as background jobs by default (since
0.5.23): stopping a take enqueues a `CaptionJobWorker` (WorkManager,
expedited, dataSync foreground service) that spawns a headless Flutter
engine running `captionJobMain`. The runner prepares the speech model,
extracts audio, transcribes on-device (sherpa-onnx Whisper), burns
captions and/or the map circle in one `CaptionBurner` pass, saves the
burned file to the gallery with Gal, and reports `complete`/`failed`/
`cancelled` to the worker, which persists the record the job cards read.

## Invariant: one job at a time

**Caption jobs run strictly one at a time, process-wide.** A job whose
predecessor is still running stays in the `queued` state ("Captions
queued" / "Map burn queued" on its card) and starts only after the
earlier job has settled and torn its engine down.

Why: one job already holds a headless Flutter engine, a sherpa-onnx
recognizer, and a MediaCodec decoder+encoder pair, and the burn draws
through process-singleton renderer state — `MapRenderer`'s bitmap cache
(`reset()`/`bitmapFor()` recycle the cached bitmap) and
`KaraokeRenderer`'s shared `Paint` objects (Paint is not thread-safe).
WorkManager unique work is keyed by job id, so without serialization N
quick takes run N jobs in parallel over that shared state and N codec
pairs. That is the STORYCAM-2 field crash (issue #182): SIGABRT 1.7 s
after the fourth stop in 88 s, with three earlier jobs still in flight.
The foreground path always serialized its burns (Dart `_captionQueue`);
the background path must preserve the same invariant.

Enforcement, in depth:

1. `CaptionJobWorker` companion `Mutex` — acquired before the record
   is marked `running`, before `setForeground`, and before the engine
   spawns; released after engine teardown. Terminal/cancelling state
   is re-checked after acquiring, so a job stopped while queued never
   starts an engine. A stop while waiting cancels the worker coroutine
   at the lock; `CaptionJobScheduler.stop` has already marked the
   record `cancelling` and `reconcile` settles it.
2. `CaptionsChannel` runs extract/burn calls on a single-thread
   executor, so no caller (foreground burn, orphan burn outliving a
   cancelled job's teardown, a future parallel path) can run two
   codec passes at once.
3. `MapRenderer.reset`/`draw` and `KaraokeRenderer.draw` are
   synchronized on their singletons, closing the bitmap-recycle and
   Paint races even if a future caller parallelizes burns.

## Consequences

- Recording is never blocked: takes enqueue and the user keeps
  recording; burns drain in enqueue order behind the current job.
- A long queue drains at one burn at a time — the same total codec and
  model work, bounded memory, and no concurrent encoder instances
  competing with the recording encoder.
- Proof: `integration_test/background_job_test.dart` Leg M enqueues
  three map-only jobs back-to-back and asserts never more than one is
  `running`, all succeed, and the burned output reaches the gallery
  (emulator gate: `.github/workflows/emulator-bgjob-proof.yml`).
