# In-app update audit + design (lever 63, 2026-12-24)

Stage 1 design; Stage 2 independent review PASS (PR #262), and the
implementation now lives in this same PR, incorporating the review's
six must-pin findings (marked "Pinned in Stage 3" below). Ships in
the next cut after 0.5.28 — no release is cut by this PR.

## Gap (proven)

StoryCam has zero in-app update mechanism: code search for
`in_app_update` / `AppUpdateManager` / `play-core` / `app-update`
across the repo returns 0 hits. Play production is 0.5.28 (vc35)
staged at 20%, and field users are still on 0.5.20 and on the pre-fix
vc31 — Play's own background auto-update is not moving them, and the
app never asks. Every step-up decision (rollout %, review prompt
yield, crash watch) is graded on a denominator polluted by stale
builds. Criterion for this lever: the current-build denominator —
sessions, reviews and crash watch measured on the current build, not
on builds from weeks ago.

## Approach choice

Two candidates:

### A. `in_app_update` pub package

- Current stable is 5.0.0 (pub.dev score pages crawled Dec 2026 show
  `^5.0.0` resolving to 5.0.0 as latest; the 4.2.x line was current
  through 2025). Maintained, Android-only, wraps Play Core
  app-update 2.1.0+ behind a platform channel
  (`checkForUpdate` / `startFlexibleUpdate` /
  `completeFlexibleUpdate` / install-state listener).
- Cost: a new pub dependency whose Android plugin brings its own
  Gradle/Kotlin configuration into a project that is deliberately on
  a pinned toolchain (AGP 9 / Kotlin 2.3 per the WorkManager comment
  in `example/android/app/build.gradle.kts`, `builtInKotlin=false`,
  `newDsl=false` in `gradle.properties`). Every future toolchain bump
  then has one more plugin to break, for a surface we use three
  methods of. It also registers an iOS side we must no-op around
  (the package declares Android-only support, so iOS calls throw
  `MissingPluginException` and still need the same swallow logic).
- It does not remove the hard parts: throttling, recording gate,
  downloaded-restart UX, persistence and tests are all ours either
  way.

### B. Dependency-free platform channel to Play Core (recommended)

- One Gradle line in `example/android/app/build.gradle.kts`:
  `implementation("com.google.android.play:app-update:2.1.0")`
  (the current Play In-App Update library per Android Developers;
  the `-ktx` artifact is not needed — no coroutines, plain
  `Task` listeners). No new pub dependency, `pubspec.yaml` untouched.
- ~150 lines of Kotlin in a new `UpdateChannel.kt` beside the
  existing channels, registered in `MainActivity.configureFlutterEngine`
  exactly like `ShareChannel` (lever 53 `openUrl`: native channel, no
  new pub dep) and `CaptionsChannel`. `MainActivity` already forwards
  `onActivityResult` for ShareChannel; the update flow's request code
  joins that forwarding.
- Dart side mirrors the `ReviewPrompt` precedent
  (`example/lib/review_prompt.dart`): an abstract `UpdatePrompt`
  facade, a production implementation over the channel, and a fake
  injected in widget tests. `DemoApp`/`DemoScreen` gain one optional
  constructor parameter, same as `reviewPrompt`.
- We own the Play Core API surface, but it is small and stable:
  `AppUpdateManagerFactory.create`, `appUpdateInfo`,
  `startUpdateFlowForResult(info, AppUpdateType.FLEXIBLE, activity,
  requestCode)`, `InstallStateUpdatedListener`, `completeUpdate()`.
  This API has been stable since Play Core 2.0; Google's guide is the
  contract.

**Recommendation: B.** Same Play Core artifact lands in the APK either
way; B avoids a pub dependency and its toolchain coupling, matches
two in-repo precedents (lever 53 channel, review-prompt facade), and
keeps the recording gate and throttle in code we control and test.

### Dependency conflicts (checked against `example/pubspec.yaml`)

- `in_app_review: ^2.0.12` already brings Play's review artifact
  (`com.google.android.play:review`) — a sibling split library, not
  `app-update`. The split libraries share only small common
  transitives, which Gradle resolves highest-wins; no version pin or
  exclusion is expected. Stage 3 must prove it, not assume it:
  `./gradlew :app:dependencies` filtered to `com.google.android.play`
  before/after, pasted into the implementation PR.
- `sentry_flutter: ^9.30.1` and `posthog_flutter: ^5.61.0` bring no
  Play artifacts. `package_info_plus` is already present (install
  source for analytics) but is deliberately **not** used as a gate
  (see no-op section).
- `minSdk` is `flutter.minSdkVersion`; Play in-app updates require
  API 21+, which Flutter's floor already exceeds.

## Flow: flexible only

- Flexible flow only, ever. `AppUpdateType.IMMEDIATE` is never
  requested — not for high `updatePriority`, not for old builds.
  A blocking full-screen update over a camera app whose core loop is
  "open, record" is a worse failure than a stale build.
- Sequence: check → if `UPDATE_AVAILABLE` and
  `isUpdateTypeAllowed(FLEXIBLE)` and throttle allows and the camera
  is idle → `startUpdateFlowForResult(FLEXIBLE)`. Play shows its own
  consent dialog; on accept, the download runs in the background
  while the user keeps recording. No custom pre-dialog and no banner
  on the camera screen (the model-download banner was removed for
  exactly this reason; progress lives in Play's UI).
- `InstallStateUpdatedListener` reports state over an EventChannel
  (`dual_cameras_example/update_state`); the MethodChannel
  (`dual_cameras_example/update`) carries `check`, `startFlexible`,
  `completeUpdate`. `AppUpdateInfo` cannot cross the channel, so the
  native side caches the last info object. Pinned in Stage 3: each
  `AppUpdateInfo` is single-use, so the cache is invalidated before
  every start attempt (success, cancel, or failure) and a retry
  always re-checks first; the listener is registered before
  `startUpdateFlowForResult` (Dart also subscribes to the state
  stream before starting) and unregistered on terminal states
  (DOWNLOADED/INSTALLED/CANCELED/FAILED), on EventChannel cancel,
  and on engine detach. The deprecated
  `(info, AppUpdateType.FLEXIBLE, activity, requestCode)` overload is
  required: the guide's `ActivityResultLauncher` variant needs
  `registerForActivityResult` (ComponentActivity) and `MainActivity`
  extends `FlutterActivity`, a plain Activity. Request code 9102,
  distinct from ShareChannel's 9101; `SendIntentException` is caught
  natively.
- On `InstallStatus.DOWNLOADED`: show a SnackBar — "Update
  downloaded — restart to finish installing." with a "Restart"
  action calling `completeUpdate()` (installs and restarts the app).
  Pinned in Stage 3: indefinite duration (365 days; Flutter has no
  infinite constant) with an explicit close icon — a default ~4 s
  bar can expire unseen and strand the update — floating with a
  252dp bottom margin, above the bottom control column (lens pills,
  record row, status, menu), so it never covers the record controls.
  Shown only when idle (below); dismissal re-offers on the next cold
  start (the check reports `DOWNLOADED`); a failed `completeUpdate()`
  does not consume the prompt and re-offers on the next resume.
  Once per session otherwise.
- Resume cases, pinned in Stage 3 (the guide's resume-by-restart
  example is for immediate updates only): on
  `DEVELOPER_TRIGGERED_UPDATE_IN_PROGRESS`, branch on
  `installStatus()` — DOWNLOADING/PENDING → register the listener
  only, never re-consent (consent was already given; re-starting
  would show the dialog on every cold start while the download is
  pending or stalled); DOWNLOADED → restart prompt as above, not
  throttled; any other status (canceled/failed/unknown) is a genuine
  re-consent and goes through the same throttle as a fresh prompt.

## Never during recording

- The consent dialog and the restart SnackBar are both gated on
  `!_controller.value.isRecording && !_busy` at the moment of
  showing. The background download itself is safe during recording
  and is not gated once consented.
- If the gate fails, the prompt is deferred, not dropped. Pinned in
  Stage 3: the mechanism is the `_pendingRecord`/`_pendingResume`
  pending-flag pattern — `_pendingUpdatePrompt` /
  `_pendingRestartPrompt` fired from `_perform`'s finally after
  `_firePendingRecord()` (so a consent dialog never blocks a queued
  shutter tap), which is exactly "after the recording stops and the
  save completes". `AppLifecycleState.resumed` completes deferred
  work only (pending flags, downloaded-restart re-offer); it never
  initiates a fresh consent check — that happens once per cold
  start. A restart is additionally deferred
  while a foreground caption burn is in progress (`_busy` covers
  this); a background caption job survives via WorkManager
  rescheduling, so it does not block the restart prompt.
- One prompt attempt per cold start. No timers, no polling.

## Throttling + persistence

Play consent declined (`RESULT_CANCELED`) must not become a daily
nag, and release cadence must not either:

- First prompt for a given `availableVersionCode`: immediate
  (subject to a 3-day global floor since the last prompt for any
  version, so back-to-back cuts cannot prompt twice in a weekend).
- Same version declined or ignored: re-prompt at most once per
  7 days.
- `updatePriority() >= 4` bypasses the 3-day global floor only —
  never the 7-day same-version interval (pinned in Stage 3; still
  flexible, still idle-gated). Note: priority is set per release via
  the Play Developer API `inAppUpdatePriority` field at release
  creation; Play Console uploads default to 0 and it cannot be
  changed afterwards, and Play aggregates the max priority across
  all version codes between installed and available, across tracks
  (a high-priority internal-track build in between can make a
  production prompt bypass the floor — acceptable, it helps the
  denominator). Setting it is a release-process follow-up, not code
  in this lever.
- `clientVersionStalenessDays()` is read and carried in the check
  result but is **not** a gate: during a staged rollout Play only
  offers the update to the rollout cohort, and staleness counts from
  when Play offered it to this device. Gating on staleness would
  delay exactly the cohort we want on the current build. Null
  staleness (Play does not always know) is treated as 0.
- Throttle state is written only when a prompt is actually shown —
  never on a check that found nothing (a user outside the rollout
  cohort must not burn their first-prompt slot). Pinned in Stage 3,
  the exact write point across the four outcomes: `startFlexible`
  resolves from the forwarded activity result, and the store is
  written on `RESULT_OK` (accepted) and `RESULT_CANCELED`
  (declined) — the dialog was shown. It is NOT written when the flow
  failed to show (`RESULT_IN_APP_UPDATE_FAILED`, start returned
  false, `SendIntentException`, no cached info), nor on a throttled
  or no-update check. Process death during the dialog delivers no
  outcome and writes nothing, so the next launch may prompt again —
  deliberate. One consent attempt per cold start regardless of
  outcome. A `lastPromptAtMs` in the future (clock skew) is treated
  as eligible rather than suppressing prompts until future +
  interval.
- Persistence follows the existing file-based precedent — no
  `shared_preferences` anywhere in the app. A small
  `UpdatePromptStore` (in `example/lib/update_prompt.dart` beside
  the facade) writes one JSON file, `update_prompt_state.json`, in
  the app documents directory via `path_provider`, sync IO inside
  like `CaptionLanguageStore`/`CameraSettingsStore` (async dart:io
  hangs in widget tests' fake-async zone), injectable
  `documentsDirectory` for tests. Fields:
  `lastPromptedVersionCode`, `lastPromptAtMs`. Missing/corrupt file
  = never prompted; failed save = prompt again next launch, never a
  crash. It is a separate file, not a field in `CameraSettings`:
  camera settings are user choices restored into the UI; this is
  bookkeeping, and mixing it in would make every settings save carry
  update state.

## Startup hook

- `main()` is untouched: nothing is awaited before `runApp`, camera
  auto-init (issue #46) is never delayed.
- In `DemoScreen.initState`, the existing post-frame callback already
  runs `unawaited(_autoStart(settingsFuture, bootstrapFuture))`.
  The update check chains off that same future —
  `unawaited(_autoStart(...).then((_) => _maybePromptUpdate()))` —
  so the permission request and camera open always win, and the
  prompt can only appear over a settled camera screen (ready, or
  failed with its retry status — a user on an unsupported/denied
  camera still benefits from the fix build). Fire-and-forget, whole
  body in try/catch, no status-text change on any failure — the
  `_maybeRequestReview` contract verbatim.
- Lifecycle `resumed` completes deferred work only (pending
  consent/restart flags, downloaded-restart re-offer after a failed
  `completeUpdate()`), never a fresh consent check.

## Graceful no-op

Every failure is a silent no-op: no status change, no `_error`, no
crash, recording unaffected.

- **Non-Play installs** (sideload, internal APK): Play's
  `appUpdateInfo` task fails (`ERROR_APP_NOT_OWNED`) or reports
  `UPDATE_NOT_AVAILABLE`. Swallowed. We deliberately do not pre-gate
  on `package_info_plus` installerStore: Play's answer is the source
  of truth, and an installer-string gate risks false negatives for
  legitimate Play installs.
- **Emulator / CI** (no Play Store, or Play present but app not
  Play-installed): same failure path, swallowed. The emulator smoke
  must pass with the check failing — that is a test-plan item, not a
  hope.
- **iOS**: the production facade checks `Platform.isAndroid` first
  and returns "not available" without touching a channel; no iOS
  channel is registered. Pinned in Stage 3 as an ordering rule: the
  platform gate runs before any `UpdatePromptStore`/`path_provider`
  IO, so the existing widget tests (which inject no fake) stay a
  silent no-op on the test host, while tests that inject the fake
  still exercise the full logic.
- **Errors**: channel errors, `MissingPluginException`, Play task
  failures and `startUpdateFlowForResult` returning false are all
  caught in Dart and in Kotlin; the listener is unregistered on
  engine detach so a dead engine cannot leak callbacks.
- App start is never blocked: the check is post-frame,
  fire-and-forget, after camera auto-init, with no await in `main()`.

## Analytics

No new event. `analytics.dart` carries a deliberate 8-event funnel
contract; the lever's criterion — current-build denominator — is
already measurable from `app_open`'s `app_version` mix plus Play
Console version adoption. A prompt-shown event is a possible
follow-up if the version mix does not move and we need to distinguish
"not prompted" from "prompted and declined".

## Test plan (Stage 3, implemented)

Extend `example/test/widget_test.dart` only — no new test files.
`FakeUpdatePrompt` beside `FakeReviewPrompt`, injected through
`DemoApp(updatePrompt: ...)`; throttle store seeded via a temp
documents directory, same as `captionsOffStore()`.

1. Update available + eligible → after camera open settles,
   `startFlexible` called exactly once; status still
   "Ready to tell your story".
2. Throttled (prompted 1 day ago, same versionCode) → no
   `startFlexible`, store unchanged. Same version at 8 days →
   prompts again. New versionCode inside the 3-day global floor →
   no prompt; with priority >= 4 → prompts. Store write/no-write is
   asserted per outcome: written after accepted and after declined,
   NOT written on failed-to-show, no-update, throttled, or
   in-progress-downloading. Corrupt store file and future-timestamp
   clock skew are unit-tested beside this, plus priority >= 4 not
   bypassing the same-version weekly interval.
3. Recording in progress when the check resolves → no prompt;
   after stop + save → prompt fires.
4. Downloaded state → indefinite, dismissible restart SnackBar
   (duration/behavior/margin/close-icon asserted) appears when idle;
   tapping Restart calls `completeUpdate` once; while recording it
   is deferred until after the save; a failed `completeUpdate`
   re-offers on resume. In-progress/downloading → no `startFlexible`
   (no re-consent).
5. Check throws / unavailable → no status change, no error, and the
   core loop still completes: record, stop, gallery save asserted
   (core-loop proof unchanged).
6. Emulator smoke (existing workflow): app launches, camera
   auto-inits, update check fails gracefully with no Play install —
   smoke stays green.
7. Manual pre-release verification (cannot run in CI): Internal App
   Sharing with two versionCodes — install the older, share the
   newer, confirm consent → background download → restart prompt →
   app restarts on the new build. Recorded in the release checklist,
   not claimed from CI.

## Risks

- **Play Core API changes**: surface is small and stable since 2.0;
  the version is pinned (`app-update:2.1.0`), so an API change can
  only arrive via a deliberate bump, which the dependency-diff check
  in Stage 3 makes visible.
- **16 KB page size**: `app-update` is a pure Java/Kotlin AAR — it
  ships no native `.so`, so it adds no ELF-alignment surface
  (verified in Stage 2 directly from the AAR: manifest/LICENSE/R.txt/
  annotations/classes.jar only, 200,874 B; its transitives
  `core-common:2.0.3`, `play-services-basement:18.1.0`,
  `play-services-tasks:18.0.2` likewise ship no native libs). Stage 3
  still verifies on the built artifact: `lib/` listing of the
  release APK before/after must be identical.
- **APK/AAB size**: gross AAR total ~0.79 MB before dedup/R8; the
  net delta depends on basement/tasks already being present (likely
  via geolocator/in_app_review). Stage 3 measures the actual delta
  and reports it in the PR — the estimate is not the evidence.
- **Consent dialog over first record**: mitigated by chaining after
  camera auto-init and the idle gate; residual race (user taps
  record in the same instant the dialog appears) is Play's system
  dialog over a not-yet-recording camera — acceptable, and the
  throttle means it can happen at most once per version per week.
- **Restart during caption work**: covered above — foreground burn
  defers via `_busy`; background jobs reschedule via WorkManager.
- **Staged-rollout confusion**: users outside the cohort see
  nothing and write no throttle state; when the rollout widens,
  their first prompt is immediate. This is the desired behavior for
  the denominator criterion.

## Honesty notes

Captions remain Russian/English only; this lever changes no caption
surface. No ratings, download counts or adoption numbers are claimed
anywhere in this design — the stale-build observation (0.5.20 /
pre-fix vc31 in the field) is the stated evidence, and the version
mix after shipping is the measurement. Play 0.5.28 (vc35) is staged
at 20%; this ships in the next cut after 0.5.28, and neither this PR
nor the implementation PR cuts a release.

## Guard

Flexible only — never add `IMMEDIATE` without a new design review.
Never prompt or restart-prompt while recording. Throttle state is
written only on a shown prompt. Any new Play artifact beyond
`app-update` (e.g. `-ktx`) needs the dependency diff re-run and
justified in its PR.
