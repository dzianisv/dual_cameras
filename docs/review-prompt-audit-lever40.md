# Review-prompt path audit (lever 40, 2026-12-22)

Trigger: funnel-grade checklist rule 3 — reviews still 0 despite field
activity (lever39 verdict, issue #139). Question: does the in-app review
prompt fire, and is its trigger reachable on vc34 (0.5.27, production
staged 20%)?

## Code path (v0.5.27 tag)

- Facade: `lib/review_prompt.dart` — `InAppReviewPrompt` delegates to the
  `in_app_review` plugin (`isAvailable` then `requestReview`); no
  app-side once-per-version gate, Play's quota decides display.
- Default Android path (captions ON by default, background caption jobs
  default): at save the prompt is suppressed
  (`backgroundJobOwnsReview = true` whenever captions or a map manifest
  queue a job). `_refreshJobs` requests once per job id when it observes
  an active (queued/running/cancelling) → ready transition with speech
  found (`wasActive && job.ready && !job.noSpeech`).
- Other qualifying moments: plain save with no burn pending (captions
  off, no map manifest); foreground burn success (iOS / injected flag).
- Never prompts: failed/cancelled/no-speech finishes, failed enqueue,
  failed save, and a job already succeeded at first observation
  (restored from an earlier session). All deliberate and covered by
  widget tests T1–T5 (`test/widget_test.dart`) plus the background
  variant tests (`test/background_jobs_widget_test.dart`), including
  "a job already succeeded at launch never requests the review".

## Field denominator (PostHog 744409, 60d, read 2026-12-23)

- Play-source: 61 events / 26 persons. By app version:
  0.5.19+24: 11 events, 0.5.20+25: 48, 0.5.27+34: 2.
- The prompt shipped in 0.5.21 (vc26). Exactly 1 play-source person has
  ever run a prompt-bearing build (0.5.27): 2 `app_open` events, never
  recorded. `core_action_done`: 2 persons, both on pre-prompt builds.
  `captions_done`: 0 play-source events.
- Qualifying successes on prompt-bearing builds: **0**.

## Verdict

reviews = 0 is a denominator effect, not a proven prompt defect. The
20% staged rollout keeps roughly 80% of installs on 0.5.20, which has
no review prompt; the prompt-bearing builds have reached one field user
who never completed a recording. No code change this lever.

## Residual gap (fix when the denominator exists)

The flagship flow — record, leave, captions finish in the background —
can finish while the app process is dead. On relaunch the job is
already succeeded at first observation, so no prompt is ever requested
for that success. No-speech finishes likewise never prompt. Neither has
cost a review yet (zero qualifying successes), but both cap the prompt
rate once rollout reaches 100%.

Fix design (next code lever, trigger: 100% rollout or first
`captions_done`/`core_action_done` on a prompt-bearing build, whichever
first): persist prompted job ids (settings store); on first observation
of a ready, speech-found job not in the persisted set, request once and
record it — including jobs that finished while the process was dead.
Keep the no-speech exclusion unless field data shows silent takes are
the norm. Extend the background-variant widget tests: succeeded-at-
launch with unprompted id requests once; persisted id never re-requests.

## Guard

Before concluding "prompt broken" from reviews = 0, re-read the field
denominator first: play-source persons on prompt-bearing versions and
their `core_action_done`/`captions_done` counts. Zero qualifying
successes means the prompt was never owed a dialog.
