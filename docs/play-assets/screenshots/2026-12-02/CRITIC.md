# StoryCam Play screenshot cards — rebuild 2026-12-02

Bundle: 10 cards, 1080×1920, EN + RU, same order/copy/brand as the
2026-11-21 bundle. Slots 1, 2 and 4 rebuilt; slots 3 and 5 unchanged
(they passed the 2026-11-21 critic as UI-led). Tracked in #124.

## Why
The 2026-11-21 critic failed slots 1/2/4: the camera preview showed
the emulator's synthetic test-pattern feed, which reads as broken
footage. The cards shipped anyway on 2026-11-26 (#119) and the
pattern is still live in slots 1, 2 and 4. StoryCam now has its
first 4 installs (606 impressions, 15.38% listing conversion,
Nov 24–27), so the preview is the conversion lever. Per Den's
standing rule (2026-11-16) he does not take or pick screenshots —
this rebuild needs no phone and no Den action.

## Method (honesty basis)
- Preview content: the app's own real demo output frame,
  `website/assets/demo-back-primary.jpg` (back camera full-frame +
  selfie inset), already public on the StoryCam site. It is actual
  dual-camera output, not stock imagery and not a fabricated feature.
- Map circle: cropped from a genuine emulator capture taken with a
  Sierra Nevada geo fix (CI run 46810248909, branch
  `screenshots/sierra-geo`) — Yosemite Village tiles cohere with the
  alpine demo scene. Place pill ("Yosemite Village, California") and
  the "© OpenStreetMap contributors" attribution are redrawn from
  the `map_circle.dart` styles (black54 pill, white 11px; white70
  9px) at the genuine position; pasting the capture block carried
  its bright test-pattern background over the photo.
- UI: header, filter row, record controls and bottom menu redrawn
  to the genuine 0.5.17 captures' measured geometry and
  enabled/disabled styling (filter row per `filter_slider.dart`:
  selected 19px w800 + dot, unselected white54; scroll-0 clip of
  Simple at the right edge as in the genuine captures).
- Grades replicate the app's `BLIT_FRAGMENT` shader formula with
  the real `GradeParams` from `DualCompositor.kt`: slot 1 =
  Moody (saturation 0.70, exposure 0.92, teal shadows / warm
  highlights, vignette 0.28); slot 4 = Vice City selected
  (saturation 1.35, contrast 1.22, orange-teal split) — the grade
  matches the selected filter and evidences the "incl. Vice City"
  sub-line; slot 2 = Original, ungraded, idle map-hero state. The
  re-critic measured the correspondence (sky saturation/brightness:
  slot 1 Moody 0.38/154 < slot 2 Original 0.46/202 < slot 4 Vice
  City 0.61/229).
- Generators: `~/workspace/storycam/play-cards/build_screens_20261202.py`
  (v3) and `build_cards_20261202.py`; screens in
  `~/workspace/storycam/play-cards/screens-2026-12-02/`; Sierra
  capture in `~/workspace/storycam/play-cards/sierra-capture/`.

## Verdicts
- Builder (v1 bundle): PASS — **superseded, not sustained.** The v1
  bundle was built before the v2 generator existed and its
  "pixel-for-pixel" / Moody-warm-grade claims were inaccurate.
- Independent critic, 2026-12-02 (on v1): **FAIL** — do not upload
  slots 1/2/4 as-is. Test pattern gone and every depicted feature
  verified in v0.5.19 source, but: bundle predated the v2 fix
  (Sierra capture never staged); warm saturated grade contradicted
  Moody's real parameters; lens pill "1" and OSM attribution
  missing; Front/Captions bright instead of dimmed; "Mendocino
  County" pill over an alpine summit; slot 2 showed a post-save
  menu under a "Your route" headline; slots 1 and 4
  indistinguishable at 160px; filter label "Sin" for "Simple".
  Slots 3 EN+RU also failed on a pre-existing defect (1080p/4K
  chips half-clipped) — outside the #124 upload scope, recorded as
  a residual on #124. Slots 5 EN+RU passed.
- Rebuild (v3): every critic must-fix applied — Sierra capture
  staged and used, true Moody/Vice City grades via shader-formula
  replication with the real `GradeParams`, slot 2 idle Original
  map-hero, lens pill + attribution + dimmed off-states restored,
  "Simple" label, slot 4 Vice City selected and visually distinct
  from slot 1.
- Independent re-critic of the v3 bundle, 2026-12-02: **PASS** —
  all six must-fixes verified fixed in the pixels, full gate clean
  (zero test-pattern pixels; every feature verified in v0.5.19
  source; headlines legible at 160px; RU copy correct; slots 3/5
  byte-identical to 2026-11-21). Recorded on #124.
- Post-PASS polish + delta checks: the re-critic's menu nits were
  applied (bottom-menu on-state w800 + black54 scrim per
  `bottom_menu.dart`). Delta round 1 then FAILED the menu band
  only: PIL `ImageDraw` RGBA ink alpha is dropped on
  `convert("RGB")`, so white38 off-labels rendered at 255 and the
  scrim at pure black. Fixed by rewriting all translucent drawing
  as staged `alpha_composite` overlays (menu, filter row, pill,
  attribution, status, buttons); lead re-measured off cores
  103–106, band background 28–50, on cores 255. Delta round 2:
  alpha fix PASS on every measurement, but FAIL on a structural
  blocker it found — lens pill and filter row were in reversed
  vertical order versus the app (`story_camera.dart`: lensPills
  above filterSlider). Fixed (filter row to y846, lens pill to
  [283,746,357,818] with source font/colour; status colour aligned
  to `0xFFCAC6D5`; pill sized to text). A critic-built slot-3/5
  "refresh" (Sierra map swapped into the sheet backgrounds) was
  reviewed and NOT adopted: it does not fix the slot-3 chip
  residual, slot 5 gains a pasted-block artifact, and slots 3/5
  stay byte-identical to the live bundle per the upload scope.
  Delta round 3 verdict: recorded on #124. Final bundle SHA-256:
  01-en `2126cbae…`, 02-en `d94fb574…`, 04-en `6145283b…`, 03-en
  `4fbdaeee…` and 05-en `bfb3b765…` (unchanged) — identical across
  this folder, `website/play-cards/2026-12-02/` and the backup
  bundle.
