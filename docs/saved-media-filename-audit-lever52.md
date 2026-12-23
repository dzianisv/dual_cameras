# Saved-media filename audit (lever 52)

Date: 2026-12-23. Issue: #139 (first 100 installs). Surface: the file
name every saved StoryCam video/photo carries into the gallery, share
sheet, downloads, and uploads. Not covered by levers 1–51 (lever 43
fixed the share-sheet text, not the file name).

## Proven gap (main 073f269)

- The generic `dual_cameras` plugin writes cache files named
  `dcr_<nanoTime>.mp4/.jpg` on Android
  (`DualCamerasPlugin.kt` startRecording/takePhoto) and
  `dcr_<epoch-ms>.<ext>` on iOS (`DualCamerasPlugin.swift` tempURL).
- The app passed that path straight to `Gal.putVideo`/`Gal.putImage`
  (`main.dart` `_stop`/`_photo`). Gal inserts into MediaStore with
  `DISPLAY_NAME` = the file's basename (verified in
  `ShareChannel.kt` findGalleryRow), so the gallery item, the
  share-sheet attachment, and any later download/upload all carried a
  meaningless upstream-internal name: no StoryCam attribution, no
  readable date, nothing sortable by eye.
- Caption/map burns landed as `cap_<nanoTime>_captioned.mp4`
  (`CaptionsChannel.kt`), which additionally mislabels a map-only
  burn as captioned in the one place the user can read it.

The filename is the one attribution surface that travels with the
file after share text is stripped (lever 43) — and it said nothing.

## Fix (app layer only; plugin contract unchanged)

- `_brandSavedMediaPath` in `main.dart`: after stopRecording /
  takePhoto returns a `dcr_*` cache path, best-effort rename in the
  same directory to `StoryCam_YYYYMMDD_HHmmss_SSS.<ext>` (numeric
  suffix on collision) before the Gal save, so the gallery
  DISPLAY_NAME is branded and sortable. The helper never throws and
  falls back to the original path on any failure, preserving the
  save-first flow (issue #87): a rename failure still saves exactly
  the file the plugin produced. Non-`dcr_` names are untouched.
- Burn output derives from the source stem in `CaptionsChannel.kt`:
  `StoryCam_..._captions.mp4` when words were burned,
  `StoryCam_..._map.mp4` for a map-only burn (honest label, N-G
  parity with the notifications). `CaptionPipeline` passes the
  suffix explicitly; the channel also derives it from empty words
  for older callers. Non-StoryCam sources keep the legacy
  `cap_*_captioned.mp4` name. Collision-safe (`_2`, `_3`, ...).
- Delete lookup already matches the exact name or stem+digits
  suffix with a SIZE proof, so renamed files delete exactly as
  before; comments that hard-coded `dcr_` assumptions were updated
  (ShareChannel, AndroidManifest, file_paths.xml).
- `tools/longrec_check.py` pull gate updated: it hard-coded
  `dcr_*.mp4` and failed smoke 51409378446 on the renamed file
  (MediaStore gate had already passed on
  `StoryCam_20261223_190445_016.mp4`, burn output
  `..._map.mp4` — live proof of the rename). It now pulls the
  newest original (`StoryCam_<timestamp>.mp4` or legacy
  `dcr_*.mp4`), explicitly excluding `_captions`/`_map` twins,
  which may still be encoding at pull time.
- Existing widget tests extended (no new test files): a real
  `dcr_*.mp4` temp file through record/stop must be renamed to
  `StoryCam_<timestamp>.mp4`, saved once, and shared under the new
  name.

## Honesty / scope

- Filename only — no watermark is added to the video itself, and
  the "no watermark" claim is unchanged.
- Captions remain Russian/English only; nothing here claims
  otherwise. No ratings/downloads invented.
- No SEO article/locale; pcqpcq/fluttergems channels stay held
  (Total impressions ~188/day, above the 131–174/day cooling band,
  grade #139 comment 8002757415).
- Ships in the next release cut after 0.5.28 (vc35 staged 20%);
  no release cut in this lever.

## Future guard

Any new saved-media path (new burn variant, export, photo mode)
must land under a `StoryCam_*` name derived the same way, and any
new burn label must stay honest (captions vs map). If the plugin
ever changes its cache-file prefix, `_brandSavedMediaPath`'s
`dcr_` gate is the one place to update.
