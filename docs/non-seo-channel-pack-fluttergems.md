# Non-SEO channel pack — fluttergems/awesome-open-source-flutter-apps (lever 28)

Prepared 2026-12-17 under the CEO decision of 2026-12-16: no new SEO
article and no new listing locale until the Dec 18+ funnel read grades the
Dec 15–16 batch against the 14/100 baseline
(`docs/funnel-grade-checklist-2026-12-18.md`). This is the second prepared
non-SEO channel, after lever 27's pcqpcq/open-source-android-apps candidate.
**Do not execute before the Dec 18+ grade is recorded on #139.**

## Channel evidence (verified 2026-12-17 via GitHub API)

- Repo: https://github.com/fluttergems/awesome-open-source-flutter-apps —
  3,215 stars; curated list of real-world open-source Flutter apps.
- Active intake: open "Add <app> to <category>" issues as recent as
  2026-12-12 (e.g. #842), so the list is accepting additions now.
- Not yet listed: code search in that repo returns 0 hits for both
  `StoryCam` and `dual_cameras`.
- Category fit: `### Photo & Video` in README.md (20 rows at preparation
  time; camera apps such as Libre Camera and Snap Saver are listed there).
- Free and agent-executable: contribution is GitHub issue + fork + PR with
  the gh CLI already in hand. No new account, password, or payment.

## Eligibility (their CONTRIBUTING.md, checked 2026-12-17)

- "Adding real world open source Flutter apps" — StoryCam is the Flutter
  app in `packages/dual_cameras/example`, published on Google Play
  (app.storycam, 0.5.27 staged rollout at 20% at preparation time).
- "Make sure the open source flutter app repository you are adding has been
  updated in the last 3 years" — dzianisv/dual_cameras is updated daily.
- Open source: public repo, MIT license (LICENSE in repo root).

## Execution sequence (only after the Dec 18+ grade)

Per their CONTRIBUTING.md, in order — do not skip the issue step:

1. Raise a new issue in fluttergems/awesome-open-source-flutter-apps with
   the exact title/body below. Wait for assignment/labels.
2. Star and fork that repository (dzianisv account).
3. In the fork, edit README.md: add the exact row below in
   `### Photo & Video`, in alphabetical position (after Snap Saver, before
   Yaga, at preparation time; re-check neighbours at execution).
4. Raise the PR referencing the issue. Wait for review/merge.
5. Record the issue and PR URLs on dzianisv/dual_cameras#139 either way
   (merged, rejected, or stale after 14 days with one polite ping).

Sequencing vs lever 27: the Dec 18+ grade decides. If impressions are
still cooling, execute pcqpcq first (larger, Android-specific), then this
channel in the same week — they reach different audiences (Android app
list vs Flutter app list) and neither blocks the other. If impressions
recovered, hold both and re-grade at the next read.

## Exact issue text

Title:

```
Add StoryCam to Photo & Video
```

Body:

```
Hi! I would like to add StoryCam to the Photo & Video category.

- Project: StoryCam
- Repo: https://github.com/dzianisv/dual_cameras
- Play Store: https://play.google.com/store/apps/details?id=app.storycam
- License: MIT
- Description: Record with the front and back cameras at the same time on Android, with on-device captions (Russian/English) burned into the video. Free, no ads, no watermark.

The app is built with Flutter (packages/dual_cameras/example in the repo) and is actively maintained. Happy to open the PR once assigned.
```

## Exact README row

```
| StoryCam | [Link](https://github.com/dzianisv/dual_cameras) | Record front and back cameras at the same time on Android, with on-device captions (Russian/English) burned in |
```

## Honesty constraints (binding at execution)

- Captions are Russian/English only — the row and issue say so; never
  imply other caption languages.
- No ratings, download counts, or model-compatibility guarantees anywhere
  in the submission. Concurrent front+back recording needs a phone whose
  camera HAL supports it; do not claim universal support.
- Version claims, if any are added at execution, must match the live Play
  track at that moment (0.5.27 staged 20% at preparation time).
