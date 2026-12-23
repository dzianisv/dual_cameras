# Lever 54 — gallery album audit (issue #139)

Surface: the gallery album StoryCam media lands in. Not covered by
levers 1–53 (lever 52 branded the saved filename; lever 43 the share
text).

## Proven gap (main cab09db)

All four gallery saves passed no album, so recordings, burns, and
photos landed in the default gallery bucket with no StoryCam album:

- `Gal.putVideo(file)` — original recording, `example/lib/main.dart`
- `Gal.putVideo(burned)` — foreground caption/map burn, same file
- `Gal.putImage(file)` — photo, same file
- `Gal.putVideo(output)` — background caption job,
  `example/lib/captions/caption_job_runner.dart`

Gal 2.3.0 `putVideo`/`putImage` accept `album:` and create the album
if it does not exist (pub.dev API docs, verified 2026-12-23).

## Fix

`album: 'StoryCam'` at all four save sites. Save-first ordering
(issue #87) unchanged; no new dependency; no claim change — captions
remain Russian/English only, Play 0.5.28 staged 20%.

Tests extended in place (no new test files): the existing `gal`
channel mocks in `widget_test.dart` and
`captions/caption_job_runner_test.dart` now record the `album`
argument and assert `'StoryCam'`.

## Guard for future save sites

Any new `Gal.putVideo`/`Gal.putImage` call must pass
`album: 'StoryCam'`; grep `Gal.put` before merging a save-path change.
