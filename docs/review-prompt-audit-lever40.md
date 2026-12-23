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
  (restored from an earlier session). Deliberate; covered by widget
  tests T1–T5 (`test/widget_test.dart`) plus the background-variant
  tests (`test/background_jobs_widget_test.dart`), including "a job
  already succeeded at launch never requests the review" (the
  failed-save case is code-true — early return before the request —
  but has no direct test in those files).

## History (corrected after Stage 4 review)

The prompt did not ship in 0.5.21. At the `v0.5.20` tag (and `v0.5.19`)
every successful save already requested the review, behind a
once-per-version gate (`captions/review_prompt_gate.dart`): gate check
→ availability (false = skip without marking) → request → mark prompted
for that version. The mark was written after the request was issued,
so a silent Play no-show burned that version's only chance. 0.5.21
(issue #139) changed the trigger, not the existence: gate removed and
the foreground request moved from save to burn success, so the ask
lands after the enhanced video exists; the background variant still
requested at save in 0.5.21 and moved to the observed burn-success
transition by 0.5.27.

## Field denominator (PostHog 744409, 60d, read 2026-12-23)

Play-source: 61 events / 26 persons.

| Version | app_open | record_started | core_action_done |
|---|---|---|---|
| 0.5.19+24 | 6 persons | 0 | 0 |
| 0.5.20+25 | 19 persons | 3 persons | 2 persons |
| 0.5.27+34 | 1 person | 0 | 0 |

`core_action_done` fires after a recording is saved — the same moment
the old trigger requested. So under the old trigger exactly 2 field
users ever qualified, on 0.5.20: at most 2 review requests issued
(once-per-version gate), each subject to Play's silent quota. Under
the current trigger (0.5.21+), 0 field users have qualified: the only
current-trigger-build user (0.5.27) opened the app twice and never
recorded; `captions_done` has 0 play-source events. The 20% staged
rollout keeps most installs on 0.5.20, whose prompt can fire at most
once per user — and at most twice in total for the only 2 who
qualified, if Play was available on those devices.

## Verdict

reviews = 0 is a denominator effect, not a proven prompt defect: at
most 2 requests have ever been issued to field users, and Play
routinely declines to show the dialog. No code change this lever.

## Residual gap (fix when the denominator exists)

The flagship flow — record, leave, captions finish in the background —
can finish while the app process is dead. On relaunch the job is
already succeeded at first observation, so no prompt is ever requested
for that success. No-speech finishes likewise never prompt. Neither
has cost a review yet (zero qualifying successes under the current
trigger), but both cap the prompt rate once rollout reaches 100%.

Fix design (next code lever, trigger: 100% rollout or first
`captions_done`/`core_action_done` on a 0.5.21+ build, whichever
first): persist prompted job ids (settings store); on first
observation of a ready, speech-found job not in the persisted set,
request once. Record the id only after a request is actually issued —
`_maybeRequestReview` must return whether it requested, since it
silently returns when Play is unavailable and recording on observation
would burn the id (the old gate's mistake). Stale jobs: `CaptionJob`
carries no finish timestamp, so on the first run of the fixed build,
prompt for at most one pre-existing ready job and mark the rest
prompted without requesting, so an old backlog cannot ask repeatedly.
Keep the no-speech exclusion unless field data shows silent takes are
the norm. Extend the background-variant widget tests:
succeeded-at-launch with unprompted id requests once; persisted id
never re-requests; unavailable Play leaves the id unrecorded.

## Guard

Before concluding "prompt broken" from reviews = 0, re-read the field
denominator first: play-source `core_action_done`/`captions_done`
persons by version, split by trigger era (≤0.5.20 save-time
once-per-version; ≥0.5.21 burn-success). A handful of requests against
Play's silent quota explains zero reviews without any defect.
