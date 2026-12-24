# Lever 68 — Play feature graphic / icon image-surface audit

Issue #139 (first 100 installs), 2026-12-24. Non-SEO conversion
surface; levers 1–67 did not cover it (phone screenshots were
levers 202/208/220 in PR terms; listing text and locales earlier).

## Gap

`docs/play-assets/storycam-feature-graphic-1024x500.png` has existed
in the repo since the Nov publish prep, but no tool ever read back
whether a feature graphic (or store icon) is actually live on Play
for any of the seven listing locales. `tools/verify_play_listing.py`
listed only `phoneScreenshots`. A missing feature graphic blanks
Play featuring/placement surfaces that render it, and the absence
would be invisible in every verification run to date.

## Change

`tools/verify_play_listing.py`: `list_images` takes an `image_type`
parameter (default `phoneScreenshots`, behavior unchanged); the
verify run now also lists `icon` and `featureGraphic` images per
locale (count, id, sha1 prefix, url). Informational only — the
exit-code contract (screenshot sha1 order) is unchanged, so the
first read cannot break the gate.

## Follow-through

Dispatch the verify workflow after merge. If any locale lacks a
feature graphic, upload the repo graphic through the same
Publisher API route (update tooling) and re-verify; if all locales
carry one, this audit settles with that evidence and the readback
stays in the tool permanently.

Honesty: captions Russian/English only; Play 0.5.28 staged 20%;
no invented ratings/downloads. No SEO article/locale; pcqpcq and
fluttergems channels stay held (Total impressions ~188/day, above
the 131–174/day cooling band).
