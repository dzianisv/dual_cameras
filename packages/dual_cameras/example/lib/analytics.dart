import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:posthog_flutter/posthog_flutter.dart';

/// Analytics (PostHog) for StoryCam.
///
/// Mirrors [crash_reporting.dart] exactly: the API key comes from
/// `--dart-define POSTHOG_API_KEY=...` at build time and is never committed
/// to the repo. When it is empty (the default), analytics is fully
/// disabled: [init] returns immediately, PostHog is never initialized, and
/// no network calls are made — the app behaves exactly as if this file did
/// not exist, and no state file is written.
///
/// Config (posthog_flutter 5.61.0, verified against the SDK source):
/// US host `https://us.i.posthog.com` (explicit); session replay off
/// (`sessionReplay = false`); application-lifecycle autocapture off
/// (`captureApplicationLifecycleEvents = false` — it defaults to `true`
/// and would otherwise emit `Application Opened` on every foreground
/// return). There is no Dart flag for screen views: the native Android/iOS
/// plugins hard-code `captureScreenViews = false`, and `$screen` events
/// only fire via `PosthogObserver`, which this app never installs — so no
/// screen-view autocapture occurs. Desktop tracking is not enabled
/// (`enableWindowsAndLinux = false`; the app is mobile-only).
/// `$exception` autocapture does not fire either: every error-tracking
/// autocapture flag in `PostHogErrorTrackingConfig` defaults to `false`
/// (Flutter errors, dispatcher errors, isolate errors, native exceptions
/// and native crashes) — Sentry owns crashes, PostHog never sees them.
///
/// Only the 8 funnel events below are ever captured, each carrying
/// `app_version` + `install_source` and no personal data (counts, codes
/// and booleans only — no file paths, no caption text, no location).
/// All captures are fire-and-forget and never throw, so analytics can
/// never delay or break a flow.
///
/// Play install-referrer attribution (lever 73, issue #139): on a Play
/// install the app reads the install referrer once via the native
/// `InstallReferrerChannel`, keeps only allowlisted `utm_source` /
/// `utm_medium` / `utm_campaign` values (our own published link tags —
/// never the raw referrer, click IDs, or timestamps), persists them,
/// and attaches them as `install_utm_*` to every event. `app_open`
/// also carries `install_referrer_status`. Resolution runs unawaited
/// off the startup path, retries transient failures on later launches
/// up to a 5-attempt cap, and is terminal once resolved. The design is
/// `docs/install-referrer-attribution-audit-lever73.md`.
///
/// The background caption isolate (`captionJobMain`) initializes analytics
/// separately in `runCaptionJob` — Dart statics are isolate-local, so the
/// main isolate's init does not carry over — and emits `captions_done`
/// with `job: 'background'` on job completion. The background gap is now
/// closed: foreground and background completions are both covered.
class Analytics {
  Analytics._();

  static bool _initialized = false;

  /// True only after [init] successfully initialized PostHog with a key.
  static bool get isInitialized => _initialized;

  /// The API key passed at build time, or '' when analytics is disabled.
  static String get apiKey =>
      const String.fromEnvironment('POSTHOG_API_KEY', defaultValue: '');

  static const _host = 'https://us.i.posthog.com';
  static const _stateFileName = 'analytics_state.json';

  static String _appVersion = 'unknown';
  static String _installSource = 'unknown';

  /// Allowlisted campaign values attached to every event as
  /// `install_utm_*`, empty when unattributed. Set from persisted state
  /// at [init] (re-validated on load) and when resolution completes.
  static Map<String, Object> _campaignProperties = const {};

  /// Terminal referrer status once resolved: `attributed`,
  /// `organic_or_untagged`, `unsupported`, or `unavailable`.
  static String? _referrerTerminalStatus;

  /// Whether this isolate may report a referrer status other than
  /// `not_play`: a Play install, or a test resolver was provided (the
  /// seam bypasses the platform/install-source gates, key gate aside).
  static bool _referrerEligible = false;

  /// In-flight install-referrer resolution started by [init], awaited
  /// (with a cap) by [appOpen]. Never throws.
  static Future<void>? _referrerResolution;

  /// Serializes state-file load-modify-save cycles so the resolution,
  /// `appOpen`, and `coreActionDone` writers cannot clobber each
  /// other's fields with a stale state object.
  static Future<void> _stateQueue = Future<void>.value();

  // Sanitization allowlists (lever 73). Identical to the native side
  // in InstallReferrerChannel.kt — a change to one without the other
  // is a defect. The campaign set is the 28 published page slugs; a
  // future slug is dropped until it is added here in the same change
  // that starts emitting the tag.
  static const _allowedUtmSources = {'website', 'share'};
  static const _allowedUtmMediums = {'cta', 'share', 'qr', 'video', 'app'};
  static const _allowedUtmCampaigns = {
    'home',
    'storycam',
    'privacy',
    'blog-hub',
    'latest',
    '404',
    'add-map-to-video-android',
    'avtosubtitry-na-video',
    'bereal-style-dual-camera-video',
    'dual-camera-compatibility-check-android',
    'dual-camera-recording-guide',
    'dual-camera-sports-action-video',
    'dual-camera-video-tiktok-reels-shorts-android',
    'front-aur-back-camera-ek-saath-record-kaise-karein-android',
    'front-und-rueckkamera-gleichzeitig-aufnehmen-android',
    'grabar-camara-frontal-y-trasera-a-la-vez-android',
    'gravar-camera-frontal-e-traseira-ao-mesmo-tempo-android',
    'how-to-record-front-and-back-cameras-android',
    'intervyu-na-odin-telefon',
    'merekam-kamera-depan-dan-belakang-bersamaan-android',
    'offline-captions-russian-english',
    'reaction-videos-front-back-camera',
    'record-interview-both-sides-one-phone',
    'travel-vlog-story',
    'video-reaktsiya-kartinka-v-kartinke',
    'video-s-veloprogulki',
    'videoblog-puteshestviy',
    'zapis-s-dvuh-kamer',
  };
  static final _campaignPattern = RegExp(r'^[a-z0-9][a-z0-9-]{0,63}$');
  static const _terminalReferrerStatuses = {
    'attributed',
    'organic_or_untagged',
    'unsupported',
    'unavailable',
  };
  static const _knownChannelStatuses = {
    'ok',
    'service_unavailable',
    'feature_not_supported',
    'developer_error',
    'service_disconnected',
    'timeout',
    'error',
  };

  /// Transient failures retry on later launches until this many
  /// attempts have been persisted, then resolution is terminally
  /// `unavailable`.
  static const _maxReferrerAttempts = 5;

  /// Test-only event sink: when set, [capture] routes events here instead
  /// of the PostHog SDK, so widget tests can assert each event fires at
  /// its hook point without a key or network. Same pattern as the
  /// injected [initializer] override.
  static void Function(String event, Map<String, Object> properties)?
      _captureSink;

  /// Test-only documents-directory override for the persisted state file.
  static Future<Directory> Function()? _documentsDirectoryOverride;

  /// Initializes PostHog when a key is present; a no-op otherwise.
  ///
  /// [apiKeyOverride], [initializer], [versionOverride] and
  /// [installSourceOverride] exist for tests: the overrides stand in for
  /// the `--dart-define` and for `PackageInfo` (which has no plugin in
  /// `flutter test`), and the initializer stands in for the real
  /// `Posthog().setup` so tests can prove the gating logic without
  /// touching the network. A failing initializer never breaks app startup:
  /// the error is logged and the app runs without analytics.
  ///
  /// [resolveInstallReferrer] is false in the background caption
  /// isolate: its headless engine has no `MainActivity` channel
  /// registration, and it must never write referrer state. It still
  /// loads persisted campaign fields so background `captions_done`
  /// carries them. [installReferrerResolver] is the test seam for the
  /// native channel call; a provided resolver bypasses the
  /// platform/install-source gates (not the key gate) so tests can
  /// drive every status on a non-Android host.
  static Future<void> init({
    String? apiKeyOverride,
    Future<void> Function(String apiKey)? initializer,
    String? versionOverride,
    String? installSourceOverride,
    void Function(String event, Map<String, Object> properties)? captureSink,
    Future<Directory> Function()? documentsDirectory,
    bool resolveInstallReferrer = true,
    Future<Map<String, Object?>?> Function()? installReferrerResolver,
  }) async {
    final resolved = apiKeyOverride ?? apiKey;
    if (resolved.isEmpty) return;
    try {
      await (initializer ?? _defaultInitializer)(resolved);
      _captureSink = captureSink;
      _documentsDirectoryOverride = documentsDirectory;
      _appVersion = versionOverride ?? await _resolveAppVersion();
      _installSource = installSourceOverride ?? await _resolveInstallSource();
      _initialized = true;
      // Load persisted state once. Campaign fields are re-validated
      // against the allowlists on load (in _AnalyticsState.fromJson),
      // so a hand-edited or restored state file can never inject a
      // non-allowlisted value into an event; invalid fields are
      // dropped here and scrubbed from the file on the next save.
      final state = await _loadState();
      _applyPersistedReferrer(state);
      _referrerEligible =
          _installSource == 'play' || installReferrerResolver != null;
      if (resolveInstallReferrer &&
          _referrerEligible &&
          _referrerTerminalStatus == null) {
        if (state.installReferrerAttempts >= _maxReferrerAttempts) {
          // Crash hole: the attempt count is persisted before the
          // channel call, so a crash on the last attempt leaves the
          // cap reached with no terminal status. That is itself
          // terminal — persist and report `unavailable`, no call.
          await _persistReferrerTerminal('unavailable');
        } else {
          // Unawaited: init gains no new wait on the startup path.
          // appOpen awaits this future with a 2 s cap.
          _referrerResolution =
              _resolveInstallReferrer(installReferrerResolver);
          unawaited(_referrerResolution!);
        }
      }
    } catch (e) {
      debugPrint('StoryCam: analytics failed to start: $e');
    }
  }

  /// Applies validated persisted campaign fields + terminal status to
  /// the in-memory event properties.
  static void _applyPersistedReferrer(_AnalyticsState state) {
    _campaignProperties = {
      if (state.installUtmSource != null)
        'install_utm_source': state.installUtmSource!,
      if (state.installUtmMedium != null)
        'install_utm_medium': state.installUtmMedium!,
      if (state.installUtmCampaign != null)
        'install_utm_campaign': state.installUtmCampaign!,
    };
    _referrerTerminalStatus = state.installReferrerStatus;
  }

  /// The status `app_open` reports: the terminal status once resolved,
  /// `not_play` when this install can never resolve, else `pending`
  /// (resolution still running past the appOpen cap, or a transient
  /// failure with attempts remaining).
  static String get _reportedReferrerStatus {
    final terminal = _referrerTerminalStatus;
    if (terminal != null) return terminal;
    return _referrerEligible ? 'pending' : 'not_play';
  }

  /// One resolution attempt. The attempt count is persisted before the
  /// channel call, so a crash during resolution still consumes an
  /// attempt. Never throws.
  static Future<void> _resolveInstallReferrer(
    Future<Map<String, Object?>?> Function()? resolver,
  ) async {
    try {
      var shouldCall = false;
      var attempts = 0;
      final pre = await _updateState((state) {
        if (state.installReferrerStatus != null ||
            state.installReferrerAttempts >= _maxReferrerAttempts) {
          return state;
        }
        shouldCall = true;
        attempts = state.installReferrerAttempts + 1;
        return state.copyWith(installReferrerAttempts: attempts);
      });
      if (!shouldCall) {
        // Defensive: init already gates both cases, but state may
        // have changed between init's load and this update.
        _applyPersistedReferrer(pre);
        if (pre.installReferrerStatus == null &&
            pre.installReferrerAttempts >= _maxReferrerAttempts) {
          await _persistReferrerTerminal('unavailable');
        }
        return;
      }
      Map<String, Object?>? result;
      try {
        result = await (resolver ?? _defaultInstallReferrerResolver)();
      } catch (_) {
        result = null;
      }
      final rawStatus = result?['status'];
      // Unknown or missing status is a transient error; extra map
      // keys and non-String field values are dropped below.
      final status =
          rawStatus is String && _knownChannelStatuses.contains(rawStatus)
              ? rawStatus
              : 'error';
      if (status == 'ok') {
        final fields = _sanitizeChannelFields(result!);
        await _persistReferrerTerminal(
          fields.isEmpty ? 'organic_or_untagged' : 'attributed',
          fields: fields,
        );
      } else if (status == 'feature_not_supported') {
        await _persistReferrerTerminal('unsupported');
      } else if (attempts >= _maxReferrerAttempts) {
        // Transient failure on the last attempt: terminal.
        await _persistReferrerTerminal('unavailable');
      }
      // Otherwise transient with attempts remaining: no terminal
      // status, retry on the next launch, report `pending`.
    } catch (_) {
      // Analytics never breaks a flow.
    }
  }

  /// Persists a terminal referrer status (and, for an `ok` result,
  /// exactly the sanitized [fields], clearing any absent field) via a
  /// fresh load-modify-save, then applies it in memory.
  static Future<void> _persistReferrerTerminal(
    String status, {
    Map<String, Object>? fields,
  }) async {
    final updated = await _updateState(
      (state) => state.copyWith(
        installUtmSource: fields == null
            ? state.installUtmSource
            : fields['install_utm_source'],
        installUtmMedium: fields == null
            ? state.installUtmMedium
            : fields['install_utm_medium'],
        installUtmCampaign: fields == null
            ? state.installUtmCampaign
            : fields['install_utm_campaign'],
        installReferrerStatus: status,
      ),
    );
    _applyPersistedReferrer(updated);
  }

  /// The native channel call: 5 s backstop over the native 4 s
  /// timeout, every error caught as a transient failure (null),
  /// never thrown. Android-gated as belt-and-braces — iOS never
  /// reaches the channel (`installerStore` is null there).
  static Future<Map<String, Object?>?>
      _defaultInstallReferrerResolver() async {
    if (!Platform.isAndroid) return null;
    try {
      return await const MethodChannel(
        'dual_cameras_example/install_referrer',
      )
          .invokeMapMethod<String, Object?>('getInstallReferrer')
          .timeout(const Duration(seconds: 5));
    } catch (_) {
      return null;
    }
  }

  /// Dart-side re-sanitization of the channel result (authoritative
  /// for what is stored and sent): only allowlisted `utm_*` values
  /// survive, as `install_utm_*` event properties.
  static Map<String, Object> _sanitizeChannelFields(
    Map<String, Object?> result,
  ) {
    final source = _validUtmSource(result['utm_source']);
    final medium = _validUtmMedium(result['utm_medium']);
    final campaign = _validUtmCampaign(result['utm_campaign']);
    return {
      if (source != null) 'install_utm_source': source,
      if (medium != null) 'install_utm_medium': medium,
      if (campaign != null) 'install_utm_campaign': campaign,
    };
  }

  static String? _validUtmSource(Object? value) =>
      value is String && _allowedUtmSources.contains(value) ? value : null;

  static String? _validUtmMedium(Object? value) =>
      value is String && _allowedUtmMediums.contains(value) ? value : null;

  static String? _validUtmCampaign(Object? value) => value is String &&
          _allowedUtmCampaigns.contains(value) &&
          _campaignPattern.hasMatch(value)
      ? value
      : null;

  static Future<void> _defaultInitializer(String apiKey) async {
    final config = PostHogConfig(apiKey)
      ..host = _host
      // Verification builds only (issue #126): POSTHOG_DEBUG=true turns
      // on the SDK's native debug logging so CI can prove events are
      // captured and flushed from logcat. Default false — production
      // builds never define it and behave exactly as before.
      ..debug = const bool.fromEnvironment('POSTHOG_DEBUG',
          defaultValue: false)
      ..captureApplicationLifecycleEvents = false
      ..sessionReplay = false
      // The only way to opt out of the SDK's experimental Windows/Linux
      // tracking; the app is mobile-only, so this is belt-and-braces for
      // "do not enable desktop tracking".
      // ignore: experimental_member_use
      ..enableWindowsAndLinux = false;
    await Posthog().setup(config);
  }

  /// `version+buildNumber` from the app package (e.g. `0.5.10+15`).
  /// Falls back to `unknown` — never a crash — when PackageInfo fails.
  static Future<String> _resolveAppVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      return '${info.version}+${info.buildNumber}';
    } catch (_) {
      return 'unknown';
    }
  }

  /// `play` for a Play install (`com.android.vending`), `other` for any
  /// other non-empty installer store, `unknown` when there is none (which
  /// is also the iOS answer — `installerStore` is null there, and
  /// TestFlight vs App Store is indistinguishable via this API).
  static Future<String> _resolveInstallSource() async {
    try {
      final info = await PackageInfo.fromPlatform();
      final store = info.installerStore;
      if (store == null || store.isEmpty) return 'unknown';
      return store == 'com.android.vending' ? 'play' : 'other';
    } catch (_) {
      return 'unknown';
    }
  }

  /// Low-level capture. No-op before [init]; never throws. Every event
  /// carries `app_version` + `install_source`, plus the allowlisted
  /// `install_utm_*` campaign fields when attributed (absent keys when
  /// not). Reserved keys are written last: caller properties can never
  /// spoof version, source, or campaign fields.
  static void capture(String event, {Map<String, Object>? properties}) {
    if (!_initialized) return;
    final merged = <String, Object>{
      ...?properties,
      'app_version': _appVersion,
      'install_source': _installSource,
      ..._campaignProperties,
    };
    try {
      final sink = _captureSink;
      if (sink != null) {
        sink(event, merged);
        return;
      }
      unawaited(Posthog()
          .capture(eventName: event, properties: merged)
          .catchError((Object _) {}));
    } catch (_) {
      // Analytics never breaks a flow.
    }
  }

  /// Best-effort flush of the queued PostHog events. No-op before [init];
  /// never throws. The background caption job awaits this before its
  /// `complete` channel call, so the event is sent before the headless
  /// engine may tear down. Without a flush the event persists in the SDK
  /// queue and retries on the next launch, so a flush failure only affects
  /// delivery timing, never the job. In tests the capture sink replaces
  /// the SDK, so there is nothing queued to flush — and no plugin to
  /// flush through — and this returns immediately.
  static Future<void> flush() async {
    if (!_initialized) return;
    if (_captureSink != null) return;
    try {
      await Posthog().flush();
    } catch (_) {
      // Best effort only — the SDK retries on the next launch.
    }
  }

  /// `app_open` — once per cold start, from `main()` after [init].
  /// `first_open` is true only on the first-ever initialized launch.
  /// Awaits install-referrer resolution with a 2 s cap first (appOpen
  /// is already unawaited from `main()`, so this never delays UI), so
  /// first-launch `app_open` carries the campaign in the normal case;
  /// past the cap the status reports `pending`. Also carries
  /// `install_referrer_status` — the denominator that distinguishes
  /// organic installs from ones we could not read.
  static Future<void> appOpen() async {
    if (!_initialized) return;
    final resolution = _referrerResolution;
    if (resolution != null) {
      try {
        await resolution.timeout(const Duration(seconds: 2));
      } catch (_) {
        // Still resolving past the cap: report `pending`.
      }
    }
    var firstOpen = false;
    await _updateState((state) {
      firstOpen = !state.firstOpenSeen;
      return state.copyWith(firstOpenSeen: true);
    });
    capture('app_open', properties: {
      'first_open': firstOpen,
      'install_referrer_status': _reportedReferrerStatus,
    });
  }

  /// `record_started` — after `startRecording` succeeds.
  static void recordStarted({
    required bool captionsOn,
    required String captionLanguage,
  }) {
    capture('record_started', properties: {
      'captions_on': captionsOn,
      'caption_language': _languageCode(captionLanguage),
    });
  }

  /// `core_action_done` — after a recording is saved to the gallery.
  /// Also fires `core_action_repeat` (with `recording_number`) when the
  /// persisted recordings counter reaches 2 or more: increment-then-
  /// evaluate, so the 2nd recording is the first repeat.
  static Future<void> coreActionDone({
    required bool captionsOn,
    required String captionLanguage,
  }) async {
    if (!_initialized) return;
    var count = 0;
    await _updateState((state) {
      count = state.recordingsCompleted + 1;
      return state.copyWith(recordingsCompleted: count);
    });
    final properties = <String, Object>{
      'captions_on': captionsOn,
      'caption_language': _languageCode(captionLanguage),
    };
    capture('core_action_done', properties: properties);
    if (count >= 2) {
      capture('core_action_repeat',
          properties: {...properties, 'recording_number': count});
    }
  }

  /// `captions_done` — foreground `_captionVideo` success tail, and the
  /// background caption job (`runCaptionJob`) on completion. `job` is
  /// `'foreground'` by default; the background runner passes
  /// `'background'`. The background gap is now closed: the caption isolate
  /// initializes analytics in `runCaptionJob` and emits this event on
  /// success (no event on the noSpeech path, matching the foreground).
  static void captionsDone({
    required int wordCount,
    required String language,
    required String captionLanguage,
    String job = 'foreground',
  }) {
    capture('captions_done', properties: {
      'word_count': wordCount,
      'language': language,
      'caption_language': _languageCode(captionLanguage),
      'job': job,
    });
  }

  /// `share_done` — after every successful share-sheet open.
  static void shareDone({required bool captionsOn}) {
    capture('share_done', properties: {'captions_on': captionsOn});
  }

  /// `model_ready` — `_loadModel` success. `cached` comes from the
  /// progress stream: a cached model reports 0 then 1 with nothing
  /// between, so no intermediate progress value means it was cached.
  static void modelReady({required bool cached}) {
    capture('model_ready', properties: {'cached': cached});
  }

  /// `model_download_failed` — `_loadModel` failure. `reason` is a short
  /// typed code mapped at the hook (`stopped` / `storage` / `server` /
  /// `verification` / `download`, issue #153), never a raw exception
  /// message. `http_status` is present only for server-class failures
  /// that carry the HTTP status which caused them (issue #153), so
  /// field telemetry can tell a 403 from a 503 from a 416.
  static void modelDownloadFailed({required String reason, int? httpStatus}) {
    capture('model_download_failed', properties: {
      'reason': reason,
      if (httpStatus != null) 'http_status': httpStatus,
    });
  }

  /// The caption-language setting as an event property: `''` (Auto) is
  /// reported as `auto`, matching the design's `auto/ru/en` values.
  static String _languageCode(String code) => code.isEmpty ? 'auto' : code;

  static Future<File> _stateFile() async {
    final dir = await (_documentsDirectoryOverride ??
        getApplicationDocumentsDirectory)();
    return File('${dir.path}/$_stateFileName');
  }

  /// One serialized load-modify-save cycle: [update] sees the freshest
  /// persisted state and its result is written back before the next
  /// cycle runs, so concurrent writers (resolution, appOpen,
  /// coreActionDone) never save a state object loaded before an await
  /// and clobber each other's fields. Returns the updated state.
  static Future<_AnalyticsState> _updateState(
    _AnalyticsState Function(_AnalyticsState state) update,
  ) {
    final run = _stateQueue.then((_) async {
      final updated = update(await _loadState());
      await _saveState(updated);
      return updated;
    });
    _stateQueue = run.then((_) {}, onError: (_) {});
    return run;
  }

  /// The persisted state, or defaults when nothing is stored, the file
  /// is unreadable, or the content is not valid JSON. File IO is
  /// synchronous inside (same precedent as `CaptionLanguageStore`:
  /// real async dart:io never completes inside testWidgets' fake-async
  /// zone). Failures are swallowed: a missed read only means the next
  /// launch reports `first_open` again and the repeat counter restarts.
  static Future<_AnalyticsState> _loadState() async {
    try {
      final file = await _stateFile();
      if (!file.existsSync()) return const _AnalyticsState();
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is Map<String, dynamic>) {
        return _AnalyticsState.fromJson(decoded);
      }
      return const _AnalyticsState();
    } catch (_) {
      return const _AnalyticsState();
    }
  }

  /// Store the state. Failures are swallowed: a missed save only means
  /// the next launch re-reports `first_open` / recounts, never a crash.
  static Future<void> _saveState(_AnalyticsState state) async {
    try {
      final file = await _stateFile();
      file.writeAsStringSync(jsonEncode(state.toJson()), flush: true);
    } catch (_) {
      // Best effort only — see [_loadState].
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _initialized = false;
    _appVersion = 'unknown';
    _installSource = 'unknown';
    _captureSink = null;
    _documentsDirectoryOverride = null;
    _campaignProperties = const {};
    _referrerTerminalStatus = null;
    _referrerEligible = false;
    _referrerResolution = null;
  }
}

/// Persisted analytics state: one small JSON file (`analytics_state.json`
/// via `path_provider`, same file-based precedent as
/// `CaptionLanguageStore` — no `shared_preferences` anywhere in the repo).
class _AnalyticsState {
  const _AnalyticsState({
    this.recordingsCompleted = 0,
    this.firstOpenSeen = false,
    this.installUtmSource,
    this.installUtmMedium,
    this.installUtmCampaign,
    this.installReferrerStatus,
    this.installReferrerAttempts = 0,
  });

  final int recordingsCompleted;
  final bool firstOpenSeen;

  /// Sanitized install-referrer campaign fields (lever 73), absent
  /// when unattributed. Only allowlisted values are ever stored.
  final String? installUtmSource;
  final String? installUtmMedium;
  final String? installUtmCampaign;

  /// Terminal referrer status once resolved, else null.
  final String? installReferrerStatus;

  /// Resolution attempts persisted so far (pre-incremented before
  /// each channel call; capped at 5, then terminal `unavailable`).
  final int installReferrerAttempts;

  /// Tolerant of missing keys (older builds) and re-validates the
  /// campaign fields and status against the allowlists: persisted
  /// state is untrusted input (hand edits, backup restore, other
  /// builds), so a non-allowlisted value loads as absent and is
  /// scrubbed from the file on the next save.
  factory _AnalyticsState.fromJson(Map<String, dynamic> json) {
    final status = json['install_referrer_status'];
    final attempts = json['install_referrer_attempts'];
    return _AnalyticsState(
      recordingsCompleted:
          (json['recordings_completed'] as num?)?.toInt() ?? 0,
      firstOpenSeen: json['first_open_seen'] as bool? ?? false,
      installUtmSource: Analytics._validUtmSource(json['install_utm_source']),
      installUtmMedium: Analytics._validUtmMedium(json['install_utm_medium']),
      installUtmCampaign:
          Analytics._validUtmCampaign(json['install_utm_campaign']),
      installReferrerStatus:
          status is String &&
                  Analytics._terminalReferrerStatuses.contains(status)
              ? status
              : null,
      installReferrerAttempts:
          attempts is num && attempts > 0 ? attempts.toInt() : 0,
    );
  }

  Map<String, Object> toJson() => {
        'recordings_completed': recordingsCompleted,
        'first_open_seen': firstOpenSeen,
        if (installUtmSource != null) 'install_utm_source': installUtmSource!,
        if (installUtmMedium != null) 'install_utm_medium': installUtmMedium!,
        if (installUtmCampaign != null)
          'install_utm_campaign': installUtmCampaign!,
        if (installReferrerStatus != null)
          'install_referrer_status': installReferrerStatus!,
        'install_referrer_attempts': installReferrerAttempts,
      };

  // Sentinel so nullable fields can be explicitly cleared, not just
  // left unchanged.
  static const _unset = Object();

  _AnalyticsState copyWith({
    int? recordingsCompleted,
    bool? firstOpenSeen,
    Object? installUtmSource = _unset,
    Object? installUtmMedium = _unset,
    Object? installUtmCampaign = _unset,
    Object? installReferrerStatus = _unset,
    int? installReferrerAttempts,
  }) =>
      _AnalyticsState(
        recordingsCompleted: recordingsCompleted ?? this.recordingsCompleted,
        firstOpenSeen: firstOpenSeen ?? this.firstOpenSeen,
        installUtmSource: identical(installUtmSource, _unset)
            ? this.installUtmSource
            : installUtmSource as String?,
        installUtmMedium: identical(installUtmMedium, _unset)
            ? this.installUtmMedium
            : installUtmMedium as String?,
        installUtmCampaign: identical(installUtmCampaign, _unset)
            ? this.installUtmCampaign
            : installUtmCampaign as String?,
        installReferrerStatus: identical(installReferrerStatus, _unset)
            ? this.installReferrerStatus
            : installReferrerStatus as String?,
        installReferrerAttempts:
            installReferrerAttempts ?? this.installReferrerAttempts,
      );
}
