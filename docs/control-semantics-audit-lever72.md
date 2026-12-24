# Camera-screen control semantics audit (lever 72, 2026-12-24)

Surface: TalkBack/accessibility semantics of the three custom
camera-screen controls in `packages/dual_cameras/example/lib/ui/` —
`bottom_menu.dart` (Map / Front / Rear / Captions / Settings),
`lens_pills.dart`, `filter_slider.dart`. Not covered by levers 1–71:
the capture button, last-video tile, map circle, and the
settings/photo/swap IconButtons already carry `Semantics`/`tooltip`
(`story_camera.dart`, `map_circle.dart`); these three controls do not.

## Proven gap (main 1515dc0)

All three controls are bare `GestureDetector` + `Text` with zero
`Semantics` in their files (verified by grep on origin/main):

- Bottom menu: state is bold-white (on) vs white38 (off) — visual only.
- Lens pills: selected pill is white, the rest dark — visual only.
- Filter slider: selected name is big/white with a dot under it,
  the rest dimmed — visual only.

A TalkBack user therefore hears each word as plain text: no button
role, no tap action, and no selected/on state. The controls that
switch camera, lens, filter, map, and captions are undiscoverable
and their state unreadable without sight, on the first screen a new
install lands on.

## Fix design

Wrap each item in `Semantics(button: true, selected: <state>,
label: <spoken label>, onTap: <same callback>)` with the existing
`GestureDetector` inside `ExcludeSemantics`, mirroring the existing
capture-control pattern in `story_camera.dart` (Semantics + onTap +
button + label, child excluded so the word is not read twice).
Touch behavior, keys, layout, colors, and text are unchanged.

- Bottom menu: label = the word (`Map`, `Front`, `Rear`, `Captions`,
  `Settings`); `selected` = the item's on-state for Map/Front/Rear/
  Captions; Settings is a plain button (no selected state — it is
  always bold by design and opens the dialog).
- Lens pills: label = `<label> lens` (e.g. `0.5 lens`, `1 lens`);
  `selected` = `selectedRatio == lens.ratio`.
- Filter slider: label = `<name> filter` (e.g. `Original filter`,
  `Vice City filter`); `selected` = `filter == selected`;
  `enabled` mirrors the existing `enabled` flag and `onTap` is null
  when disabled, matching the GestureDetector.

## Tests

Extend the existing `widget_test.dart` (no new test file): pump the
camera screen as existing tests do, `ensureSemantics`, and assert
for one item of each control that the semantics node has the button
flag, the tap action, the expected label, and the selected flag
matching the visual state (and not selected for an off item).
Existing tap-by-key tests must keep passing unchanged (keys stay on
the GestureDetectors).

## Honesty limits

- English spoken labels only, matching the in-app UI language;
  captions remain Russian/English only. No capability claim changes.
- Ships in the next release cut after 0.5.28 (vc35 staged 20%);
  no vc36 cut on this alone. No ratings/downloads claims.
- Channels pcqpcq/fluttergems remain held (Total impressions
  ~188/day, above the 131–174/day cooling band, Dec 23 grade).
  No SEO article, no new Play locale.

## Rejected this run

- R8 minify/shrinkResources: dex is 2.21 MB compressed of the
  53.9 MB v0.5.28 APK (~94% native libs); ~2% download gain against
  reflection keep-rule risk. Not worth it.
- Caption-model size disclosure: already in the Play listing (all
  locales), landing FAQ, and Settings (~160 MB first use).
- README/llms.txt install-referrer tagging: lever 42 deliberately
  kept llms URLs canonical; not overturning that without new
  evidence. README alone is too thin for a lever.

## Verification plan

- Stage 2 design review PASS on this doc before implementation.
- build-apk (unit/widget tests) + emulator smoke (core-loop proof)
  SUCCESS on the PR head; iOS cancelled/0-steps is the known
  macOS-capacity pattern, non-gating.
- Stage 4 independent review PASS on the final head before merge.
- After merge: main readback contains the three Semantics wrappers
  and this doc.
