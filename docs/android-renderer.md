# Android renderer: Impeller disabled (Skia fallback)

**Status:** shipped in 0.5.27 (vc34) · **Issue:** #176 · **Date:** 2026-12-16

## Decision

StoryCam disables Flutter's Impeller renderer on Android and falls back
to Skia:

```xml
<!-- packages/dual_cameras/example/android/app/src/main/AndroidManifest.xml,
     inside <application> -->
<meta-data
    android:name="io.flutter.embedding.android.EnableImpeller"
    android:value="false" />
```

Key, value, and placement follow the Flutter docs
(https://docs.flutter.dev/perf/impeller). iOS is unaffected — Impeller
is the only renderer there. `build-apk.yml` asserts the merged APK
manifest carries `EnableImpeller=false` (aapt2 xmltree) on every build.

## Why

Sentry STORYCAM-1: SIGSEGV in Impeller's GLES backend,
`BlitCopyBufferToTextureCommandGLES::Encode`, on OnePlus 8 Pro /
Android 11 — 2026-12-09 on 0.5.22+29 and again 2026-12-16 on the
mitigated 0.5.26+33. The crash sits on the map-snapshot path
(`RepaintBoundary.toImage()`); bounding those snapshots to one in
flight (PR #178) did not prevent recurrence. Two events / two users in
production crossed the #176 escalation threshold.

Nothing in the app depends on Impeller-only behavior: no
`FragmentProgram`/custom shaders, no `BackdropFilter`/`ImageFilter`, no
platform views. The camera preview is a `Texture` fed by the native
GLES compositor, and compositing/encoding are native GLES/MediaCodec —
both renderer-agnostic. `toImage()` is supported on Skia.

## Cost

- Runtime shader compilation returns: possible first-use jank on
  effects Impeller precompiled. The UI is mostly camera texture plus
  simple overlays, so exposure is small but real.
- Skia on Android is legacy. Flutter has announced the Impeller
  opt-out will be removed in a future release, so this is a bridge:
  re-enable Impeller when upstream fixes the GLES blit crash or the
  opt-out is removed, whichever comes first. The upstream report is
  linked from #176.
- The emulator smoke gate (core loop, map burn, caption legs) runs on
  Skia with this manifest and must pass before any publish.

## Re-enabling

Remove the meta-data, remove the `build-apk.yml` guard, update this
doc, and watch Sentry STORYCAM-1 on the first staged rollout. Do not
re-enable on a hunch — only on an upstream fix that names this crash
or a forced removal of the opt-out.
