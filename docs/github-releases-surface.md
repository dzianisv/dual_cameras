# GitHub Releases discovery surface (lever 31, 2026-12-17)

## Problem found

- `releases/latest` resolved to **v0.3.0 (2026-11-04)** because every release
  since was marked prerelease, so the repo Releases sidebar showed a
  six-week-old build as "Latest".
- The v0.5.27 release body was sideload-only: no Google Play link, and it
  described captions as "multilingual" (captions are Russian/English only).
- The prepared non-SEO channel submissions (pcqpcq, fluttergems; execution
  held for the Dec 18+ funnel grade) link this repo, so their traffic would
  have hit the stale Latest and no Play install path.

## Fix applied 2026-12-17

- v0.5.27 body rewritten Play-first:
  https://play.google.com/store/apps/details?id=app.storycam (free, no ads,
  no watermark), staged rollout at 20% stated plainly, captions
  Russian/English only, sideload kept as the alternative, verification and
  limitations section kept unchanged.
- v0.5.27 marked as the latest full release (`prerelease=false`), read back
  via API: `releases/latest` = v0.5.27.

## Future-release checklist item

On every release, after the Play promote step:

1. Release body starts with the Google Play link and states the rollout
   state honestly (staged percentage or full).
2. Captions described as Russian/English only — never "multilingual".
3. Mark the newest release as Latest (not prerelease) once it is the build
   Play is rolling out; verify `releases/latest` by API readback.
4. Sideload instructions stay as the alternative path, after Play.

The build workflow's release-notes template still generates the old
sideload-only body; updating that template belongs in the next release bump
PR (workflow change, so it rides the release gate rather than a docs PR).
Until then, step 1–3 above are a manual post-promote edit.
