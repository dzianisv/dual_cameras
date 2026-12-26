# StoryCam — Play store assets

Prepared 2026-11-14 for the first Play submission (v0.5.4, `app.storycam`).
Every file here is a source or a reviewed copy — nothing is a mockup.

## Files

- `storycam-icon-512.png` — the 512×512 store icon. Source of the
  launcher icons in `packages/dual_cameras/example/android/app/src/main/res/mipmap-*/ic_launcher.png`
  (48/72/96/144/192 px, resized from this file). Replaces the stock
  Flutter logo. Design: a rounded-square "scene" lens with a sunset,
  overlapped by a circular selfie lens — two cameras at once.
  Generated 2026-11-14, reviewed at full size and at 48 px.
- `storycam-feature-graphic-1024x500.png` — the 1024×500 feature
  graphic. Tagline "Film front & back at once." plus "On-device
  captions · No ads · No watermark", composited with PIL (Noto Sans)
  over a generated background in the same visual language as the icon.
  Reviewed: all text sits inside the dark panel, nothing is cut off.
  Rebuilt 2026-12-26 (issue #276, appeeky android-aso audit): the
  right half is now the real dual-capture frame
  (website/assets/demo-back-primary.jpg — peaks plus the selfie
  circle) instead of the icon's sunset art; headline and
  differentiator text are unchanged. Since #276 the graphic is
  uploaded by tools/update_play_screenshots.py together with the
  screenshots (previously Console-only).
- `screenshots/` — Play screenshots. See below.

## Screenshots

Play needs 2–8 phone screenshots, from real tested flows, never
mockups. The live bundle is named by `screenshots/CURRENT` — the
single source of truth the verify/update workflows default to; bump
it in the same PR that pushes a new bundle. Status 2026-12-16:
**current bundle in `screenshots/2026-12-16-localized/`** (EN/RU
byte-copies of the 2026-12-16 bundle + localized es/pt/hi/id cards
for the listings shipped the same day, German de cards added
2026-12-16 for the de-DE listing — see its `README.md`).
Status 2026-12-26: **current bundle in
`screenshots/2026-12-26-aso/`** (issue #276): 8 slots × 7 locales.
Slots 1–5 are byte-copies of the 2026-12-16-localized bundle;
slots 6–8 are new (karaoke-captions close-up, map-burn result
close-up, CTA recap) — see its `README.md`.
Earlier status 2026-12-16: bundle in `screenshots/2026-12-16/`
(slot-3 copy for background caption jobs; slots 1, 2, 4, 5
byte-copies of the 2026-12-02 bundle below). Earlier status
2026-12-02: **rebuilt bundle in `screenshots/2026-12-02/`** (see
its `README.md` + `CRITIC.md`):
10 cards, 1080×1920, EN + RU; slots 1–5 are dual recording / live
map / captions / filters / share, benefit headlines, hook-first per
`docs/play-listing.md`. Slots 1, 2 and 4 were rebuilt with the app's
own real demo output frame + UI redrawn to genuine 0.5.17 geometry
(map circle cropped from a Sierra-geo capture), replacing the
2026-11-21 cards whose preview showed the emulator's synthetic
test-pattern feed (critic FAIL 2026-11-21; those cards shipped to the
live listing on 2026-11-26 under #119). Slots 3 and 5 are unchanged.
The 2026-12-02 bundle replaces slots 1, 2 and 4 in Play Console —
see #124 for the submission state. The 2026-11-21 bundle stays in
`screenshots/2026-11-21/` for the record.

Older notes (kept for the record):

- The first-ever dispatch of `emulator-smoke-test.yml` (run
  43491636991, 2026-11-14) FAILED before installing the APK:
  `adb: filename doesn't end .apk or .apex:` with an empty filename.
  Root cause: the runner executes each `script:` line as a separate
  `sh -c` call, so the `APK=...` variable assigned on one line does
  not exist on the next. The emulator itself booted fine (832 s) —
  the app was never installed, so this failure says nothing about
  the app.
- The fix is staged, not in this PR (workflow files cannot be pushed
  with the current token scope — apply via the GitHub web UI):
  `~/workspace/storycam/publish/emulator-smoke-test-fixed.yml`
  (one-line fix: inline the APK path) and
  `~/workspace/storycam/publish/emulator-screenshots.yml` (new
  multi-shot workflow: launch, Captions sheet, Filters sheet,
  recording, after-recording — taps via `tools/emulator_tap.py`,
  which IS in this PR). After the fixed workflow is applied and
  dispatched, review every screenshot visually before copying any
  of them here — a shot with a black preview, a cut-off button, or
  the wrong language is rejected, not shipped.
- Den's phone screenshots are still the best source (real camera
  feed); emulator shots show real UI but a virtual camera feed.

## What is NOT in this folder

- The 512×512 icon is uploaded in Play Console by hand — Console
  does not read it from the repo. The feature graphic was
  Console-only too until 2026-12-26 (#276); it now ships via
  tools/update_play_screenshots.py. This folder is the source of
  truth for what was uploaded.
- Screenshots are not final until reviewed at store size. A screenshot
  with a defect (black preview, cut-off button, wrong language) is
  rejected, not shipped.
