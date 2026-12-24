# Lever 73 — Play install-referrer attribution in the app (design)

Issue: #139 (first 100 installs). Design only; no code in this stage.
Base: main `45fa6b228e5d10ea509390f5efc870154f96e008`, read fresh for
this doc. App at base: 0.5.28+35 (`packages/dual_cameras/example/pubspec.yaml`),
production staged 20%.

## Why

Levers 42/43/45/59/61 tagged every install link we control with a Play
install referrer, so Play Console can split *installs* by source. The app
itself never reads that referrer: in PostHog we cannot tell whether a
website-CTA install, a QR install, or a shared-video install ever opened,
recorded, shared, or hit a model-download failure. First-100
discovery/conversion decisions need source-level *activation* evidence
(open / record / share / model failure by campaign), not Console install
counts alone. This lever closes that gap with the Play Install Referrer
API, read once, sanitized to an allowlist, persisted, and attached to the
existing funnel events.

## Current state (main 45fa6b2)

### Analytics seam — `packages/dual_cameras/example/lib/analytics.dart` (361 lines)

- PostHog, key-gated by `--dart-define POSTHOG_API_KEY`. Empty key:
  `init()` returns immediately, PostHog never initializes, no network, no
  state file written. This contract must not change.
- `_resolveInstallSource()` reads `PackageInfo.installerStore`:
  `com.android.vending` → `play`, any other non-empty → `other`, null/empty
  → `unknown` (also the iOS answer). That is the whole of today's
  attribution: installer store only, no campaign.
- Exactly 8 events, all through `capture()`: `app_open`,
  `record_started`, `core_action_done`, `core_action_repeat`,
  `captions_done`, `share_done`, `model_ready`, `model_download_failed`.
  Every event carries `app_version` + `install_source`.
- **Spoofable merge today:** `capture()` builds
  `{'app_version': ..., 'install_source': ..., ...?properties}` — caller
  properties spread last and can overwrite the reserved keys. No caller
  does, but campaign fields must not inherit this (see §Event properties).
- Persisted state: `_AnalyticsState` in `analytics_state.json`
  (path_provider documents dir, sync file IO inside async wrappers,
  failures swallowed). Fields today: `recordings_completed`,
  `first_open_seen`. `_saveState` rewrites the whole file from the passed
  object, so any new field must round-trip through
  `fromJson`/`toJson`/`copyWith` or `appOpen()`/`coreActionDone()` will
  silently erase it.
- Test seams already exist and are the pattern to extend:
  `apiKeyOverride`, `initializer`, `versionOverride`,
  `installSourceOverride`, `captureSink`, `documentsDirectory`,
  `resetForTest()`.

### Call sites

- `lib/main.dart` `main()`: `await Analytics.init();`
  `unawaited(Analytics.appOpen());` then `runApp`. `init` is on the
  startup path before first frame; `appOpen` is fire-and-forget.
- Background caption isolate: `lib/captions/caption_job_runner.dart`
  `runCaptionJob()` calls `await Analytics.init()` (Dart statics are
  isolate-local) and emits `captions_done` with `job: 'background'`, then
  `Analytics.flush()`. Its engine is headless: `MainActivity` channel
  registrations do not exist there.
- Event hooks in `main.dart`: `modelReady`, `modelDownloadFailed`,
  `coreActionDone`, `shareDone`, `captionsDone` (foreground),
  `recordStarted`.

### Native precedent — `UpdateChannel.kt` (lever 63)

- One Gradle line, no pub dependency:
  `implementation("com.google.android.play:app-update:2.1.0")` in
  `packages/dual_cameras/example/android/app/build.gradle.kts`
  `dependencies` block, with an explanatory comment. Same shape here.
- Channel naming: `dual_cameras_example/<name>` —
  `dual_cameras_example/share` (`ShareChannel.NAME`),
  `dual_cameras_example/update` + `.../update_state` (`UpdateChannel`).
- `object` singleton, `const val NAME`, `handle(activity, call, result)`,
  unknown method → `result.notImplemented()`, failures logged with a
  short `TAG` and surfaced as `result.error(...)` or a typed string the
  Dart side swallows. Sideload/no-Play/emulator is a silent no-op.
- `MainActivity.configureFlutterEngine` registers each `MethodChannel`;
  `cleanUpFlutterEngine` calls `UpdateChannel.detach()` to drop callbacks
  before the engine goes away. Pending results abandoned on detach /
  process death are an accepted, documented semantic there.

### What does not exist

No install-referrer client, dependency, channel, or Dart reference
anywhere at base. No `shared_preferences`. No Kotlin unit-test source set
(only `androidTest`); Dart tests are the testable layer.

### Existing UTM values (repo evidence at base)

Scheme (lever 45 guard): `utm_source` = surface, `utm_medium` = variant,
`utm_campaign` = page slug where present.

| Surface | utm_source | utm_medium | utm_campaign | Evidence |
|---|---|---|---|---|
| Website Play CTA anchors | `website` | `cta` | page slug (below) | lever 42; `website/index.html`, `website/storycam.html`, `website/blog/*.html`, `website/privacy.html` (`privacy`), `website/latest.html` (`latest`), `website/blog/index.html` (`blog-hub`), `website/404.html` (`404`) |
| Website Web Share button | `website` | `share` | `home` / `storycam` | lever 61; `data-share-storycam` in `website/index.html` / `website/storycam.html`, `website/assets/share.js` |
| Desktop QR code | `website` | `qr` | `home` | lever 59; `website/assets/play-qr.png` |
| Shared-video text | `share` | `video` | — (absent) | lever 43; `ShareChannel.SHARE_TEXT` |
| Settings "Share StoryCam" | `share` | `app` | — (absent) | lever 45; `ShareChannel.SHARE_APP_TEXT` |

Closed value sets at base:

- `utm_source` ∈ {`website`, `share`}
- `utm_medium` ∈ {`cta`, `share`, `qr`, `video`, `app`}
- `utm_campaign` ∈ 28 page slugs: `home`, `storycam`, `privacy`,
  `blog-hub`, `latest`, `404`, and the 22 blog slugs `add-map-to-video-android`,
  `avtosubtitry-na-video`, `bereal-style-dual-camera-video`,
  `dual-camera-compatibility-check-android`, `dual-camera-recording-guide`,
  `dual-camera-sports-action-video`,
  `dual-camera-video-tiktok-reels-shorts-android`,
  `front-aur-back-camera-ek-saath-record-kaise-karein-android` (longest,
  58 chars), `front-und-rueckkamera-gleichzeitig-aufnehmen-android`,
  `grabar-camara-frontal-y-trasera-a-la-vez-android`,
  `gravar-camera-frontal-e-traseira-ao-mesmo-tempo-android`,
  `how-to-record-front-and-back-cameras-android`, `intervyu-na-odin-telefon`,
  `merekam-kamera-depan-dan-belakang-bersamaan-android`,
  `offline-captions-russian-english`, `reaction-videos-front-back-camera`,
  `record-interview-both-sides-one-phone`, `travel-vlog-story`,
  `video-reaktsiya-kartinka-v-kartinke`, `video-s-veloprogulki`,
  `videoblog-puteshestviy`, `zapis-s-dvuh-kamer`.

JSON-LD `installUrl` and llms.txt canonical URLs stay untagged (lever 42),
so organic/untagged Play installs are a real, expected class — not an
error.

### Privacy wording today — `website/privacy.html`

Effective 17 December 2026, app version 0.5.28. Analytics section: funnel
events "plus the app version and install source"; "never identifies you:
no account, no advertising ID, and no device ID"; PostHog US; session
replay off. `docs/play-data-safety.md` is a superseded draft (lever 38
banner): answers must be re-derived from the shipped build +
`privacy.html` before any form edit.

## Native Android design

New file `.../android/app/src/main/kotlin/app/storycam/InstallReferrerChannel.kt`,
mirroring `UpdateChannel.kt`. No pub dependency.

- Dependency, in `app/build.gradle.kts` `dependencies` with a lever-73
  comment in the house style:
  `implementation("com.android.installreferrer:installreferrer:2.2")`
- Channel: `dual_cameras_example/install_referrer`
  (`InstallReferrerChannel.NAME`), registered in
  `MainActivity.configureFlutterEngine` next to `UpdateChannel`, passing
  `applicationContext` (no Activity needed; the client binds to the Play
  Store service). `cleanUpFlutterEngine` also calls
  `InstallReferrerChannel.detach()`.
- One method: `getInstallReferrer` → `Map<String, Any?>`:
  - `status`: one of `ok`, `service_unavailable`, `feature_not_supported`,
    `developer_error`, `service_disconnected`, `timeout`, `error`.
  - On `ok` only, optionally `utm_source` / `utm_medium` / `utm_campaign`
    (already sanitized natively, §Privacy). Absent keys = absent/organic.
  - Never returns the raw referrer string, and never reads or forwards
    `ReferrerDetails` timestamps (`referrerClickTimestampSeconds`,
    `installBeginTimestampSeconds`, server variants) or
    `googlePlayInstantParam`. Only `installReferrer` is read.
- Flow per call: build a fresh `InstallReferrerClient` with
  `applicationContext`, `startConnection(listener)`. In
  `onInstallReferrerSetupFinished(responseCode)`:
  - `OK` (0): `client.installReferrer` inside try/catch
    (`RemoteException` → `status: error`), parse+sanitize, complete `ok`.
  - `SERVICE_UNAVAILABLE` (1) → `service_unavailable`;
    `FEATURE_NOT_SUPPORTED` (2) → `feature_not_supported`;
    `DEVELOPER_ERROR` (3) → `developer_error`;
    `SERVICE_DISCONNECTED` (-1) → `service_disconnected`;
    any other code → `error`. (Constants from
    `InstallReferrerClient.InstallReferrerResponse`.)
  - `onInstallReferrerServiceDisconnected()`: if not yet completed,
    complete `service_disconnected`. No in-call reconnect loop — Google
    suggests retrying `startConnection`, but our retry unit is the next
    launch under the Dart attempt cap; a reconnect loop on the startup
    path buys nothing at first-100 scale and risks a hang.
- Exactly-once completion: single `AtomicBoolean completed` guarding one
  `finish(status, fields)` that (a) cancels the timeout, (b) calls
  `client.endConnection()` in try/catch, (c) nulls client/pending state,
  (d) completes every pending `Result` once. `endConnection()` runs on
  *every* terminal path — OK, each error code, disconnect, timeout,
  exception, detach. Calling it twice or on a never-connected client is
  guarded, never thrown through.
- Timeout: `Handler(Looper.getMainLooper()).postDelayed(4_000)` armed at
  `startConnection`; on fire, `finish("timeout")`. Dart adds a 5 s
  backstop (§Dart), so a wedged native side can never hang Dart.
- Concurrency: Dart single-flights (§Dart), but natively a second call
  while one is in flight joins the pending-result list and receives the
  same map — never a second client/connection.
- Logging: `Log.i(TAG, "install referrer: $status")` with
  `TAG = "InstallReferrer"` — status only, never referrer content, never
  field values.
- Engine detach: `detach()` cancels the timeout, `endConnection()`s, and
  abandons pending results without completing them (same documented
  semantic as `UpdateChannel.detach()` — completing into a dead engine is
  unsafe; if the Dart isolate somehow survives, its 5 s timeout fires).
  Process death mid-resolution: nothing was persisted by native code;
  Dart's pre-incremented attempt count (§Dart) bounds retries.

## Dart design (`analytics.dart` only, plus one call-site flag)

### When resolution runs

- `Analytics.init()` gains no new await on the startup path. After the
  existing initializer + version/install-source resolution, init:
  1. Loads persisted state once; persisted campaign fields are
     **re-validated against the §Privacy allowlists on load** before
     anything attaches them — a hand-edited, restored, or older-build
     state file can never inject a non-allowlisted value into an event
     or back into persisted state. Valid fields set the in-memory
     campaign properties immediately, so every event from the first
     frame onward carries them on all later launches; invalid fields
     are dropped in memory and scrubbed from the state file on the next
     main-isolate save.
  2. If resolution is still needed (below), starts it **unawaited** and
     stores the future in a static `_referrerResolution` for `appOpen`
     to await.
- `appOpen()` awaits `_referrerResolution` with a 2 s cap before
  capturing (it is already `unawaited` from `main()`, so this never
  delays UI). First-launch `app_open` therefore carries the campaign in
  the normal case. Other very-early first-launch events (e.g.
  `model_ready` from the startup model check) may fire before resolution
  completes and lack campaign fields that once; every later event and
  launch carries them. Queuing/holding all events until resolution was
  rejected: complexity and ordering risk for one event on one launch.
  This race is documented, not hidden — funnel queries should treat
  campaign-absent `model_ready` on `first_open` launches as unknown.
- Resolution needed iff all of: analytics initialized (key present),
  `_installSource == 'play'`, not terminally resolved, attempt count
  under cap, and this isolate is allowed to resolve (next bullet).
- Background isolate: `runCaptionJob` calls
  `Analytics.init(resolveInstallReferrer: false)`. Init still loads
  persisted campaign fields — re-validated on load exactly as in the
  main isolate, dropped in memory if non-allowlisted, never written
  back from here — so background `captions_done` carries them, but
  never touches the channel — the headless engine has no
  `MainActivity` registration and would only get `MissingPluginException`.
  The background isolate never writes referrer state, so it cannot race
  the main isolate's writes.
- iOS / non-Play / analytics-disabled:
  - No key → init returns before anything; no channel call, no state
    file, exactly as today.
  - `install_source` `other`/`unknown` → no channel call. Not persisted
    as terminal: installer can change (sideload now, Play install over
    it later with data retained), so each launch re-evaluates cheaply
    from `installerStore`. Status reported as `not_play` (§Events).
  - iOS additionally never reaches the channel: `installerStore` is null
    there (`unknown`), and the default resolver is Android-gated
    (`Platform.isAndroid`) as belt-and-braces.
- Test seam, following the existing override pattern: init parameter
  `installReferrerResolver` —
  `Future<Map<String, Object?>?> Function()?` — replacing the channel
  call in tests (host test platform is not Android; a provided resolver
  bypasses the platform/install-source gates except the key gate, so
  tests can drive every status). Default resolver:
  `MethodChannel('dual_cameras_example/install_referrer')`
  `.invokeMapMethod<String, Object?>('getInstallReferrer')`
  `.timeout(5s)`, all errors (`PlatformException`,
  `MissingPluginException`, `TimeoutException`) caught → transient
  failure, never thrown.

### Persistence and retry (`analytics_state.json`, existing file)

New `_AnalyticsState` fields, all round-tripped in
`fromJson`/`toJson`/`copyWith` (the erase-on-save trap above):

- `install_utm_source`, `install_utm_medium`, `install_utm_campaign`:
  `String?`, sanitized values only, absent when unattributed.
- `install_referrer_status`: `String?` — terminal status once resolved:
  `attributed`, `organic_or_untagged`, `unsupported`, `unavailable`.
- `install_referrer_attempts`: `int`, default 0.

Semantics:

- Before invoking the channel, persist `attempts + 1` (load-modify-save).
  A crash/process death during resolution therefore still consumes an
  attempt — no unbounded retry loop. State mutations always
  load-modify-save fresh; never save a state object loaded before an
  await (the `appOpen`/`coreActionDone` writers must not clobber
  referrer fields, and vice versa).
- `ok` with ≥1 allowlisted field → persist fields +
  `status: attributed`, terminal. `ok` with none (empty/organic/untagged
  referrer, or everything dropped by sanitization) →
  `status: organic_or_untagged`, terminal. Play returns the referrer of
  the original install; re-reading cannot improve an `ok` answer.
- `feature_not_supported` → `status: unsupported`, terminal (Play Store
  too old; a Store self-update could change this, but the attempt budget
  is better spent not re-asking — revisit only if `unsupported` shows up
  in data).
- Transient (`service_unavailable`, `service_disconnected`,
  `developer_error`, `timeout`, `error`, channel exception): no terminal
  status; retry next launch until `attempts` reaches **5**, then persist
  `status: unavailable`, terminal. Crash hole closed explicitly: the
  attempt count is persisted *before* the channel call, so a crash on
  the 5th attempt leaves `attempts: 5` with no terminal status — on
  init, `attempts >= 5` with no persisted terminal status is itself
  terminal: persist `status: unavailable`, report `unavailable` (never
  `pending` forever), and make no channel call. The same init check
  covers any state file that arrives at/over cap without a status. `developer_error` counts as transient
  so a fixed build gets fresh attempts only via the remaining budget —
  deliberate: it should never occur, and if it does, 5 launches of data
  loss beats an infinite retry.
- Upgrades: existing installs have a state file without the new fields →
  defaults (attempts 0, no status) → resolution runs on first launch of
  the lever-73 build. The Play referrer describes the *original* install,
  so already-installed users from tagged links become attributable
  retroactively; users who installed before tagging (or untagged) resolve
  `organic_or_untagged`. No migration code beyond tolerant `fromJson`
  (missing keys → defaults, the existing pattern). Corrupt state file →
  existing behavior: defaults, re-resolve, `first_open` re-reported.
- Uninstall/reinstall is a new install with a new referrer and empty
  state — correct by construction. Backup/restore (lever 57 rules) may
  carry `analytics_state.json` to a new phone with the old campaign;
  accepted: it is the same user's install lineage, fields are
  allowlisted tags, and `first_open_seen` already has the same property.

## Privacy / sanitization contract

Only allowlisted `utm_source` / `utm_medium` / `utm_campaign` values may
persist or leave the device. Raw referrer, click/install timestamps,
click IDs (`gclid` etc.), and arbitrary parameters never persist, never
leave, never log. Sanitization runs **three times**: natively before crossing
the channel (raw string never leaves the Kotlin object), and again in
Dart before persistence (authoritative for what is stored/sent; also what
the Dart tests pin down), and a third time in Dart on every state-file
load before persisted fields attach to events or are saved again —
persisted state is untrusted input (hand edits, backup restore,
future/older builds). Both sides implement this exact table; a change
to one without the other is a defect.

- Native parse: referrer longer than 512 chars → drop all fields
  (`ok`, unattributed). Split on `&`; each segment must be `key=value`
  with exactly one `=` split (first `=`); key must be exactly
  `utm_source` / `utm_medium` / `utm_campaign` (case-sensitive); unknown
  keys ignored. Value URL-decoded **once** as UTF-8 (`%XX`); `+` is kept
  literal (our values contain none; a `+` then fails validation).
  Malformed percent-escapes / invalid UTF-8 → that field dropped.
  Duplicate key → that field dropped entirely (first-wins and last-wins
  are both spoof-friendly; ambiguity = drop). Empty value → dropped.
  No trimming: surrounding whitespace fails validation.
- Validation (both sides, identical):
  - `utm_source` ∈ {`website`, `share`}
  - `utm_medium` ∈ {`cta`, `share`, `qr`, `video`, `app`}
  - `utm_campaign` ∈ the 28-slug closed set above **and** matches
    `^[a-z0-9][a-z0-9-]{0,63}$` (max 64; longest real slug is 58;
    digit-first is allowed so the live `404` campaign validates).
    Closed set is the privacy boundary — a future blog slug or channel
    (e.g. held pcqpcq/fluttergems tags) is dropped until the allowlist is
    extended in the same change that starts emitting the tag. That
    coupling is the guard, same spirit as the lever-42/43/45 guards.
  - Dart side additionally drops non-`String` values and any extra map
    keys from the channel result; status strings outside the known set
    are treated as transient `error`.
- Consequence: PostHog cardinality is bounded by construction
  (2 × 5 × 28 worst case, far fewer real combinations), values are
  our own published tags, and no user-supplied string can reach PostHog
  or disk through this path. A hand-crafted referrer (anyone can build a
  tagged Play link) can only claim one of our own buckets — acceptable
  for first-100 funnel reads, and noted so nobody treats campaign as
  authenticated.

### Privacy policy / data safety — wording must change

Yes, `website/privacy.html` must change in the implementation PR, before
the build that ships this reaches users: the current sentence ("plus the
app version and install source") would become false. Add campaign
attribution in plain words, e.g. after "install source": "and, for Google
Play installs, which of our links brought you to the store (for example
our website, a QR code, or a shared video) — only that link tag, never
click IDs or timestamps". Keep the no-account/no-ads/no-device-ID claims
(they stay true). Bump the effective date and app-version line at ship
time per the page's own Changes section. `docs/play-data-safety.md` is
superseded; at release, re-derive: still app-activity/analytics purpose,
shared only with PostHog, not linked to identity, no new data type
(not personal info, not a device ID), and verify the merged manifest
gains no new `uses-permission` (the install-referrer library is expected
to add none — prove it from the build, don't assume it). If the Console
form has free text for app activity, mention the install-link tag there
so form, policy, and build agree (lever-38 rule).

## Event properties

- Names: `install_utm_source`, `install_utm_medium`,
  `install_utm_campaign` (prefixed so they cannot collide with PostHog
  `$utm_*` autocapture properties or future caller properties).
- Attached by `capture()` to **all 8 events**, alongside `app_version` +
  `install_source`, whenever attributed — so `app_open`,
  `record_started`, `share_done`, and `model_download_failed` all split
  by campaign, which is the decision this lever exists for. When
  unattributed, the keys are **absent** (not null, not `unknown`) —
  absence is queryable and keeps organic events clean.
- `app_open` additionally carries `install_referrer_status` ∈
  {`attributed`, `organic_or_untagged`, `unsupported`, `unavailable`,
  `not_play`, `pending`} — the denominator that distinguishes "organic"
  from "we couldn't read it". `pending` = resolution still running past
  the 2 s `appOpen` cap, or transient failure with attempts remaining.
  Status on `app_open` only; campaign fields on all 8.
- Precedence / anti-spoof: `capture()` merge order flips to
  `{...?properties, 'app_version': ..., 'install_source': ...,
  ...campaignProperties}` — reserved keys are written last and callers
  cannot spoof campaign (or version/source) fields. No existing caller
  passes reserved keys, so this is behavior-preserving today.

## Acceptance criteria

1. Tagged Play install (any lever-42/43/45/59/61 link) → first
   `app_open` carries the exact `install_utm_*` values for that link and
   `install_referrer_status: attributed`; all subsequent events carry
   the campaign fields, including background `captions_done`.
2. Untagged/organic Play install → `app_open` status
   `organic_or_untagged`, no `install_utm_*` keys on any event, no
   further channel calls on later launches.
3. Sideload / iOS / no-key build → no channel call, no state change
   beyond today's behavior; no-key build still writes no state file.
4. Transient failure → status `pending`, retry next launch, terminal
   `unavailable` after 5 attempts — including a crash after the 5th
   attempt was persisted but before its result was (init over
   `attempts >= 5` with no terminal status persists/reports
   `unavailable`, no channel call); `feature_not_supported` → terminal
   `unsupported` after 1.
5. Malicious/malformed referrer (extra params, click IDs, duplicates,
   double-encoding, oversized, unknown source/medium/campaign) → only
   allowlisted fields persist/send; raw string and timestamps appear in
   no event, no state file, no log line.
6. Caller-supplied `install_utm_*` / `app_version` / `install_source`
   properties never override the reserved values.
7. Startup never blocks on resolution: first frame and recording flow
   are unaffected if the Play service hangs (native 4 s / Dart 5 s /
   `appOpen` 2 s caps), and analytics failures never throw into a flow
   (existing contract).
8. `privacy.html` describes the link tag before the shipping build;
   data-safety answers re-derived and consistent at release.

## Test plan — extend `analytics_test.dart` only

Existing file: 13 tests. No new test file. Net growth **+4 tests**,
each AC-mapped below — justified because sanitization/retry/precedence
are new behavior with no existing coverage to fold into; everything else
folds into existing tests (e.g. the no-key test also asserts the resolver
is never called; `capture attaches app_version and install_source` gains
campaign assertions). Table-driven loops inside each new test keep the
count at +4.

1. **Sanitization table** (AC5): resolver returns maps covering valid
   website/cta/blog-slug, share/video (no campaign), unknown
   source/medium/campaign, duplicate-shaped/extra keys incl. `gclid`,
   non-string values, oversized campaign, uppercase/whitespace values →
   only allowlisted fields in events **and** in the persisted
   `analytics_state.json` bytes (assert the raw file contains no dropped
   value).
2. **Persistence + terminal semantics** (AC1, AC2, AC4, AC5): attributed
   resolution persists; fresh `resetForTest` + init over same state dir
   attaches campaign without calling the resolver again;
   `organic_or_untagged` and `unsupported` likewise terminal. A
   hand-edited state file carrying non-allowlisted campaign values
   attaches none of them on load and the next save scrubs them.
3. **Retry cap** (AC4): transient statuses across simulated launches
   increment attempts, `app_open` status `pending`, 5th failure →
   `unavailable` and resolver not called on the 6th launch; attempt
   count survives a resolver that throws / times out. Crash case: init
   over a pre-seeded state file with `attempts: 5` and no terminal
   status persists/reports `unavailable` and never calls the resolver.
4. **Precedence + all-events + background shape** (AC1, AC6): caller
   properties attempting to spoof reserved keys lose; campaign fields
   present on representative events incl. `model_download_failed`;
   `init(resolveInstallReferrer: false)` over a persisted state attaches
   campaign and never calls the resolver.

Native Kotlin has no unit-test source set and this lever does not add
one; native parse is covered indirectly by the Dart re-validation tests
plus build/emulator proof below. That residual risk (native-only parse
bug) is bounded by Dart dropping anything non-allowlisted.

### Build / emulator proof, and its limits

- `build-apk.yml` (existing): `flutter test` green; release APK + AAB
  build with the new dependency; inspect merged manifest for no new
  `uses-permission`; APK size delta noted (install-referrer AAR is small
  Java/Kotlin, no native libs — verify, don't assume).
- Emulator smoke (existing workflow): sideloaded build boots, records,
  no crash; `install_source` is `other`/`unknown`, so no channel call
  and `app_open` status `not_play` (or, if forced via a debug resolver,
  `service_unavailable` handled silently). Logcat shows at most the
  status line, never referrer content.
- **Cannot be proven without a real Play install:** that a tagged link's
  referrer actually round-trips through Play to this build, Console vs
  PostHog agreement, referrer retention across upgrade for pre-existing
  installs, and Play Store version behavior on real devices. Post-ship
  verification (before trusting campaign splits for a channel decision):
  install from an internal/closed track via one tagged link per surface
  (website CTA, QR, share-video, share-app) on a real device, confirm
  `app_open` campaign values in PostHog, then one untagged install
  confirms `organic_or_untagged`. Until that passes, campaign data is
  directional only.

## Rollout / honesty

- Ships in the next release cut after 0.5.28 (vc35, production staged
  20%); this lever cuts no release and changes no rollout percentage.
- No user-facing copy change in the app; captions claim stays Russian and
  English only; no ratings or download numbers anywhere.
- pcqpcq/fluttergems channels stay held; if they ever launch with tags,
  the allowlist extension ships in that same change (§Privacy).
- No new SEO article, no new listing locale. The only website change is
  the `privacy.html` sentence + date/version bump (§Privacy).
- Implementation file list (for the build stage): `app/build.gradle.kts`
  (one dependency line), new `InstallReferrerChannel.kt`,
  `MainActivity.kt` (register + detach), `lib/analytics.dart`,
  `lib/captions/caption_job_runner.dart` (one flag),
  `test/analytics_test.dart`, `website/privacy.html`. No `pubspec.yaml`
  change.
