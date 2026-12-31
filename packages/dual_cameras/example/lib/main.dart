import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dual_cameras/dual_cameras.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:latlong2/latlong.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:video_player/video_player.dart';

import 'analytics.dart';
import 'captions/caption_job_notifier.dart';
import 'captions/caption_jobs.dart';
import 'captions/caption_job_runner.dart';
import 'captions/caption_language.dart';
import 'captions/caption_language_store.dart';
import 'captions/last_failure_store.dart';
import 'captions/caption_models.dart';
import 'captions/caption_pipeline.dart';
import 'captions/model_download_notifier.dart';
import 'captions/model_manager.dart';
import 'captions/notification_center.dart';
import 'captions/transcriber.dart';
import 'crash_reporting.dart';
import 'map/camera_settings.dart';
import 'map/map_location.dart';
import 'map/place_name.dart';
import 'review_prompt.dart';
import 'update_prompt.dart';
import 'ui/bottom_menu.dart';
import 'ui/filter_slider.dart';
import 'ui/last_video_player.dart';
import 'ui/lens_pills.dart';
import 'ui/location_chip.dart';
import 'ui/map_circle.dart';
import 'ui/story_camera.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Issue #105: explicit edge-to-edge (Android 15 / API 35), matching
  // the native WindowCompat.setDecorFitsSystemWindows(window, false)
  // in MainActivity. The camera screen is
  // always dark (Scaffold 0xFF09090D, black preview), so the bars stay
  // transparent with light icons; controls stay inset via the existing
  // SafeArea widgets in story_camera.dart.
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    systemNavigationBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
    systemNavigationBarIconBrightness: Brightness.light,
  ));
  // No-op when built without --dart-define SENTRY_DSN: Sentry is never
  // initialized and the app boots exactly as before.
  await CrashReporting.init();
  // No-op when built without --dart-define POSTHOG_API_KEY: PostHog is
  // never initialized and the app boots exactly as before.
  await Analytics.init();
  // One open per cold start; fire-and-forget — the state read must never
  // delay startup.
  unawaited(Analytics.appOpen());
  runApp(const DemoApp());
}

/// Headless entrypoint for the background caption-job engine
/// (issue #139). The native worker resolves it library-qualified
/// to THIS library (package:dual_cameras_example/main.dart), so it
/// must stay here: an unqualified lookup searches only the
/// snapshot's root library, which is the test file in
/// integration-test builds (proof run 48299303220, Defect D).
@pragma('vm:entry-point')
Future<void> captionJobMain() => runCaptionJob();

/// Lever 52: give saved media a branded, readable file name.
///
/// The generic dual_cameras plugin returns cache files named
/// `dcr_<nanoTime>.mp4/.jpg`; Gal uses the basename as the gallery
/// DISPLAY_NAME, so that internal name is what users see in the
/// gallery, share sheet, downloads, and uploads. Rename app-side
/// (the plugin contract stays generic) to
/// `StoryCam_YYYYMMDD_HHmmss_SSS.<ext>` in the same directory
/// before the Gal save. Best effort and never throws: any failure
/// returns the original path, so the save-first flow (issue #87)
/// still saves exactly the file the plugin produced. Non-`dcr_`
/// names are left untouched.
Future<String> _brandSavedMediaPath(String path) async {
  try {
    final slash = path.lastIndexOf('/');
    final dir = slash >= 0 ? path.substring(0, slash) : '.';
    final name = slash >= 0 ? path.substring(slash + 1) : path;
    if (!name.startsWith('dcr_')) return path;
    final dot = name.lastIndexOf('.');
    final ext = dot > 0 ? name.substring(dot) : '';
    final now = DateTime.now();
    String two(int value) => value.toString().padLeft(2, '0');
    final stamp = '${now.year}${two(now.month)}${two(now.day)}_'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}_'
        '${now.millisecond.toString().padLeft(3, '0')}';
    var candidate = '$dir/StoryCam_$stamp$ext';
    var suffix = 2;
    while (await File(candidate).exists()) {
      candidate = '$dir/StoryCam_${stamp}_$suffix$ext';
      suffix++;
    }
    return (await File(path).rename(candidate)).path;
  } catch (_) {
    return path;
  }
}

/// The only camera-controller fields the Settings sheet reads (issue
/// #86): isRecording / isInitialized / errorMessage. The sheet's
/// contents closure receives this instead of the full
/// [DualCameraValue], so stats ticks (which change none of these)
/// cannot rebuild it.
typedef _SheetControllerState = ({
  bool isRecording,
  bool isInitialized,
  String? errorMessage,
});

class DemoApp extends StatelessWidget {
  const DemoApp(
      {super.key,
      this.modelManager,
      this.captionJobs,
      this.backgroundCaptions,
      this.captionLanguageStore,
      this.lastFailureStore,
      this.modelDownloadNotifier,
      this.captionJobNotifier,
      this.cameraCommandTimeout,
      this.cameraSettingsStore,
      this.mapLocationService,
      this.placeNameService,
      this.reviewPrompt,
      this.updatePrompt,
      this.updatePromptStore,
      this.deleteFile,
      this.transcriber});

  final ModelManager? modelManager;
  final CaptionJobs? captionJobs;
  final bool? backgroundCaptions;
  final CaptionLanguageStore? captionLanguageStore;
  final LastFailureStore? lastFailureStore;
  final ModelDownloadNotifier? modelDownloadNotifier;
  final CaptionJobNotifier? captionJobNotifier;
  final Duration? cameraCommandTimeout;
  final CameraSettingsStore? cameraSettingsStore;
  final MapLocationService? mapLocationService;
  final PlaceNameService? placeNameService;
  // In-app review prompt (issue #37): injectable seam for widget tests.
  // The facade is the Play call; tests inject a fake that counts
  // requests. Defaults to the real thing.
  final ReviewPrompt? reviewPrompt;
  // Play in-app update prompt (lever 63): injectable seams for widget
  // tests, same pattern as reviewPrompt. Defaults to the real thing.
  final UpdatePrompt? updatePrompt;
  final UpdatePromptStore? updatePromptStore;
  // Issue #56: the real File.delete cannot be forced to throw in a widget
  // test (the host runs as root, so a read-only directory does not fail
  // the unlink), so the twin-failure leg is untestable without this seam
  // — same pattern as transcriber below.
  final Future<void> Function(File file)? deleteFile;
  // Issue #50 (F2 fix): the real Transcriber is sherpa-onnx FFI and
  // cannot run in a widget test, so the twin path is untestable without
  // this seam — same pattern as modelManager above.
  final Transcriber? transcriber;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'StoryCam',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xFFFF526D), brightness: Brightness.dark),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(48, 48),
            foregroundColor: Colors.white,
          ),
        ),
      ),
      home: DemoScreen(
          modelManager: modelManager,
          captionJobs: captionJobs,
          backgroundCaptions: backgroundCaptions,
          captionLanguageStore: captionLanguageStore,
          lastFailureStore: lastFailureStore,
          modelDownloadNotifier: modelDownloadNotifier,
          captionJobNotifier: captionJobNotifier,
          cameraCommandTimeout: cameraCommandTimeout,
          cameraSettingsStore: cameraSettingsStore,
          mapLocationService: mapLocationService,
          placeNameService: placeNameService,
          reviewPrompt: reviewPrompt,
          updatePrompt: updatePrompt,
          updatePromptStore: updatePromptStore,
          deleteFile: deleteFile,
          transcriber: transcriber),
    );
  }
}

class DemoScreen extends StatefulWidget {
  const DemoScreen(
      {super.key,
      this.modelManager,
      this.captionJobs,
      this.backgroundCaptions,
      this.captionLanguageStore,
      this.lastFailureStore,
      this.modelDownloadNotifier,
      this.captionJobNotifier,
      this.cameraCommandTimeout,
      this.cameraSettingsStore,
      this.mapLocationService,
      this.placeNameService,
      this.reviewPrompt,
      this.updatePrompt,
      this.updatePromptStore,
      this.deleteFile,
      this.transcriber});

  final ModelManager? modelManager;
  final CaptionJobs? captionJobs;
  final bool? backgroundCaptions;
  final CaptionLanguageStore? captionLanguageStore;
  final LastFailureStore? lastFailureStore;
  final ModelDownloadNotifier? modelDownloadNotifier;
  final CaptionJobNotifier? captionJobNotifier;
  final Duration? cameraCommandTimeout;
  final CameraSettingsStore? cameraSettingsStore;
  final MapLocationService? mapLocationService;
  final PlaceNameService? placeNameService;
  final ReviewPrompt? reviewPrompt;
  final UpdatePrompt? updatePrompt;
  final UpdatePromptStore? updatePromptStore;
  final Future<void> Function(File file)? deleteFile;
  final Transcriber? transcriber;

  @override
  State<DemoScreen> createState() => _DemoScreenState();
}

class _DemoScreenState extends State<DemoScreen> with WidgetsBindingObserver {
  final DualCameraController _controller = DualCameraController();
  CameraCapabilities? _caps;
  String _status = 'Checking camera support…';
  // Lever 44: camera/mic permanently denied — the capture button opens
  // device settings instead of re-running a start that cannot prompt.
  bool _permissionPermanentlyDenied = false;
  String? _error;
  bool _busy = false;
  Future<void>? _cameraOperation;
  // A shutter tap that lands while a camera command is in flight is queued,
  // not dropped (v0.5.2: a tap during a transient busy window used to vanish
  // with no trace — the v0.5.1 phone defect. The button stays enabled while
  // busy; the tap shows 'Please wait…' at once and fires when the lock frees).
  // Fired only if the screen is still up, the camera is initialized, and
  // nothing is recording by then; otherwise it is dropped.
  bool _pendingRecord = false;
  // A resume re-init that lands while a camera command is in flight is
  // queued, not dropped (issue #18: _guard would drop it silently and
  // _wasBackgrounded is already cleared, so there is no retry — stale
  // preview until the user re-taps Open camera). Fired from `_perform`'s
  // finally once the lock frees; mirrors the _pendingRecord shutter queue.
  bool _pendingResume = false;
  // A lens tap that lands while a camera command is in flight is queued,
  // not dropped (issue #48, Path B: _guard would drop it silently and
  // the pills gave no feedback — the same shape as the v0.5.1 shutter
  // defect _pendingRecord fixed). Only the latest tap is kept; fired
  // from `_perform`'s finally once the lock frees. [_statusBeforeLensWait]
  // holds the status text from before the wait, so 'Please wait…' is
  // restored (not stuck) once the queued switch lands.
  double? _pendingLens;
  String? _statusBeforeLensWait;
  // Watchdog (v0.5.2): a camera command that never returns used to leave
  // `_busy` true forever — a dead screen until the app was killed. Every
  // platform call is now bounded; on timeout the error surfaces like any
  // other command failure and `_busy` clears. The underlying native call is
  // not cancelled (platform calls cannot be), so a very late completion can
  // still flip the controller state afterwards.
  static const _cameraCommandTimeout = Duration(seconds: 20);
  Duration get _cameraTimeout =>
      widget.cameraCommandTimeout ?? _cameraCommandTimeout;
  // Background caption jobs (issue #139): the emulator proof gate
  // PASSED (run 48316093213), so background jobs are now the Android
  // default — a take's captions (and map burn) run in the native
  // WorkManager worker and survive the app closing. iOS has no
  // native worker, so it stays on the foreground burn. The injected
  // `backgroundCaptions` flag still overrides (tests, proof harness).
  late final bool _usesBackgroundJobs =
      widget.backgroundCaptions ?? Platform.isAndroid;
  late final CaptionJobs _jobs = widget.captionJobs ?? CaptionJobs();
  List<CaptionJob> _backgroundJobs = [];
  Timer? _jobPoll;
  // Job ids that already requested the in-app review at burn
  // completion (issue #139): _refreshJobs diffs each poll against the
  // previous list, and this set keeps repeat polls of the same
  // succeeded job from requesting again.
  final Set<String> _reviewPromptedJobIds = {};
  // Resume guard (issue #13): `resumed` also fires when a system dialog
  // closes, with no backgrounding in between — re-initing there would tear
  // down a healthy session and kill a live recording. Only a real
  // backgrounding (`paused`/`hidden`) arms the resume re-init.
  bool _wasBackgrounded = false;
  // In-flight job-list load, shared by the 1 s poll and callers that
  // need a FRESH list (the map stale-dir sweep, Stage 4 Finding 2):
  // awaiting this future returns the load already running instead of
  // the possibly-empty cache an early-return would leave behind.
  Future<List<CaptionJob>?>? _jobsRefresh;
  // POST_NOTIFICATIONS is requested once per session on the
  // background path (Stage 4 Finding 5): at the first background
  // enqueue, or when captions are toggled on — never on every take.
  bool _notificationPermissionRequested = false;
  bool _notificationsEnabled = true;
  final Set<String> _pendingJobActions = {};
  String? _jobError;
  String? _jobLoadError;
  String? get _visibleJobError => _jobError ?? _jobLoadError;

  Future<void> _captionQueue = Future<void>.value();
  int _captionJobs = 0;
  String? _captionSourceFile;
  double? _pendingEv;
  final Map<bool, double> _pendingAspects = {};
  final ValueNotifier<int> _revision = ValueNotifier(0);

  // Issue #86: the only camera-controller fields the Settings sheet
  // reads (isRecording / isInitialized / errorMessage) — never stats.
  // The controller notifies ~2x/s on stats ticks, so wiring the sheet
  // to it rebuilt the whole sheet continuously and uiautomator could
  // not drive anything inside it. This notifier fires only when one of
  // the three fields changes; the sheet listens to it plus _revision
  // instead of the controller. The stats overlay keeps its own
  // ValueListenableBuilder on the controller, so it still updates live.
  final ValueNotifier<_SheetControllerState> _sheetController = ValueNotifier((
    isRecording: false,
    isInitialized: false,
    errorMessage: null,
  ));

  // Issue #86 probe counter: counts Settings-sheet content rebuilds so
  // CI can measure the rebuild rate with the sheet open. debugPrint
  // only; no behaviour change.
  int _sheetRebuilds = 0;

  void _onControllerForSheet() {
    final value = _controller.value;
    final next = (
      isRecording: value.isRecording,
      isInitialized: value.isInitialized,
      errorMessage: value.errorMessage,
    );
    // Records compare by value, and ValueNotifier skips equal values,
    // so stats-only notifications (same three fields) never fire this.
    if (_sheetController.value != next) _sheetController.value = next;
  }

  void _update(VoidCallback change) {
    if (!mounted) return;
    setState(change);
    _revision.value++;
  }

  String? _lastFile;
  // Last successfully saved VIDEO (issue #14) — the file Share attaches.
  // Set only in _stop() after Gal.putVideo succeeds; _photo() also writes
  // _lastFile, so _lastFile means "last capture", not "last video". Never
  // the captioned file: Share always attaches the original uncaptioned
  // video. In-memory only, gone on app restart, same as _lastFile.
  String? _lastVideo;
  // In-memory thumbnail bytes for _lastVideo (issue #50): a real frame
  // at 500 ms, JPEG, max width 128, quality 75, generated in _stop()
  // after Gal.putVideo succeeds. Null while generating or when
  // generation failed — the tile falls back to a video icon, and the
  // menu is never blocked by it. In-memory only, gone on restart.
  Uint8List? _lastVideoThumb;
  // Enqueued background caption job for the last video (issue #50):
  // _stop() retains the id (it was discarded) so Delete can cancel the
  // job for this video through _jobAction. Null when captions run in
  // the foreground or no job was enqueued.
  String? _lastBackgroundJobId;
  bool _circle = true; // Telegram-style: circular selfie inset by default.

  // Exposure (EV) slider — the Sony-style dial, applied live to both cameras.
  double _ev = 0.0;
  double _evMin = -2.0;
  double _evMax = 2.0;
  double _evStep = 1 / 3;
  bool _evSupported = false;

  // Camera-screen settings (issue #20): map & compass, front/rear camera,
  // filter, lens picks. File-based, loaded in initState; every change is
  // saved through [_updateSettings]. The filter lives here now (was the
  // in-memory `_filter`); the mirror flag lives here too (was `_mirrorFront`).
  late final CameraSettingsStore _settingsStore =
      widget.cameraSettingsStore ?? CameraSettingsStore();
  CameraSettings _settings = const CameraSettings();

  // Map & compass (issue #20): position + heading streams, started once
  // the camera is open and the location permission is granted.
  MapLocationService? _mapService;
  MapLocationService get _location =>
      _mapService ??= widget.mapLocationService ?? MapLocationService();
  bool get _ownsMapService => widget.mapLocationService == null;
  LatLng? _position;
  double _heading = 0;
  bool _locationGranted = false;
  StreamSubscription<LatLng>? _positionSub;
  StreamSubscription<double>? _headingSub;

  // Map in recorded video (issue #49): 2 fps RepaintBoundary snapshots
  // of the map circle while recording, burned into the video after stop.
  // Mechanism validated by the pre-implementation spike (99.2% capture,
  // 0 dropped frames, 6.0 MB/min on the emulator) — reused as-is.
  // N-H: the boundary key is a stable State field, created once.
  final GlobalKey _mapBoundaryKey = GlobalKey();
  Timer? _mapCaptureTimer;
  int? _mapTakeId;
  Directory? _mapFramesDir;
  DateTime? _mapRecStart;
  Future<void>? _mapInFlight;
  int _mapSnapAttempted = 0;
  int _mapSnapCaptured = 0;
  int _mapSnapFailed = 0;
  int _mapSnapBytes = 0;
  int _mapSnapMaxBytes = 0;
  int _mapCapHit = 0;
  // Issue #81 instrumentation: the 500 ms tick has no backpressure — it
  // fires whether or not the previous snapshot finished. When a tick
  // starts while the previous snapshot is still in flight, the overrun
  // is logged; per-snapshot durations are tracked and reported on the
  // STOP summary line only, so a quiet take logs nothing beyond
  // START/STOP. (Emulator: ~554 snapshots, 0 overruns — a phone repro
  // is where this pays off.)
  DateTime? _mapSnapInFlightStart;
  int _mapSnapMaxMs = 0;
  int _mapSnapOverruns = 0;
  // Issue #302 §A3: first-snapshot timing vs the Dart record call
  // (the only Dart-side reference; Dart has no native epoch signal)
  // and the snapshot size, logged per take on the STOP line.
  DateTime? _mapRecordCallAt;
  int _mapFirstSnapStartMs = -1;
  int _mapFirstSnapDurMs = -1;
  int _mapSnapWidth = 0;
  int _mapSnapHeight = 0;
  // Track: (take-relative tMs, mapVisible, file) — one sample per snapshot
  // plus one on every map toggle (N-D: the tick skips capture when the
  // boundary is unmounted, i.e. map toggled off, but still records the
  // off-sample). The track IS the burn manifest: the burner draws the
  // latest snapshot at or before each frame time, gated by mapVisible.
  final List<({int tMs, bool mapVisible, String? file})> _mapTrack = [];
  // Frames dirs with a burn still queued (manifest extracted, burn not
  // yet run): _mapStartCapture deletes stale dirs but must never delete
  // one of these — the queued burn reads its snapshots.
  final Set<String> _pendingMapDirs = {};
  static const int _mapCapBytes = 100 * 1024 * 1024;

  // Place name (issue #47): reverse-geocoded label under the map circle,
  // derived from the live position on every launch — never persisted as a
  // display value (yesterday's place under today's dot would be wrong).
  PlaceNameService? _placeService;
  PlaceNameService get _placeNames =>
      _placeService ??= widget.placeNameService ?? PlaceNameService();
  String? _placeName;

  // Lenses (issue #20): probed from the camera API after init, per facing.
  // Empty until the probe returns — the pills stay hidden meanwhile.
  List<LensOption> _lensesFront = [];
  List<LensOption> _lensesRear = [];

  /// Which camera is full-frame (primary). Drives the lens pills, the
  /// bottom-menu Front/Rear state, and the layout primary (so a resume
  /// re-init keeps it — see DualCameraController.swapPrimary).
  bool _primaryFront = false;

  /// 4K offer: true only when the device probe passes (see _start).
  bool _supports4k = false;

  // Auto-captions (v0.2.0): on-device STT + karaoke burn-in. OFF by
  // default (issue #285; the #139 default was ON) and persisted in
  // CameraSettings: a fresh install records plain video until the
  // user turns captions on. The field starts at the first-run value
  // (false); the settings load in initState applies a stored value,
  // and the camera auto-init awaits that load, so a stored value
  // lands before any recording can start. Caption processing state
  // lives in a system notification (v0.5.3), never as in-app text:
  // there is no _captionStatus anymore.
  bool _captions = false;
  String? _captionedFile;
  // Issue #49 (N-G): the map-only burn's output. The map-only pass must
  // not take the caption label, so it gets its own twin fields: Delete
  // removes it with the original (same as the captioned twin), and the
  // debug panel shows it under its own label.
  String? _mapBurnedFile;
  String? _mapBurnedSourceFile;
  final CaptionPipeline _captionPipeline = CaptionPipeline();
  late final ModelManager _modelManager = widget.modelManager ?? ModelManager();
  Future<WhisperModelFiles>? _modelFuture;
  String? _modelError;
  // Burndiag (F1): true once the model has loaded fine in this session.
  // The initState restore below can fire either before that (a stale
  // file is restored, then the success path below wipes it) or after it
  // (the restore must skip). The flag alone covers only the second
  // ordering; the success-path null below covers only the first — both
  // are needed. Never reset: _modelFuture is cached once loaded, and a
  // failed load leaves it false for the retry.
  bool _modelLoaded = false;
  // Issue #56: injectable so a widget test can force the twin delete to
  // throw; defaults to the real File.delete.
  late final Future<void> Function(File file) _deleteFile = widget.deleteFile ??
      (File file) async {
        await file.delete();
      };
  // Issue #50 (F2 fix): injectable so a widget test can complete a
  // caption job and produce the twin; defaults to the real FFI one.
  late final Transcriber _transcriber = widget.transcriber ?? Transcriber();
  // Generation counter for foreground caption jobs (v0.5.3): every stop
  // request bumps it; a job whose captured generation is stale aborts at
  // the next stage boundary, and jobs queued behind it are dropped. A new
  // recording captures the current generation, so a stop never cancels a
  // later clip.
  int _captionGeneration = 0;
  // One notification center shared by both notifiers (v0.5.3): a single
  // plugin instance and a single `initialize` call, so the two Stop actions
  // cannot steal each other's taps. Lazily created so tests that inject
  // fakes never touch the plugin.
  NotificationCenter? _notificationCenter;
  NotificationCenter get _center =>
      _notificationCenter ??= NotificationCenter();
  // Model-download progress lives in a system notification (v0.5.2), never
  // as a banner on the camera screen. Lazily created so tests that inject a
  // fake never touch the plugin.
  ModelDownloadNotifier? _modelDownloadNotifier;
  ModelDownloadNotifier get _notifier {
    final notifier = _modelDownloadNotifier ??= widget.modelDownloadNotifier ??
        SystemModelDownloadNotifier(center: _center);
    notifier.onStop = () => _modelManager.cancel();
    return notifier;
  }

  // Caption-processing progress lives in a system notification (v0.5.3),
  // never as in-app status text. Same lazy pattern as the download
  // notifier.
  CaptionJobNotifier? _captionJobNotifier;
  CaptionJobNotifier get _captionNotifier {
    final notifier = _captionJobNotifier ??=
        widget.captionJobNotifier ?? SystemCaptionJobNotifier(center: _center);
    notifier.onStop = _stopCaptionJob;
    return notifier;
  }

  // Caption language (v0.5.1): Auto by default; a picked language is
  // forced on the recognizer and persisted across sessions. Auto can
  // misdetect very short utterances (v0.5.0 phone defect: «Привет» came
  // back as English "THERE YET."), so the user can pin the language.
  late final CaptionLanguageStore _languageStore =
      widget.captionLanguageStore ?? CaptionLanguageStore();
  CaptionLanguage _captionLanguage = CaptionLanguage.auto;

  // Last failure errors (burndiag): the model-download and caption/map-
  // burn errors used to live in-memory only (_modelError / _error) and
  // were lost on restart, so the next phone failure was undiagnosable.
  // The store persists them to disk; initState restores them into the
  // same slots, so Settings shows the last failure after a restart.
  // Same injectable-seam pattern as _languageStore above.
  late final LastFailureStore _lastFailureStore =
      widget.lastFailureStore ?? LastFailureStore();

  // In-app review prompt (issue #37): requested at qualifying success
  // moments (see _maybeRequestReview); Play's own quota decides
  // whether the dialog shows. The facade is the Play call behind an
  // injectable seam so widget tests count requests without Play.
  late final ReviewPrompt _reviewPrompt =
      widget.reviewPrompt ?? InAppReviewPrompt();

  // Play in-app update (lever 63): flexible flow only, checked once
  // per cold start after camera auto-init (see _maybePromptUpdate).
  // The facade is the Play call behind an injectable seam; the store
  // carries the prompt throttle. Both default to the real thing, and
  // the production facade's platform gate runs before any store IO,
  // so iOS and widget-test hosts stay a silent no-op.
  late final UpdatePrompt _updatePrompt =
      widget.updatePrompt ?? PlayUpdatePrompt();
  late final UpdatePromptStore _updatePromptStore =
      widget.updatePromptStore ?? UpdatePromptStore();
  StreamSubscription<UpdateInstallStatus>? _updateStateSub;
  // Consent prompt deferred by the idle gate (recording/busy when the
  // check resolved): fired from _perform's finally after
  // _firePendingRecord, mirroring _pendingRecord/_pendingResume, so
  // the consent dialog never blocks a queued shutter tap and never
  // appears during a recording.
  bool _pendingUpdatePrompt = false;
  // Restart prompt for a downloaded update, deferred the same way.
  bool _pendingRestartPrompt = false;
  // One consent attempt per cold start, whatever its outcome.
  bool _updatePromptAttempted = false;
  // A downloaded update is waiting to install. Stays set until the
  // restart actually starts, so a failed completeUpdate re-offers on
  // the next resume instead of consuming the prompt.
  bool _updateDownloaded = false;
  // Restart SnackBar shown this session (dismissal re-offers next
  // cold start via the check's DOWNLOADED status, not again now).
  bool _restartPromptShown = false;

  // Live geometry tuning (debug channel) — to dial in the front/back
  // orientation and fix any stretch directly on the device.
  static const MethodChannel _debug = MethodChannel('dual_cameras/debug');
  // Share sheet (issue #14): `shareVideo {path}` fires ACTION_SEND via
  // the native ShareChannel + FileProvider. Separate channel from the
  // dead `caption_jobs` share path — that channel has no native handler.
  static const MethodChannel _shareChannel =
      MethodChannel('dual_cameras_example/share');
  // Last-video thumbnail (issue #50): `videoThumbnail {path, maxWidth,
  // quality, timeMs}` returns one frame as JPEG bytes, extracted
  // natively (Android MediaMetadataRetriever, iOS AVAssetImageGenerator).
  // Own channel, not the share channel: the thumbnail is a read-only
  // frame extraction whose failure is an invisible fallback, while
  // share/delete failures set status — and the widget tests mock the
  // two channels independently. No third-party dep: video_thumbnail
  // 0.5.6 was removed — its android/build.gradle calls jcenter(),
  // gone under this project's AGP 9+ setup, and 0.5.6 is the latest
  // version on pub.dev, so no newer release fixes it.
  static const MethodChannel _thumbnailChannel =
      MethodChannel('dual_cameras_example/thumbnail');
  int _frontOffset = 90; // matches FRONT_ROTATION_OFFSET default
  int _backOffset = -90; // matches BACK_ROTATION_OFFSET default
  double _frontAspect = 0; // 0 = auto (use camera-reported)
  double _backAspect = 0;

  LayoutConfig _layout() => DualLayout.pictureInPicture(
        primary: _primaryFront ? CameraLens.front : CameraLens.back,
        insetScale: 0.32,
        margin: 16,
        circleInset: _circle,
      );

  @override
  void initState() {
    super.initState();
    // Issue #86: keep the sheet's filtered controller state in sync.
    // _onControllerForSheet fires _sheetController only when
    // isRecording / isInitialized / errorMessage changes — stats ticks
    // are swallowed here, so the sheet never rebuilds on them.
    _controller.addListener(_onControllerForSheet);
    _onControllerForSheet();
    final bootstrapFuture = _bootstrap();
    // A caption notification left over from a previous run (the app died
    // mid-captioning) must not linger: no job exists for it anymore.
    unawaited(_captionNotifier.clear());
    _languageStore.load().then((stored) {
      if (mounted) _update(() => _captionLanguage = stored);
    });
    // Burndiag: restore the last persisted failure errors into the same
    // slots the live failures use, so Settings shows them after a
    // restart. Only when the slot is still empty — a live failure in
    // this session wins over the stored one. The Captions-section
    // _modelError display is foreground-captions mode only (the
    // `if (!_usesBackgroundJobs)` block below); Session details always
    // shows both slots.
    _lastFailureStore.load(LastFailureKind.model).then((stored) {
      // F1: never restore a stale error over a model that already
      // loaded fine this session — _modelLoaded is set on success
      // below. (A restore that fired before success is wiped by the
      // success-path null instead.)
      if (stored != null && mounted && _modelError == null && !_modelLoaded) {
        _update(() => _modelError = stored);
      }
    });
    _lastFailureStore.load(LastFailureKind.caption).then((stored) {
      if (stored != null && mounted && _error == null) {
        _update(() => _error = stored);
      }
    });
    final settingsFuture = _settingsStore.load().then((stored) {
      if (mounted) {
        // The load is async and unguarded: if the user already enabled
        // location (chip or Settings switch) before it resolved,
        // _ensureMapLocation may have set
        // locationPermissionRequested=true in memory and saved it — a
        // stale stored snapshot must not overwrite that back to false,
        // or the next enable tap would re-prompt. The flag is
        // monotonic (nothing ever clears it), so OR-merge it.
        _update(() {
          _settings = stored.copyWith(
            locationPermissionRequested:
                _settings.locationPermissionRequested ||
                    stored.locationPermissionRequested,
          );
          // Issue #139: captions follow the stored setting (the
          // merged settings carry stored.captionsEnabled — the
          // OR-merge above touches only the location flag).
          _captions = _settings.captionsEnabled;
        });
      }
    });
    if (_usesBackgroundJobs) {
      _startJobPolling();
    } else {
      _prepareModel();
    }
    // The lifecycle observer is registered ALWAYS (issue #13): the resume
    // re-init below must run in the default foreground-captions build too —
    // previously it was only registered with background caption jobs, so in
    // Den's build it was not even registered.
    WidgetsBinding.instance.addObserver(this);
    // Issue #46: auto-initialize the camera on open — the first frame is
    // the trigger; _autoStart waits for the probe + settings first.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Lever 63: the update check chains off camera auto-init — the
      // permission request and camera open always win, and the prompt
      // can only appear over a settled (or failed) camera screen.
      // Fire-and-forget; main() and startup are never blocked.
      unawaited(_autoStart(settingsFuture, bootstrapFuture)
          .then((_) => _maybePromptUpdate()));
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        // Real backgrounding: arm the resume re-init and stop job polling.
        _wasBackgrounded = true;
        _jobPoll?.cancel();
        _jobPoll = null;
        break;
      case AppLifecycleState.resumed:
        if (_usesBackgroundJobs) {
          _startJobPolling();
        }
        // Issue #294: returning from the system app settings after
        // enabling location there (the chip sends the user there when
        // the permission was denied before) — pick the grant up
        // silently. The silent form only checks the status; it never
        // prompts from here.
        if (_settings.mapVisible &&
            !_locationGranted &&
            _settings.locationPermissionRequested) {
          unawaited(_ensureMapLocation(askIfNeverRequested: false));
        }
        if (_wasBackgrounded) {
          _wasBackgrounded = false;
          // Lever 63: resume completes deferred update work only — a
          // downloaded update's restart prompt (including one whose
          // completeUpdate failed) or a consent prompt deferred by
          // the idle gate. It never initiates a fresh consent check;
          // that happens once per cold start.
          if (_updateDownloaded && !_restartPromptShown) {
            _pendingRestartPrompt = true;
          }
          _firePendingUpdatePrompt();
          if (_controller.value.isInitialized) {
            unawaited(_resumeCamera());
          } else if (_caps?.isSupported == true && !_busy) {
            // Lever 44: never opened (e.g. permission granted in device
            // settings while backgrounded) — open now instead of leaving
            // the empty preview until a manual tap.
            unawaited(_start());
          }
        }
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        // No backgrounding: no resume re-init. Job polling still stops,
        // as before — it restarts on `resumed`.
        _jobPoll?.cancel();
        _jobPoll = null;
        break;
    }
  }

  /// Bring the camera session back after a real backgrounding (issue #13).
  /// The OS tears the native session down on background; on resume the
  /// preview would otherwise stay frozen on the stale texture forever.
  /// Runs through the existing `_guard` / `_cameraCommand` 20s watchdog.
  /// No-op when the camera was never opened.
  Future<void> _resumeCamera() {
    if (_busy) {
      // The resume landed while a camera command was in flight (issue
      // #18): _guard would drop it silently and _wasBackgrounded is
      // already cleared, so queue it instead — _perform's finally fires
      // it once the lock frees. Mirrors the _pendingRecord shutter queue.
      _pendingResume = true;
      return Future<void>.value();
    }
    return _guard(() async {
      if (!_controller.value.isInitialized) return;
      final wasRecording = _controller.value.isRecording;
      final restored = await _cameraCommand(() => _controller.reinitialize());
      if (!mounted) return;
      if (!restored) {
        _update(() {
          _status = 'Camera could not resume. Tap Open camera to retry.';
          _error = _controller.value.errorMessage;
        });
        return;
      }
      // The torn-down session took every tuning value with it.
      await _reapplyTuning();
      if (!mounted) return;
      if (wasRecording) {
        _update(() => _status =
            'Camera resumed — the recording was interrupted when the app was backgrounded.');
      }
    }, 'Resume camera');
  }

  /// Re-apply the EV / filter / debug tuning after a resume re-init: the
  /// native session (and with it every tuning value) was torn down on
  /// background. Raw channel calls, not the slider setters — no state churn.
  Future<void> _reapplyTuning() async {
    if (_evSupported) {
      await _cameraCommand(() => _controller.setExposureCompensation(_ev));
    }
    await _cameraCommand(() => _controller.setFilter(_settings.filter));
    await _cameraCommand(() => _debug.invokeMethod<void>(
        'setRotationOffset', {'front': true, 'offset': _frontOffset}));
    await _cameraCommand(() => _debug.invokeMethod<void>(
        'setRotationOffset', {'front': false, 'offset': _backOffset}));
    await _cameraCommand(() => _debug.invokeMethod<void>(
        'setAspectOverride', {'front': true, 'aspect': _frontAspect}));
    await _cameraCommand(() => _debug.invokeMethod<void>(
        'setAspectOverride', {'front': false, 'aspect': _backAspect}));
    await _cameraCommand(() => _debug
        .invokeMethod<void>('setMirrorFront', {'on': _settings.mirrorFront}));
    // The stored lens, best effort: a lens the API no longer offers must
    // not break the resume — the pills simply show the main lens.
    try {
      await _applyStoredLens();
    } catch (_) {
      // Best effort only.
    }
  }

  /// Apply the stored lens for the primary camera when the API still
  /// offers it. No-op when nothing was stored or the ratio is not offered.
  Future<void> _applyStoredLens() async {
    final stored = _primaryFront ? _settings.frontLens : _settings.rearLens;
    if (stored == null) return;
    final offered = _primaryFront ? _lensesFront : _lensesRear;
    if (!offered.any((lens) => lens.ratio == stored)) return;
    await _cameraCommand(() => _controller.setLens(_primaryFront, stored));
  }

  void _startJobPolling() {
    _jobPoll?.cancel();
    _refreshJobs();
    _jobPoll =
        Timer.periodic(const Duration(seconds: 1), (_) => _refreshJobs());
  }

  /// Load the job list, sharing one in-flight load between the poll
  /// and fresh-list callers. Returns the loaded jobs, or null when
  /// the load failed (or the screen is gone) — callers that must not
  /// act on a stale list (the stale-dir sweep) skip on null.
  Future<List<CaptionJob>?> _refreshJobs() {
    if (!mounted) return Future<List<CaptionJob>?>.value(null);
    return _jobsRefresh ??= _loadJobs().whenComplete(() {
      _jobsRefresh = null;
    });
  }

  Future<List<CaptionJob>?> _loadJobs() async {
    try {
      final jobs = await _jobs.list();
      final enabled = await _jobs.notificationsEnabled();
      // In-app review prompt (issue #139): the background variant's
      // qualifying success moment is the caption burn finishing, not
      // the save (which only queued the job). Diff against the
      // previously observed list: a job that was active
      // (queued/running/cancelling) last poll and is now
      // burn-succeeded (succeeded with output, speech found) requests
      // once per job id. A job already succeeded at first observation
      // (restored from an earlier session) never prompts, and neither
      // do failed/cancelled/no-speech finishes.
      final previous = {for (final job in _backgroundJobs) job.id: job};
      // SHEET86: publish only when something visible changed. This
      // poll runs every second, and _update bumps _revision, which
      // the open Settings sheet listens to — publishing an unchanged
      // list rebuilt the whole sheet once a second for as long as it
      // stayed open (27 rebuilds in 30 s idle in the vc32 gate).
      // CaptionJob has value equality, so a fresh native list with
      // the same jobs compares equal and is dropped here. The
      // transition side effects below still run on the fresh list;
      // with an unchanged list no transition can fire, and the
      // frames-dir guard re-apply is idempotent.
      if (!listEquals(_backgroundJobs, jobs) ||
          _notificationsEnabled != enabled ||
          _jobLoadError != null) {
        _update(() {
          _backgroundJobs = jobs;
          _notificationsEnabled = enabled;
          _jobLoadError = null;
        });
      }
      if (!mounted) return jobs;
      for (final job in jobs) {
        final wasActive = previous[job.id]?.active ?? false;
        if (wasActive &&
            job.ready &&
            !job.noSpeech &&
            _reviewPromptedJobIds.add(job.id)) {
          unawaited(_maybeRequestReview());
        }
        // Issue #49 flip fix: a burn success's gallery twin is the
        // burned output — point the in-app twin fields at it so the
        // last-video player and Delete use the burned copy, exactly
        // like the foreground burn does (_captionVideo sets them
        // from Gal.putVideo). A no-speech finish completes with the
        // original as its output (nothing burned), so it must not
        // take the twin label. The transition guard matches the
        // review prompt above, so a job already succeeded at first
        // observation (restored session) never re-points.
        if (wasActive &&
            job.ready &&
            !job.noSpeech &&
            job.output != null &&
            job.output != job.mp4) {
          _update(() {
            if (job.mapOnly) {
              _mapBurnedFile = job.output;
              _mapBurnedSourceFile = job.mp4.isEmpty ? null : job.mp4;
            } else {
              _captionedFile = job.output;
              _captionSourceFile = job.mp4.isEmpty ? null : job.mp4;
            }
          });
        }
        // Issue #139 flip, fix round (Stage 4 Finding 1a): only a
        // SUCCEEDED job releases its frames-dir guard — the
        // runner/worker deleted the dir when the success was
        // recorded. A failed/cancelled job stays retryable and its
        // retry re-runs the persisted manifest, so its frames must
        // survive the next take's stale sweep; dropping the guard
        // for every terminal job let the sweep delete them and the
        // retry then burned fallback discs and reported success.
        // Foreground parity does not hold here: the foreground
        // path has no persisted-manifest retry, so its frames are
        // dead once its burn settles. Non-succeeded jobs re-enter
        // the guard set so it stays accurate across restarts.
        if (job.mapFramesDir != null) {
          if (job.state == 'succeeded') {
            _pendingMapDirs.remove(job.mapFramesDir);
          } else {
            _pendingMapDirs.add(job.mapFramesDir!);
          }
        }
      }
      return jobs;
    } catch (_) {
      // Same SHEET86 guard as the success path: a load that keeps
      // failing every second must not rebuild the sheet every second
      // with the same error string.
      const message = 'Could not load caption jobs. Reopen Captions to retry.';
      if (_jobLoadError != message) {
        _update(() => _jobLoadError = message);
      }
      return null;
    }
  }

  /// Request POST_NOTIFICATIONS once per session on the background
  /// path (Stage 4 Finding 5). The toggle-on path requests too, but
  /// a job can also be enqueued in a session where the toggle was
  /// never touched (a stored captions-on from an earlier install),
  /// so the first enqueue requests as well — the pre-flip
  /// foreground notifier requested at first use, and the background
  /// path mirrors that. A denial (or a request failure) never
  /// blocks a job: jobs still run and the in-app cards still show
  /// progress; only the toggle-on path surfaces the error.
  Future<void> _ensureBackgroundNotificationPermission(
      {bool surfaceError = false}) async {
    if (!_usesBackgroundJobs || _notificationPermissionRequested) return;
    _notificationPermissionRequested = true;
    try {
      await Permission.notification.request();
    } catch (_) {
      if (surfaceError) {
        _update(() => _jobError =
            'Could not request notifications. Enable them in Android settings.');
      }
    }
    await _refreshJobs();
  }

  Future<void> _toggleCaptions(bool value) async {
    _update(() => _captions = value);
    // Issue #139: persist the choice so it survives restarts.
    _updateSettings(_settings.copyWith(captionsEnabled: value));
    if (value && _usesBackgroundJobs) {
      await _ensureBackgroundNotificationPermission(surfaceError: true);
    }
  }

  /// Pick the caption language. Applies to the next recording immediately
  /// and is saved for later sessions; a job already queued keeps the
  /// language it was enqueued with.
  void _setCaptionLanguage(CaptionLanguage value) {
    if (value == _captionLanguage) return;
    _update(() => _captionLanguage = value);
    // Best effort: a failed save only means the next session starts on
    // Auto again (see CaptionLanguageStore).
    unawaited(_languageStore.save(value));
  }

  Future<void> _jobAction(String id, Future<void> Function() action) async {
    if (!_pendingJobActions.add(id)) return;
    _update(() {});
    try {
      await action();
      _update(() => _jobError = null);
      await _refreshJobs();
    } catch (_) {
      _update(() =>
          _jobError = 'Could not complete that action. Please try again.');
    } finally {
      _pendingJobActions.remove(id);
      _update(() {});
    }
  }

  List<Widget> _backgroundJobCards() => [
        const Text('Android keeps captions running when you leave StoryCam. '
            'Notifications show progress and Stop, then Open and Share when ready. '
            'The speech model downloads on first use (about 160 MB). Originals are kept.'),
        if (!_notificationsEnabled) ...[
          const SizedBox(height: 12),
          const Text(
              'Notifications are off. Jobs still run, but Android hides their notifications. '
              'You can track progress, Stop, Open and Share here.'),
          TextButton(
              onPressed: openAppSettings,
              child: const Text('Enable notifications in settings')),
        ],
        if (_visibleJobError != null) Text(_visibleJobError!),
        if (_backgroundJobs.isEmpty)
          const Padding(
              padding: EdgeInsets.only(top: 16),
              child: Text(
                  'No caption jobs yet. Turn on auto-captions and record a video.')),
        for (final job in _backgroundJobs)
          Card(
              child: Padding(
            padding: const EdgeInsets.all(12),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Semantics(liveRegion: job.active, child: Text(job.label)),
              if (job.active) ...[
                const SizedBox(height: 8),
                LinearProgressIndicator(
                    value: job.progress / 100,
                    semanticsValue: '${job.progress}%'),
              ],
              if (job.error != null && job.state == 'failed') Text(job.error!),
              Wrap(spacing: 8, children: [
                if (job.canStop)
                  TextButton(
                      onPressed: _pendingJobActions.contains(job.id)
                          ? null
                          : () =>
                              _jobAction(job.id, () => _jobs.cancel(job.id)),
                      child: const Text('Stop')),
                if (job.ready) ...[
                  TextButton(
                      onPressed: () =>
                          _jobAction(job.id, () => _jobs.open(job.id)),
                      child: const Text('Open')),
                  TextButton(
                      onPressed: () =>
                          _jobAction(job.id, () => _jobs.share(job.id)),
                      child: const Text('Share')),
                ],
                if (job.state == 'failed' || job.state == 'cancelled')
                  TextButton(
                      onPressed: _pendingJobActions.contains(job.id)
                          ? null
                          : () => _jobAction(job.id, () async {
                                await _jobs.retry(job.id);
                              }),
                      child: const Text('Retry')),
              ]),
            ]),
          )),
      ];

  // Startup and post-recording captions share one future: never download the
  // same model twice. This task is independent of the camera action lock.
  Future<WhisperModelFiles> _ensureModel() => _modelFuture ??= _loadModel();

  void _prepareModel() {
    _ensureModel()
        .then<void>((_) {}, onError: (Object error, StackTrace stack) {});
  }

  Future<WhisperModelFiles> _loadModel() async {
    _update(() => _modelError = null);
    // Whole-percent throttle for the notification, as the banner used to do
    // for repaints. A cached model reports 0 then 1 with nothing between,
    // so no notification ever appears for it.
    double? lastReported;
    // N1: `model_ready.cached` comes from this progress stream, not from
    // the ModelManager API — any value strictly between 0 and 1 means
    // bytes were actually downloaded.
    bool sawIntermediate = false;
    try {
      final model = await _modelManager.ensureModel(onProgress: (progress) {
        final value = progress.clamp(0.0, 1.0).toDouble();
        if (value > 0 && value < 1) sawIntermediate = true;
        if (lastReported == null ||
            (value * 100).floor() != (lastReported! * 100).floor()) {
          lastReported = value;
          if (value > 0 && value < 1) {
            unawaited(_notifier.showProgress(value));
          }
        }
      });
      unawaited(_notifier.showReady());
      Analytics.modelReady(cached: !sawIntermediate);
      // The model is fine now: drop any failure stored by an earlier run.
      // F1: also wipe the in-memory slot — a restore that already fired
      // (it runs concurrently with this load) would otherwise leave a
      // phantom "Caption model download failed" in Settings all session.
      // The flag above stops a restore that fires after this point.
      _modelLoaded = true;
      _update(() => _modelError = null);
      unawaited(_lastFailureStore.clear(LastFailureKind.model));
      return model;
    } catch (e) {
      _modelFuture =
          null; // Allow an explicit retry or a later caption attempt.
      if (_modelManager.isCancelled) {
        // The user stopped the download: no failure UI, just the retry in
        // the Captions sheet. The message is self-contained (the sheet
        // shows it as-is).
        _update(() =>
            _modelError = 'Download stopped — tap Retry to start it again.');
        unawaited(_notifier.showStopped());
      } else {
        final message = 'Caption model download failed: $e';
        _update(() => _modelError = message);
        // Burndiag: persist the failure so it survives a restart. A
        // user-initiated stop is NOT a failure and is never persisted
        // (the cancelled branch above).
        unawaited(_lastFailureStore.save(LastFailureKind.model, message));
        unawaited(_notifier.showFailed('$e'));
      }
      Analytics.modelDownloadFailed(
        reason: _modelFailureReason(e),
        httpStatus: _modelManager.isCancelled
            ? null
            : (e is ModelDownloadException ? e.httpStatus : null),
      );
      rethrow;
    }
  }

  /// Map a model failure to a short analytics reason code (N2): the
  /// typed failure class from `model_manager.dart` (issue #153) —
  /// `stopped` / `storage` / `server` / `verification` / `download`.
  /// Never the raw message — it could carry paths or file names.
  String _modelFailureReason(Object e) {
    if (_modelManager.isCancelled) return 'stopped';
    if (e is ModelDownloadException) return e.reasonCode;
    return 'download';
  }

  Future<void> _bootstrap() async {
    try {
      final caps = await DualCameraController.probeSupport();
      _update(() {
        _caps = caps;
        _status = caps.isSupported
            ? 'Two perspectives. One story.'
            : 'Dual camera is unavailable on this device (${caps.reason?.name ?? 'unknown'}).';
      });
    } catch (e) {
      _update(() {
        _error = '$e';
        _status = 'Could not check camera support. Retry in settings.';
      });
    }
  }

  /// Auto-initialize the camera on app open (issue #46): the camera used
  /// to open only from the 'Open camera' tap, so first open showed an
  /// empty preview with no lens pills or filter slider. Fires post-frame,
  /// only after the capability probe resolved and settings loaded — so
  /// `_start` uses the stored video quality, not the default. Never fires
  /// while `_busy` is held (`_guard` would drop it silently), on an
  /// unsupported device, or when the screen is already gone; the
  /// 'Open camera' button stays as the retry for those cases.
  Future<void> _autoStart(
      Future<void> settingsLoaded, Future<void> probed) async {
    await settingsLoaded;
    await probed;
    if (!mounted || _busy || _controller.value.isInitialized) return;
    if (_caps?.isSupported != true) return;
    await _start();
  }

  Future<T> _cameraCommand<T>(Future<T> Function() action) {
    // Watchdog: bound every platform call so a hung one surfaces as an
    // error instead of leaving `_busy` true forever. The raw call keeps
    // running underneath (platform calls cannot be cancelled); only the
    // wait is bounded, and disposal waits on this bounded future too.
    final future = action().timeout(_cameraTimeout, onTimeout: () {
      throw TimeoutException('Camera command timed out', _cameraTimeout);
    });
    // Disposal can await this completion without inheriting the command's error;
    // the original future is still awaited and reported by its caller.
    _cameraOperation =
        future.then<void>((_) {}, onError: (Object error, StackTrace stack) {});
    return future;
  }

  Future<void> _start() => _guard(() async {
        // Check status first (issue #46): a permanently-denied user must
        // not be re-prompted on every cold start — point at settings
        // instead. Otherwise request once; the prompt shows only for a
        // permission that is not granted yet.
        var cameraStatus = await Permission.camera.status;
        var micStatus = await Permission.microphone.status;
        if (!mounted) return;
        if (!cameraStatus.isGranted || !micStatus.isGranted) {
          if (cameraStatus.isPermanentlyDenied ||
              micStatus.isPermanentlyDenied) {
            _update(() {
              _permissionPermanentlyDenied = true;
              _status =
                  'Camera and microphone access required. Tap Open camera to allow access in device settings.';
            });
            return;
          }
          final granted =
              await [Permission.camera, Permission.microphone].request();
          if (!mounted) return;
          cameraStatus = granted[Permission.camera] ?? cameraStatus;
          micStatus = granted[Permission.microphone] ?? micStatus;
        }
        if (!cameraStatus.isGranted || !micStatus.isGranted) {
          // A denial can turn permanent in the request itself (second
          // denial): route the next tap to settings, same as above.
          final permanent = cameraStatus.isPermanentlyDenied ||
              micStatus.isPermanentlyDenied;
          _update(() {
            _permissionPermanentlyDenied = permanent;
            _status = permanent
                ? 'Camera and microphone access required. Tap Open camera to allow access in device settings.'
                : 'Camera and microphone access required. Tap Open camera to try again.';
          });
          return;
        }
        _permissionPermanentlyDenied = false;
        await _cameraCommand(() => _controller.initialize(
            layout: _layout(), resolution: _settings.videoQuality));
        if (!mounted) return;
        final range =
            await _cameraCommand(_controller.getExposureCompensationRange);
        _update(() {
          _status = 'Ready to tell your story';
          _evSupported = range.minEv < range.maxEv && range.stepEv > 0;
          if (_evSupported) {
            _evMin = range.minEv;
            _evMax = range.maxEv;
            _evStep = range.stepEv;
            _ev = 0.0;
          }
        });
        // Issue #20: probe the lenses + 4K support, re-apply the stored
        // filter/lens, and start the map — all best effort, none of it may
        // fail the camera open. Issue #294: camera open only CHECKS the
        // location permission silently (streams start if it is already
        // granted) — the system ask fires at the moment of enabling
        // (chip tap / Settings switch), never stacked onto camera open
        // on a fresh install before the user expressed any intent.
        await _loadLensesAndQuality();
        await _ensureMapLocation(askIfNeverRequested: false);
      }, 'Open camera');

  void _setEv(double value) {
    _update(() => _ev = value);
    _pendingEv = value;
    _flushTuning();
  }

  void _queueAspect(bool front, double value) {
    _update(() => front ? _frontAspect = value : _backAspect = value);
    _pendingAspects[front] = value;
    _flushTuning();
  }

  // Live slider updates are serialized with capture commands and coalesced:
  // while one value is in flight, only the latest requested value is retained.
  void _flushTuning() {
    if (_busy || !mounted) return;
    final ev = _pendingEv;
    if (ev != null) {
      _pendingEv = null;
      _guard(
          () => _cameraCommand(() => _controller.setExposureCompensation(ev)),
          'Exposure');
    } else if (_pendingAspects.isNotEmpty) {
      final front = _pendingAspects.keys.first;
      final value = _pendingAspects.remove(front)!;
      _guard(() => _setAspect(front, value), 'Aspect');
    }
  }

  String _evLabel(double v) => '${v >= 0 ? '+' : ''}${v.toStringAsFixed(1)} EV';

  /// Save a settings change (state + file, best effort on the file).
  void _updateSettings(CameraSettings next) {
    _update(() => _settings = next);
    unawaited(_settingsStore.save(next));
  }

  Future<void> _setFilter(VideoFilter f) => _guard(() async {
        await _cameraCommand(() => _controller.setFilter(f));
        _updateSettings(_settings.copyWith(filter: f));
      }, 'Filter updated');

  /// Probe the lenses for both facings + 4K support, then re-apply the
  /// stored filter and lens. Best effort throughout: a failed probe only
  /// hides the pills / the 4K row, never the camera.
  Future<void> _loadLensesAndQuality() async {
    try {
      final front = await _cameraCommand(() => _controller.getLenses(true));
      final rear = await _cameraCommand(() => _controller.getLenses(false));
      if (!mounted) return;
      _update(() {
        _lensesFront = front;
        _lensesRear = rear;
      });
    } catch (_) {
      // No lenses — the pills stay hidden.
    }
    try {
      final supports4k = await _cameraCommand(_controller.supports4k);
      if (mounted) _update(() => _supports4k = supports4k);
    } catch (_) {
      // 4K stays unoffered.
    }
    try {
      await _cameraCommand(() => _controller.setFilter(_settings.filter));
      await _applyStoredLens();
    } catch (_) {
      // Stored tuning is best effort on open.
    }
  }

  /// Switch to the lens at [ratio] on the primary camera. The switch needs
  /// no rebind (zoom-ratio switch), so the pills stay enabled while
  /// recording — and while busy, too: a tap that lands mid-command queues
  /// (issue #48, Path B) instead of vanishing silently, mirroring the
  /// _pendingRecord shutter queue. The _busy lock only covers the
  /// in-flight command itself.
  Future<void> _setLens(double ratio) {
    if (!mounted) return Future<void>.value();
    if (_busy) {
      _pendingLens = ratio;
      _statusBeforeLensWait ??= _status;
      _update(() => _status = 'Please wait…');
      return Future<void>.value();
    }
    return _guard(() async {
      await _cameraCommand(() => _controller.setLens(_primaryFront, ratio));
      _updateSettings(_primaryFront
          ? _settings.copyWith(frontLens: ratio)
          : _settings.copyWith(rearLens: ratio));
    }, 'Lens switch');
  }

  /// Switch the recording resolution. Resolution is fixed at initialize,
  /// so a live camera re-inits (not while recording — the row is disabled
  /// then); a camera that was never opened just stores the choice.
  Future<void> _setVideoQuality(DualResolution quality) => _guard(() async {
        if (quality == _settings.videoQuality) return;
        _updateSettings(_settings.copyWith(videoQuality: quality));
        if (!_controller.value.isInitialized || _controller.value.isRecording) {
          return;
        }
        final restored = await _cameraCommand(
            () => _controller.reinitialize(resolution: quality));
        if (!mounted) return;
        if (!restored) {
          _update(() => _status =
              'Camera could not restart at the new quality. Tap Open camera to retry.');
          return;
        }
        await _reapplyTuning();
      }, 'Video quality');

  /// Flip which feed is full-frame, live, and re-apply the stored lens for
  /// the newly primary camera.
  Future<void> _swapPrimary() => _guard(() async {
        await _cameraCommand(_controller.swapPrimary);
        _update(() => _primaryFront = !_primaryFront);
        try {
          await _applyStoredLens();
        } catch (_) {
          // Stored lens is best effort on swap.
        }
      }, 'Swap cameras');

  /// Start the map location streams when the circle is on and the
  /// permission allows it. The permission is requested at most once per
  /// install (remembered in settings); a denial shows the map-off
  /// placeholder and never re-prompts — the chip / Settings dialog
  /// point at the system settings.
  ///
  /// Issue #294: [askIfNeverRequested] is true only at the moment of
  /// enabling (the chip tap via [_enableLocation], or the Settings
  /// switch). Camera open and the resume hook pass false: they only
  /// check the status silently — streams start when the permission is
  /// already granted, and a never-asked install sees no dialog until
  /// the user taps to turn location on.
  Future<void> _ensureMapLocation({bool askIfNeverRequested = true}) async {
    if (!_settings.mapVisible) return;
    if (_locationGranted) {
      _location.start();
      _subscribeMapStreams();
      return;
    }
    bool granted;
    if (_settings.locationPermissionRequested || !askIfNeverRequested) {
      granted = await _location.isGranted();
    } else {
      granted = await _location.ensurePermission();
      _updateSettings(_settings.copyWith(locationPermissionRequested: true));
      if (!mounted) return;
    }
    if (!granted) return;
    _update(() => _locationGranted = true);
    _location.start();
    _subscribeMapStreams();
  }

  /// Issue #294: the record-screen location control's state, derived
  /// from the one persisted switch plus the live permission state.
  LocationChipState get _locationChipState {
    if (!_settings.mapVisible) return LocationChipState.off;
    if (_locationGranted) return LocationChipState.on;
    return LocationChipState.needsPermission;
  }

  /// Issue #294: one tap on the record-screen location control (the
  /// chip, or the map-off placeholder in the map slot — same action).
  /// On → turn the feature off. Off / needs-permission → enable it:
  /// [_enableLocation] writes the same single switch the Settings
  /// sheet writes, so the two doors can never disagree.
  void _onLocationChipTap() {
    if (_busy || _controller.value.isRecording) return;
    if (_locationChipState == LocationChipState.on) {
      _updateSettings(_settings.copyWith(mapVisible: false));
      // Issue #49: track sample on every map toggle (the Settings
      // switch does the same).
      _mapRecordToggle(false);
      _stopMapLocation();
      return;
    }
    unawaited(_enableLocation());
  }

  /// Issue #294: enable the place & map feature from the record
  /// screen. The system permission is asked at the moment of enabling
  /// when it was never requested ([_ensureMapLocation]); a permission
  /// denied earlier cannot be re-asked (the dialog will not show), so
  /// the tap goes to the system app settings, where the switch
  /// actually exists — and the resume hook below picks the grant up
  /// when the user comes back.
  Future<void> _enableLocation() async {
    if (!_settings.mapVisible) {
      _updateSettings(_settings.copyWith(mapVisible: true));
      _mapRecordToggle(true);
    }
    if (_locationGranted) {
      _location.start();
      _subscribeMapStreams();
      return;
    }
    if (_settings.locationPermissionRequested) {
      if (await _location.isGranted()) {
        if (!mounted) return;
        _update(() => _locationGranted = true);
        _location.start();
        _subscribeMapStreams();
      } else {
        await openAppSettings();
      }
      return;
    }
    await _ensureMapLocation();
  }

  void _subscribeMapStreams() {
    _positionSub ??= _location.positions.listen((p) {
      if (mounted) _update(() => _position = p);
      unawaited(_lookupPlaceName(p));
    });
    _headingSub ??= _location.headings.listen((h) {
      if (!mounted) return;
      // Compass events fire rapidly; repaint only on a real turn.
      if ((h - _heading).abs() >= 2) _update(() => _heading = h);
    });
  }

  /// Reverse-geocode the current position for the place pill (issue #47,
  /// D6/D7). The service gates on the 100 m move and the 1.1 s floor; the
  /// accuracy gate lives here: a fix worse than 50 m is skipped, so GPS
  /// jitter cannot random-walk the app past the move gate while standing
  /// still. Fire-and-forget — a failed lookup clears the label (a missing
  /// label is honest; a wrong place name is not).
  Future<void> _lookupPlaceName(LatLng position) async {
    // Hermetic widget tests run no network (the same rule as showTiles):
    // the default service never looks up under `flutter test`. A service
    // injected by a test (MockClient-backed) still runs, so the wiring
    // from fix to pill stays covered.
    if (widget.placeNameService == null &&
        Platform.environment['FLUTTER_TEST'] == 'true') {
      return;
    }
    final accuracy = _location.lastAccuracyMeters;
    if (accuracy != null && accuracy > 50) return;
    final label = await _placeNames.lookup(position);
    if (!mounted) return;
    if (label != _placeName) _update(() => _placeName = label);
  }

  /// Stop the map streams (the user hid the circle). The permission
  /// decision stays remembered; re-enabling the circle restarts them.
  void _stopMapLocation() {
    unawaited(_positionSub?.cancel());
    unawaited(_headingSub?.cancel());
    _positionSub = null;
    _headingSub = null;
    _location.stop();
  }

  /// Recorded frame width in px (portrait short side), from the resolution
  /// setting. Burn diameter is 315 px at 1080p (design §4), scaled linearly.
  int get _mapVideoWidth => switch (_settings.videoQuality) {
        DualResolution.sd480 => 480,
        DualResolution.hd720 => 720,
        DualResolution.hd1080 => 1080,
        DualResolution.ultraHd2160 => 2160,
      };

  /// pixelRatio so toImage() renders at burn diameter: MapCircle is 120
  /// logical px across; 315 px at 1080p, 630 px at 4K.
  double get _mapPixelRatio => (_mapVideoWidth * 315 / 1080) / 120;

  /// Start the 500 ms snapshot tick (issue #49). takeId is milliseconds
  /// since epoch at the _record / startRecording call (N-A correction —
  /// _start is camera-open, recording starts in _record).
  Future<void> _mapStartCapture() async {
    await _mapStopCapture(); // Defensive: never double-run.
    _mapTakeId = DateTime.now().millisecondsSinceEpoch;
    _mapRecStart = DateTime.now();
    _mapSnapAttempted = 0;
    _mapSnapCaptured = 0;
    _mapSnapFailed = 0;
    _mapSnapBytes = 0;
    _mapSnapMaxBytes = 0;
    _mapCapHit = 0;
    _mapSnapInFlightStart = null;
    _mapSnapMaxMs = 0;
    _mapSnapOverruns = 0;
    _mapFirstSnapStartMs = -1;
    _mapFirstSnapDurMs = -1;
    _mapSnapWidth = 0;
    _mapSnapHeight = 0;
    _mapTrack.clear();
    try {
      final cache = await getTemporaryDirectory();
      // Drop stale snapshot dirs from earlier takes (design: deleted on
      // the next _start) — but never one a job still needs. Two
      // guards (issue #139 flip, fix round Finding 1a): this
      // session's _pendingMapDirs, and the manifest dir of any
      // background job that has not SUCCEEDED — active jobs need
      // their frames for the burn, failed/cancelled jobs need them
      // for Retry (the retry re-runs the persisted manifest), and
      // the job list covers dirs enqueued before an app restart,
      // when the in-memory set is empty. A succeeded job's dir was
      // deleted when its success was recorded; a leftover is stale
      // and swept here.
      // The job list is loaded FRESH here (awaited, sharing any
      // in-flight poll load), never read from the _backgroundJobs
      // cache (Stage 4 Finding 2): after a restart the cache is
      // empty until the first poll lands, and sweeping on it would
      // delete a queued job's frames. When the fresh load fails the
      // sweep is skipped entirely — a stale dir waits for the next
      // take.
      List<CaptionJob>? freshJobs;
      var sweep = true;
      if (_usesBackgroundJobs) {
        freshJobs = await _refreshJobs();
        sweep = freshJobs != null;
      }
      if (sweep) {
        final guardedJobMapDirs = {
          for (final job in freshJobs ?? const <CaptionJob>[])
            if (job.state != 'succeeded' && job.mapFramesDir != null)
              job.mapFramesDir!,
        };
        for (final e in cache.listSync()) {
          if (e is Directory &&
              e.path.contains('map_frames_') &&
              !_pendingMapDirs.contains(e.path) &&
              !guardedJobMapDirs.contains(e.path)) {
            try {
              await e.delete(recursive: true);
            } catch (_) {}
          }
        }
      }
      _mapFramesDir = Directory('${cache.path}/map_frames_$_mapTakeId');
      await _mapFramesDir!.create(recursive: true);
    } catch (e) {
      debugPrint('[MAPBURN] START FAILED takeId=$_mapTakeId error=$e');
      _mapTakeId = null;
      _mapRecStart = null;
      return;
    }
    debugPrint('[MAPBURN] START takeId=$_mapTakeId '
        'videoWidth=$_mapVideoWidth '
        'pixelRatio=${_mapPixelRatio.toStringAsFixed(3)} '
        'dir=${_mapFramesDir!.path}');
    // N-C: immediate snapshot at recording start — the first periodic tick
    // lands at 500 ms, leaving tSec 0–0.5 s with no snapshot otherwise.
    _mapTick();
    _mapCaptureTimer =
        Timer.periodic(const Duration(milliseconds: 500), (_) => _mapTick());
  }

  /// One tick: snapshot the boundary, tracking the in-flight future so
  /// [_mapStopCapture] can flush it before finalizing the manifest.
  /// Single-flight (STORYCAM-1 mitigation, issue #176): a tick that
  /// fires while the previous snapshot is still in flight is SKIPPED
  /// (counted as an overrun, with the in-flight duration logged).
  /// Overlapping toImage() calls stack concurrent GPU blits on the
  /// same boundary; on fragile GLES drivers (Impeller GLES fallback,
  /// old Adreno) that pressure sits on the exact blit path that
  /// SIGSEGV'd in the field. Skipping loses nothing: the burn-in
  /// consumes snapshots at a nominal 2 fps, and a snapshot that is
  /// still running at the next tick already covers that slot.
  /// Every snapshot's duration feeds _mapSnapMaxMs, reported on the
  /// STOP summary line.
  void _mapTick() {
    final now = DateTime.now();
    if (_mapInFlight != null) {
      _mapSnapOverruns++;
      final inFlightMs = _mapSnapInFlightStart == null
          ? -1
          : now.difference(_mapSnapInFlightStart!).inMilliseconds;
      final tMs = _mapRecStart == null
          ? -1
          : now.difference(_mapRecStart!).inMilliseconds;
      debugPrint('[MAPBURN] TICK OVERRUN takeId=$_mapTakeId tMs=$tMs '
          'inFlightMs=$inFlightMs overruns=$_mapSnapOverruns');
      return;
    }
    final start = DateTime.now();
    final f = _mapCaptureSnapshot();
    _mapInFlight = f;
    _mapSnapInFlightStart = start;
    unawaited(f.whenComplete(() {
      if (identical(_mapInFlight, f)) {
        _mapInFlight = null;
        _mapSnapInFlightStart = null;
      }
      final ms = DateTime.now().difference(start).inMilliseconds;
      if (ms > _mapSnapMaxMs) _mapSnapMaxMs = ms;
    }));
  }

  /// One snapshot: boundary → PNG at burn diameter → `map_<tMs>.png`, plus a
  /// track sample. tMs is take-relative (N-C). Never throws; a failure is
  /// counted and logged, never crashes the recording.
  Future<void> _mapCaptureSnapshot() async {
    final takeId = _mapTakeId;
    final dir = _mapFramesDir;
    final start = _mapRecStart;
    if (takeId == null || dir == null || start == null) return;
    final tMs = DateTime.now().difference(start).inMilliseconds;
    // N-D: tick guard — map toggled off unmounts the boundary; skip the
    // capture but record the off-sample so the track still gates the burn.
    final context = _mapBoundaryKey.currentContext;
    if (context == null) {
      _mapTrack.add((tMs: tMs, mapVisible: false, file: null));
      return;
    }
    final boundary = context.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) {
      _mapSnapFailed++;
      return;
    }
    _mapSnapAttempted++;
    final snapStart = DateTime.now();
    try {
      final image = await boundary.toImage(pixelRatio: _mapPixelRatio);
      if (_mapSnapWidth == 0) {
        // Snapshot size logged once per take (issue #302): must be
        // square — the boundary wraps the circle only.
        _mapSnapWidth = image.width;
        _mapSnapHeight = image.height;
        debugPrint('[MAPBURN] SNAPSHOT SIZE takeId=$takeId '
            'width=${image.width} height=${image.height}');
      }
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      if (_mapFirstSnapStartMs < 0) {
        final recordCall = _mapRecordCallAt;
        _mapFirstSnapStartMs = recordCall == null
            ? tMs
            : snapStart.difference(recordCall).inMilliseconds;
        _mapFirstSnapDurMs =
            DateTime.now().difference(snapStart).inMilliseconds;
      }
      if (byteData == null) {
        _mapSnapFailed++;
        return;
      }
      // The take may have stopped while toImage was in flight: the stop
      // already cleared _mapTakeId, so drop the stale snapshot instead of
      // appending it to the next take's track.
      if (takeId != _mapTakeId) {
        debugPrint('[MAPBURN] SNAPSHOT STALE tMs=$tMs takeId=$takeId '
            'current=$_mapTakeId stage=after-bytes');
        return;
      }
      final bytes = byteData.buffer.asUint8List();
      final name = 'map_$tMs.png';
      await File('${dir.path}/$name').writeAsBytes(bytes, flush: true);
      if (takeId != _mapTakeId) {
        debugPrint('[MAPBURN] SNAPSHOT STALE tMs=$tMs takeId=$takeId '
            'current=$_mapTakeId stage=after-write');
        return; // stopped during the write
      }
      _mapSnapCaptured++;
      _mapSnapBytes += bytes.length;
      if (bytes.length > _mapSnapMaxBytes) _mapSnapMaxBytes = bytes.length;
      _mapTrack.add((tMs: tMs, mapVisible: _settings.mapVisible, file: name));
      if (_mapSnapBytes > _mapCapBytes) {
        _mapCapHit++;
        _mapCaptureTimer?.cancel();
        _mapCaptureTimer = null;
        debugPrint('[MAPBURN] CAP HIT takeId=$takeId bytes=$_mapSnapBytes '
            'captured=$_mapSnapCaptured — capture stopped, recording continues');
      }
    } catch (e) {
      _mapSnapFailed++;
      debugPrint('[MAPBURN] SNAPSHOT FAILED tMs=$tMs error=$e');
    }
  }

  /// Record a track sample on a map toggle during a take (N-D companion).
  void _mapRecordToggle(bool visible) {
    final start = _mapRecStart;
    if (_mapTakeId == null || start == null) return;
    _mapTrack.add((
      tMs: DateTime.now().difference(start).inMilliseconds,
      mapVisible: visible,
      file: null,
    ));
  }

  /// Stop the tick, flush the in-flight snapshot (spike lesson: the last
  /// tick's snapshot was still in flight at SUMMARY time), and finalize
  /// the burn manifest. Returns null when no snapshot was captured (map
  /// off the whole take, or capture never started) — the caller then
  /// skips the burn entirely. The frames dir is NOT deleted here: the
  /// queued burn reads it; [_captionVideo] deletes it after a successful
  /// burn, and the next _start deletes stale dirs. Never throws
  /// (issue #87): every filesystem read inside is guarded, so callers —
  /// including _stop()'s catch path — can call it without risking the
  /// save.
  Future<MapBurnManifest?> _mapStopCapture() async {
    _mapCaptureTimer?.cancel();
    _mapCaptureTimer = null;
    final inFlight = _mapInFlight;
    if (inFlight != null) {
      try {
        await inFlight.timeout(const Duration(seconds: 2));
      } catch (_) {
        debugPrint('[MAPBURN] STOP FLUSH TIMEOUT takeId=$_mapTakeId');
      }
      debugPrint('[MAPBURN] STOP FLUSHED takeId=$_mapTakeId '
          'attempted=$_mapSnapAttempted captured=$_mapSnapCaptured '
          'failed=$_mapSnapFailed track=${_mapTrack.length}');
    } else {
      debugPrint('[MAPBURN] STOP NO-INFLIGHT takeId=$_mapTakeId '
          'attempted=$_mapSnapAttempted captured=$_mapSnapCaptured '
          'failed=$_mapSnapFailed track=${_mapTrack.length}');
    }
    final takeId = _mapTakeId;
    final dir = _mapFramesDir;
    final start = _mapRecStart;
    final track = List.of(_mapTrack);
    final durationMs =
        start == null ? 0 : DateTime.now().difference(start).inMilliseconds;
    final attempted = _mapSnapAttempted;
    final failed = _mapSnapFailed;
    final capHit = _mapCapHit;
    final snapMaxMs = _mapSnapMaxMs;
    final overruns = _mapSnapOverruns;
    final firstSnapStartMs = _mapFirstSnapStartMs;
    final firstSnapDurMs = _mapFirstSnapDurMs;
    final snapWidth = _mapSnapWidth;
    final snapHeight = _mapSnapHeight;
    // Re-read the frames dir: a snapshot may have written its file but
    // not yet run its bookkeeping continuation (captured++ + track add)
    // when stop finalizes — the file on disk is the ground truth, and
    // the in-memory track can lag it (in tests the flush timeout is
    // fake-time-driven and fires before the continuation runs; on a
    // slow device the same lag is possible). Merge any on-disk
    // map_<tMs>.png missing from the track, tMs parsed from the name;
    // a snapshot file by definition captured the mounted boundary, so
    // it shows the map.
    var bytes = _mapSnapBytes;
    // Issue #87: the frames-dir re-read must never throw out of
    // _mapStopCapture() — it used to run between stopRecording and
    // Gal.putVideo in _stop(), and any throw there skipped the save
    // entirely ('Could not save video', no file). A filesystem failure
    // here means "manifest from the in-memory track only" (or none,
    // when the track is empty), never "recording lost". A single bad
    // entry is skipped, never fatal to the whole manifest.
    try {
      if (dir != null && dir.existsSync()) {
        final tracked =
            track.where((s) => s.file != null).map((s) => s.file!).toSet();
        for (final e in dir.listSync()) {
          if (e is! File) continue;
          final name = e.path.split('/').last;
          final m = RegExp(r'^map_(\d+)\.png$').firstMatch(name);
          if (m == null || tracked.contains(name)) continue;
          try {
            final tMs = int.parse(m.group(1)!);
            final size = e.lengthSync();
            track.add((
              tMs: tMs,
              mapVisible: true,
              file: name,
            ));
            bytes += size;
          } catch (_) {
            // One unreadable / unparsable frame file: skip it, keep the
            // rest of the manifest (issue #87).
            debugPrint('[MAPBURN] STOP REREAD SKIP takeId=$takeId '
                'file=$name');
          }
        }
      }
    } catch (e) {
      // Frames dir unreadable (existsSync/listSync threw): fall through
      // with the in-memory track only — the STOP line below still prints
      // and the manifest is built from the track, or null when empty.
      debugPrint('[MAPBURN] STOP REREAD FAILED takeId=$takeId error=$e');
    }
    track.sort((a, b) => a.tMs.compareTo(b.tMs));
    final captured = track.where((s) => s.file != null).length;
    _mapTakeId = null;
    _mapRecStart = null;
    _mapFramesDir = null;
    _mapInFlight = null;
    _mapSnapAttempted = 0;
    _mapSnapCaptured = 0;
    _mapSnapFailed = 0;
    _mapSnapBytes = 0;
    _mapSnapMaxBytes = 0;
    _mapCapHit = 0;
    _mapSnapInFlightStart = null;
    _mapSnapMaxMs = 0;
    _mapSnapOverruns = 0;
    _mapFirstSnapStartMs = -1;
    _mapFirstSnapDurMs = -1;
    _mapSnapWidth = 0;
    _mapSnapHeight = 0;
    _mapTrack.clear();
    if (takeId == null || dir == null) return null;
    // snapMaxMs/snapOverruns go AFTER dir: tools/mapburn_check.py's
    // STOP_RE expects dir last (no $ anchor, so trailing fields are
    // fine); tools/longrec_check.py parses the same prefix.
    debugPrint('[MAPBURN] STOP takeId=$takeId '
        'durationMs=$durationMs attempted=$attempted captured=$captured '
        'failed=$failed bytes=$bytes capHit=$capHit '
        'trackSamples=${track.length} dir=${dir.path} '
        'snapMaxMs=$snapMaxMs snapOverruns=$overruns '
        'firstSnapStartMs=$firstSnapStartMs '
        'firstSnapDurMs=$firstSnapDurMs '
        'snapWidth=$snapWidth snapHeight=$snapHeight '
        'snapSize=${snapWidth}x$snapHeight');
    if (captured == 0) return null;
    return MapBurnManifest(
      framesDir: dir.path,
      frames: track
          .map((s) =>
              MapBurnFrame(file: s.file, tMs: s.tMs, mapVisible: s.mapVisible))
          .toList(),
    );
  }

  Widget _evRow() {
    final divisions =
        _evStep > 0 ? ((_evMax - _evMin) / _evStep).round().clamp(1, 48) : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Exposure ${_evLabel(_ev)}'),
        Slider(
          semanticFormatterCallback: _evLabel,
          min: _evMin,
          max: _evMax,
          divisions: divisions,
          label: _evLabel(_ev),
          value: _ev.clamp(_evMin, _evMax).toDouble(),
          onChanged: _setEv,
        ),
      ],
    );
  }

  Future<void> _guard(Future<void> Function() action, String label) {
    if (_busy || !mounted) return Future<void>.value();
    _update(() {
      _busy = true;
      _error = null;
    });
    return _perform(action, label);
  }

  Future<void> _perform(Future<void> Function() action, String label) async {
    try {
      await action();
    } catch (e) {
      _update(() {
        _status = '$label failed. See settings for details.';
        _error = '$e';
      });
    } finally {
      _update(() => _busy = false);
      _flushTuning();
      _firePendingRecord();
      _firePendingResume();
      _firePendingLens();
      _firePendingUpdatePrompt();
    }
  }

  /// Fire a shutter tap that was queued while a command was in flight.
  /// Runs only once the lock is free (a tuning flush in the same `finally`
  /// re-locks first; its own `finally` retries this). Dropped when the
  /// screen is gone, the camera is not initialized, or a recording has
  /// started meanwhile (the tap predates it).
  void _firePendingRecord() {
    if (!_pendingRecord || _busy || !mounted) return;
    _pendingRecord = false;
    final value = _controller.value;
    if (!value.isInitialized || value.isRecording) return;
    unawaited(_record());
  }

  /// Fire a resume re-init that was queued while a command was in flight
  /// (issue #18). Runs only once the lock is free (a tuning flush in the
  /// same `finally` re-locks first; its own `finally` retries this). The
  /// flag stays set while busy, so a later `finally` retries it; it is
  /// cleared only when the resume actually fires. Dropped when the screen
  /// is gone — no session left to restore.
  void _firePendingResume() {
    if (!_pendingResume || _busy || !mounted) return;
    _pendingResume = false;
    unawaited(_resumeCamera());
  }

  /// Fire a lens tap that was queued while a command was in flight
  /// (issue #48, Path B). Runs only once the lock is free (a tuning flush
  /// in the same `finally` re-locks first; its own `finally` retries
  /// this). The pending ratio is cleared only when the switch actually
  /// fires. Dropped when the screen is gone or the camera is not
  /// initialized — no session left to switch. On success the pre-wait
  /// status is restored, so 'Please wait…' never sticks; on failure
  /// _perform already replaced it with the error, so there is nothing to
  /// restore. A switch while recording is fine (zoom-ratio switch, no
  /// rebind), so unlike _pendingRecord there is no recording drop.
  void _firePendingLens() {
    if (_pendingLens == null || _busy || !mounted) return;
    final ratio = _pendingLens;
    _pendingLens = null;
    final previousStatus = _statusBeforeLensWait;
    _statusBeforeLensWait = null;
    if (!_controller.value.isInitialized) {
      if (previousStatus != null && _status == 'Please wait…') {
        _update(() => _status = previousStatus);
      }
      return;
    }
    unawaited(_setLens(ratio!).then((_) {
      if (!mounted || previousStatus == null) return;
      if (_status == 'Please wait…') {
        _update(() => _status = previousStatus);
      }
    }));
  }

  /// Stop recording, save to gallery, then optionally run the auto-captions
  /// pipeline (extract audio -> on-device STT -> karaoke burn-in). The
  /// original uncaptioned mp4 is always kept; the captioned one is a second
  /// file. Any captions failure falls back to the plain video.
  Future<void> _stop() async {
    // Issue #50, stale-frame guard (N8, first half): clear the previous
    // thumbnail — and the previous background job id — before the new
    // recording stops, so the tile never shows the previous video's
    // frame while the new one generates. The generation's path check
    // (second half, _generateLastVideoThumb) closes the late-write path
    // a clear alone leaves open.
    _update(() => _lastVideoThumb = null);
    _lastBackgroundJobId = null;
    final captions = _captions;
    late final String file;
    // Issue #49: the map-burn manifest for this take (null when the map
    // was off the whole take), consumed by the burn gate below.
    MapBurnManifest? mapManifest;
    try {
      // Lever 52: branded gallery name; the rename helper never
      // throws and falls back to the plugin path.
      file = await _brandSavedMediaPath(
          await _cameraCommand(_controller.stopRecording));
      _lastFile = file;
    } catch (e) {
      // Issue #49: stopRecording failed — stop the tick too, so a failed
      // stop cannot leave snapshots running against a dead take. No burn
      // is queued: the catch returns below, and the manifest (if any) is
      // discarded — its dir is stale and the next take cleans it up.
      // Issue #87: _mapStopCapture() never throws (its re-read is
      // guarded internally), so this call cannot re-throw unawaited —
      // the double STOP line at one timestamp in the #87 repro log
      // (run 43818436568) cannot recur.
      unawaited(_mapStopCapture());
      _update(() {
        _lastVideo = null;
        _status = 'Could not save video. See settings for details.';
        _error = '$e';
      });
      return;
    }
    // Issue #87 + #284: finalize the map manifest BEFORE the gallery
    // save — the save decision below needs to know whether a burn is
    // pending. This cannot re-create the #87 failure (a manifest throw
    // skipping the save): _mapStopCapture() is guarded internally and
    // never throws, and the try/catch here degrades any break of that
    // contract to "no map burn", never "no recording" — the save below
    // still runs in every branch.
    try {
      mapManifest = await _mapStopCapture();
    } catch (_) {
      mapManifest = null;
    }
    final burnPending = captions || mapManifest != null;
    // Issue #284, one gallery video per take. Who delivers it:
    // - No burn pending: the save below, as always.
    // - Background variant (Android): the save below still runs
    //   (save-first, issue #87) and the caption worker later
    //   REPLACES the saved row's content with the burned video
    //   (GalleryDelivery) — one row at every instant.
    // - Foreground variant: the save is DEFERRED to the burn —
    //   _captionVideo delivers exactly one copy on exit (the burned
    //   file on success, the original on no-speech / failure /
    //   stop). Saving the original here too made every burned take
    //   land in the gallery twice.
    // A foreground take whose screen is already gone cannot run its
    // burn (_captionVideo aborts unmounted), so it saves here.
    final deferSave = burnPending && !_usesBackgroundJobs && mounted;
    if (!deferSave) {
      try {
        await Gal.putVideo(file, album: 'StoryCam'); // lever 54: branded gallery album
      } catch (e) {
        // Only after a successful save does _lastVideo get set
        // below: on a Gal failure it stays null, so no thumbnail
        // appears next to a save-failed status.
        _update(() {
          _lastVideo = null;
          _status = 'Could not save video. See settings for details.';
          _error = '$e';
        });
        return;
      }
    }
    _lastVideo = file;
    // Issue #50: real-frame thumbnail, fire-and-forget — it never
    // delays the status and never holds _busy. A null result or throw
    // leaves _lastVideoThumb null and the tile shows the video-icon
    // placeholder; the menu is never blocked by it.
    unawaited(_generateLastVideoThumb(file));
    // Analytics: the recording completed. Fire-and-forget — never
    // delays the save flow. (N3: no duration_seconds — no recording
    // timer exists at this hook, and none is added.)
    unawaited(Analytics.coreActionDone(
        captionsOn: captions, captionLanguage: _captionLanguage.code));
    if (!mounted && !_usesBackgroundJobs) {
      // The screen went away mid-stop: a deferred take's burn will
      // never be queued (the gate below requires mounted), so
      // deliver its original here instead of stranding it outside
      // the gallery (issue #284).
      if (deferSave) await _deliverDeferredOriginal(file);
      return;
    }
    _update(() {
      // A deferred take is not in the gallery yet: the burn delivers
      // it and sets the saved status then (issue #284).
      _status = deferSave ? 'Video recorded' : 'Video saved to gallery';
    });
    // Issue #49 (C2): the gate widens from `if (captions)` to
    // captions-or-map-on, so the burn path is entered when the map was on
    // even with captions off. Issue #139 flip: the background variant
    // now consumes the manifest too — the job carries captionsOn +
    // the manifest JSON and the runner burns captions+map in one
    // pass, so a map-only take enqueues a job exactly like a
    // captions take (foreground parity; the old N-F foreground-only
    // map burn is gone).
    // Issue #49: the guard is added here, not at finalization — nothing
    // can delete the frames dir while _stop holds the guard lock, so it
    // only needs guarding once the burn is queued below. Both
    // variants guard it: foreground until _captionVideo consumes it,
    // background until the job SUCCEEDS (the runner/worker delete
    // the dir when the success is recorded; _refreshJobs drops the
    // guard only then — a failed/cancelled job keeps its frames
    // for Retry, Stage 4 Finding 1a).
    if (mapManifest != null) {
      _pendingMapDirs.add(mapManifest.framesDir);
    }
    // Issue #139: in the background variant a take with a burn
    // pending hands its review-prompt moment to the caption job —
    // the save only queued it, so _refreshJobs requests when the
    // burn finishes. Set before the enqueue attempt: a failed
    // enqueue suppresses the save-time request too (foreground
    // parity: a failed burn never prompts).
    var backgroundJobOwnsReview = false;
    if (captions || mapManifest != null) {
      if (_usesBackgroundJobs) {
        backgroundJobOwnsReview = true;
        // Stage 4 Finding 5: first background enqueue is this
        // path's first notification use — request POST_NOTIFICATIONS
        // here (once per session), mirroring the foreground
        // notifier's first-use request. Denial never blocks the
        // enqueue.
        await _ensureBackgroundNotificationPermission();
        try {
          // Issue #50: retain the enqueued id so Delete can cancel the
          // job for this video through _jobAction (it was discarded).
          _lastBackgroundJobId = await _jobs.enqueue(file,
              language: _captionLanguage.code,
              captionsOn: captions,
              mapManifest: mapManifest);
          _update(() => _jobError = null);
          await _refreshJobs();
        } catch (_) {
          // No job will consume the manifest: drop the guard so the
          // next take's stale sweep cleans the frames dir up
          // (foreground's failure behavior).
          if (mapManifest != null) {
            _pendingMapDirs.remove(mapManifest.framesDir);
          }
          _update(() => _jobError = captions
              ? 'Could not queue captions. Your original video is saved in the gallery.'
              : 'Could not queue map burn. Your original video is saved in the gallery.');
        }
      } else if (mounted) {
        _queueCaptions(file, mapManifest, captionsOn: captions);
      }
    }
    // In-app review prompt (issue #37, trigger fixed in #139): request
    // only at a qualifying success moment. When a foreground burn will
    // run (captions on, or a map manifest to burn), the save is not
    // that moment — the burn outcome is not known yet, so _captionVideo
    // requests after the burn succeeds instead. The background-jobs
    // variant follows the same rule: a take with a burn pending
    // (captions on, or a map manifest — map-only takes queue a job
    // too since the #139 flip) queued a job above, so _refreshJobs
    // requests when that burn finishes (and a failed enqueue never
    // prompts). With no burn pending (captions off, no map manifest)
    // the save itself completes the core loop, so request here.
    // Fire-and-forget:
    // never awaited, never holds _busy, never changes status text.
    // A failed save returned early above, so it can never prompt.
    final reviewAtSave = _usesBackgroundJobs
        ? !backgroundJobOwnsReview
        : (!captions && mapManifest == null);
    if (reviewAtSave) {
      unawaited(_maybeRequestReview());
    }
  }

  /// Ask Play for an in-app review (#37; trigger fixed in #139).
  /// Called only at qualifying success moments: a plain save with no
  /// burn pending, a foreground burn that just saved the enhanced
  /// video to the gallery, or a background caption job whose burn
  /// just succeeded (observed by _refreshJobs). Play's own quota
  /// decides whether the dialog actually shows, so every qualifying
  /// success may request — there
  /// is no app-side once-per-version gate (it burned the only chance
  /// on a silent Play no-show). The whole attempt is a silent no-op on
  /// sideloaded builds: availability false, or any throw (no Play
  /// services, no method-channel handler in tests), is swallowed — no
  /// status change, no _error, no crash, captions unaffected.
  Future<void> _maybeRequestReview() async {
    try {
      if (!await _reviewPrompt.isAvailable()) return;
      await _reviewPrompt.requestReview();
    } catch (_) {
      // Sideloaded / no-Play: silent no-op (see above).
    }
  }

  /// Fire a deferred update prompt once the lock frees (lever 63).
  /// Mirrors _firePendingRecord: the flags stay set while busy or
  /// recording, so a later _perform finally (the stop/save completing)
  /// retries; they clear only when the prompt actually fires. Runs
  /// after _firePendingRecord in the finally, so a queued shutter tap
  /// re-locks first and the consent dialog never blocks it.
  void _firePendingUpdatePrompt() {
    if (!_pendingUpdatePrompt && !_pendingRestartPrompt) return;
    if (_busy || !mounted || _controller.value.isRecording) return;
    _pendingUpdatePrompt = false;
    _pendingRestartPrompt = false;
    unawaited(_maybePromptUpdate());
  }

  bool get _updateIdle =>
      mounted && !_busy && !_controller.value.isRecording;

  /// Check Play for an update and prompt if eligible (lever 63).
  ///
  /// Flexible flow only; the consent dialog and the restart prompt
  /// are both idle-gated (never during recording, never while a
  /// camera command or foreground burn holds _busy) and deferred via
  /// the pending flags instead of dropped. The whole attempt is a
  /// silent no-op on sideloaded/emulator/iOS builds: the platform
  /// gate runs before any store IO, and any throw (no Play Store,
  /// ERROR_APP_NOT_OWNED, no channel handler) is swallowed — no
  /// status change, no _error, no crash, captions unaffected. The
  /// _maybeRequestReview contract, verbatim.
  Future<void> _maybePromptUpdate() async {
    try {
      if (!_updatePrompt.isSupported) return;
      _ensureUpdateStateSubscription();
      final check = await _updatePrompt.check();
      if (!mounted) return;
      // Already downloaded (this session or a previous one): restart
      // prompt, not throttled — the user already consented.
      if (check.installStatus == UpdateInstallStatus.downloaded) {
        _updateDownloaded = true;
        _maybeShowRestartPrompt();
        return;
      }
      if (check.availability == UpdateAvailability.inProgress) {
        // Consent was given in an earlier session. Downloading or
        // pending: listener only (subscribed above) — re-starting
        // the flow would re-show the consent dialog on every cold
        // start while the download is pending or stalled. Any other
        // status (canceled/failed/unknown) is a genuine re-consent
        // and falls through to the throttled path below.
        if (check.installStatus == UpdateInstallStatus.downloading ||
            check.installStatus == UpdateInstallStatus.pending) {
          return;
        }
      } else if (check.availability != UpdateAvailability.available) {
        return;
      }
      if (!check.flexibleAllowed || _updatePromptAttempted) return;
      final state = await _updatePromptStore.load();
      if (!mounted) return;
      if (!updatePromptEligible(
          check: check, state: state, now: DateTime.now())) {
        return;
      }
      if (!_updateIdle) {
        _pendingUpdatePrompt = true;
        return;
      }
      _updatePromptAttempted = true;
      final outcome = await _updatePrompt.startFlexible();
      // The throttle slot burns only when the dialog was shown:
      // accepted and declined write the store; a flow that failed to
      // show must not, or a Play hiccup silences prompts for a week.
      if (outcome != UpdateStartOutcome.failed) {
        await _updatePromptStore.save(UpdatePromptState(
          lastPromptedVersionCode: check.availableVersionCode,
          lastPromptAtMs: DateTime.now().millisecondsSinceEpoch,
        ));
      }
    } catch (_) {
      // Sideloaded / no-Play / emulator: silent no-op (see above).
    }
  }

  /// Subscribe to install states once, before any startFlexible, so
  /// DOWNLOADED cannot be missed. A download finishing during a
  /// recording defers its restart prompt to the stop/save finally.
  void _ensureUpdateStateSubscription() {
    _updateStateSub ??= _updatePrompt.installStates.listen(
      (status) {
        if (status != UpdateInstallStatus.downloaded || !mounted) return;
        _updateDownloaded = true;
        _maybeShowRestartPrompt();
      },
      onError: (_) {
        // No Play / channel gone: the next cold-start check recovers
        // the downloaded state; nothing to surface now.
      },
    );
  }

  /// Offer to restart into a downloaded update (lever 63). Indefinite
  /// SnackBar with an explicit dismiss — a default ~4 s bar can
  /// expire unseen and strand the update until the next cold start.
  /// Floating with a bottom margin above the bottom control column
  /// (lens pills, record row, status, menu ≈ 240dp), so it never
  /// covers the record controls. Once per session; dismissal
  /// re-offers next cold start, a failed completeUpdate re-offers on
  /// the next resume.
  void _maybeShowRestartPrompt() {
    if (!_updateDownloaded || _restartPromptShown) return;
    if (!_updateIdle || _wasBackgrounded) {
      _pendingRestartPrompt = true;
      return;
    }
    _restartPromptShown = true;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content:
            const Text('Update downloaded — restart to finish installing.'),
        duration: const Duration(days: 365),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 252),
        showCloseIcon: true,
        action: SnackBarAction(
          label: 'Restart',
          onPressed: () => unawaited(_completeUpdate()),
        ),
      ),
    );
  }

  /// Install the downloaded update and restart. On failure the
  /// prompt is not consumed: _restartPromptShown resets and the
  /// resume handler re-offers. Silent — no status change either way;
  /// success restarts the app.
  Future<void> _completeUpdate() async {
    try {
      final started = await _updatePrompt.completeUpdate();
      if (!started) _restartPromptShown = false;
    } catch (_) {
      _restartPromptShown = false;
    }
  }

  /// Manual rate path (lever 45): the automatic prompt above is
  /// silently quota-throttled, so Settings carries an explicit
  /// "Rate StoryCam" button that opens the Play listing. Failure
  /// (no Play Store) sets status instead of crashing.
  Future<void> _rateStoryCam() async {
    try {
      await _reviewPrompt.openStoreListing();
    } catch (e) {
      _error = '$e';
      _update(() {
        _status = 'Could not open Google Play. See settings for details.';
      });
    }
  }

  /// Share the app itself from Settings (lever 45): text-only share
  /// with the Play link + install referrer, for recommending
  /// StoryCam without a video handy. Android only (the share channel
  /// is native Android; iOS hides Share by precedent).
  Future<void> _shareStoryCam() async {
    try {
      await _shareChannel.invokeMethod<void>('shareApp');
    } catch (e) {
      _error = '$e';
      _update(() {
        _status = 'Could not open share sheet. See settings for details.';
      });
    }
  }

  /// Open one of the two hardcoded trust links from Settings
  /// (lever 53): the privacy policy, or the GitHub issues page for
  /// reporting a problem (a GitHub account is required there — no
  /// support email is claimed). The native side allowlists exactly
  /// these two URLs. Failure (no browser) sets status instead of
  /// crashing, same pattern as _shareStoryCam.
  Future<void> _openTrustLink(String url) async {
    try {
      await _shareChannel.invokeMethod<void>('openUrl', {'url': url});
    } catch (e) {
      _error = '$e';
      _update(() {
        _status = 'Could not open link. See settings for details.';
      });
    }
  }

  /// Share the just-recorded video (issue #14). Idempotent: _lastVideo is
  /// never consumed — a second tap re-opens the sheet with the same file;
  /// it is replaced only by the next _stop(). The caption pipeline is
  /// untouched: no generation bump, no cancel, status text unchanged on
  /// success (dismissing the sheet is a no-op). Not routed through
  /// _guard/_perform: sharing must not take the _busy lock — the button
  /// stays visible while the sheet is open.
  Future<void> _shareVideo() async {
    final path = _lastVideo;
    if (path == null) return;
    if (!File(path).existsSync()) {
      // File deleted / moved after save: hide the button, say so plainly.
      _update(() {
        _lastVideo = null;
        _status = 'Video no longer available. Record again.';
      });
      return;
    }
    try {
      await _shareChannel.invokeMethod<void>('shareVideo', {'path': path});
      Analytics.shareDone(captionsOn: _captions);
    } catch (e) {
      // Platform failure (MissingPluginException, channel error, native
      // error incl. a file vanishing mid-call): same failure pattern as
      // other commands — status + _error, no crash, button stays visible.
      _update(() {
        _status = 'Could not open share sheet. See settings for details.';
        _error = '$e';
      });
    }
  }

  /// Generate the last-video thumbnail bytes (issue #50): a real frame
  /// at 500 ms, JPEG, max width 128, quality 75 — extracted natively
  /// through the `dual_cameras_example/thumbnail` channel (Android
  /// MediaMetadataRetriever, iOS AVAssetImageGenerator). Fire-and-forget
  /// from _stop(); never throws. Second half of the N8 stale-frame guard:
  /// only write the bytes when the path is still the last video, so a
  /// slow generation from a previous recording (or one that completed
  /// after Delete) can never overwrite the current frame.
  Future<void> _generateLastVideoThumb(String path) async {
    try {
      final bytes = await _thumbnailChannel.invokeMethod<Uint8List>(
        'videoThumbnail',
        {'path': path, 'maxWidth': 128, 'quality': 75, 'timeMs': 500},
      );
      if (bytes == null || _lastVideo != path) return;
      _update(() => _lastVideoThumb = bytes);
    } catch (_) {
      // Thumbnail failure is invisible by design: the tile falls back
      // to the video-icon placeholder and the menu still opens.
    }
  }

  /// Last-video popup menu (issue #50): Open / Delete / Share on
  /// Android, Open / Delete on iOS (Share hidden, §6). Anchored at the
  /// thumbnail: the tile passes its own rect (see _anchorRect in
  /// story_camera.dart). Dismiss on outside tap or Back changes nothing.
  void _showLastVideoMenu(RelativeRect anchor) {
    final path = _lastVideo;
    if (path == null) return;
    showMenu<String>(
      context: context,
      position: anchor,
      items: [
        const PopupMenuItem<String>(
          key: Key('last-video-menu-open'),
          value: 'open',
          child: Text('Open'),
        ),
        const PopupMenuItem<String>(
          key: Key('last-video-menu-delete'),
          value: 'delete',
          child: Text('Delete'),
        ),
        if (!Platform.isIOS)
          const PopupMenuItem<String>(
            key: Key('last-video-menu-share'),
            value: 'share',
            child: Text('Share'),
          ),
      ],
    ).then((value) {
      if (!mounted || value == null) return;
      switch (value) {
        case 'open':
          unawaited(_openLastVideo());
        case 'delete':
          unawaited(_deleteLastVideo());
        case 'share':
          unawaited(_shareVideo());
      }
    });
  }

  /// Open the last video in the in-app player (issue #50): the original
  /// uncaptioned file, same as Share attaches. The controller is created
  /// and initialized here so an initialize() failure surfaces as status
  /// + _error (same failure pattern as _shareVideo) and no player route
  /// opens; the initialized controller is handed to the player page,
  /// which autoplays and owns disposal on pop.
  Future<void> _openLastVideo() async {
    final path = _lastVideo;
    if (path == null) return;
    if (!File(path).existsSync()) {
      // File deleted / moved after save: hide the tile, say so plainly.
      _update(() {
        _lastVideo = null;
        _lastVideoThumb = null;
        _status = 'Video no longer available. Record again.';
      });
      return;
    }
    final controller = VideoPlayerController.file(File(path));
    try {
      await controller.initialize();
    } catch (e) {
      // Never await dispose() here: video_player completes its creation
      // gate only after create() returns, so when initialize() threw at
      // create the dispose() future never completes — awaiting it would
      // hang this flow and the status below would never be set. No
      // native player exists in that case; when initialize() threw
      // after create, the dropped dispose still runs and cleans up.
      unawaited(controller.dispose().catchError((_) {}));
      _update(() {
        _status = 'Could not play video. See settings for details.';
        _error = '$e';
      });
      return;
    }
    if (!mounted) {
      await controller.dispose();
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => LastVideoPlayerPage(controller: controller),
      ),
    );
  }

  /// The burned twin for [path] (issue #49): the captioned copy, or the
  /// map-only burn's copy when the take had no captions. At most one
  /// exists per take — a combined burn is one file and takes the caption
  /// label. Null when the take was never burned.
  String? _burnedTwin(String path) {
    if (_captionedFile != null && _captionSourceFile == path) {
      return _captionedFile;
    }
    if (_mapBurnedFile != null && _mapBurnedSourceFile == path) {
      return _mapBurnedFile;
    }
    return null;
  }

  /// Delete the last video (issue #50): the cache file, the gallery copy
  /// Gal saved, and the captioned twin when it derives from this
  /// recording. Stops any in-flight caption job for the file FIRST —
  /// foreground generation bump, background retained-id cancel through
  /// _jobAction (never a raw _jobs.cancel: a cancel failure must not
  /// fail Delete instead of deleting — _jobAction absorbs it).
  ///
  /// N11 narrow race (recorded, not fixed — see the PR): if Delete lands
  /// while the twin's Gal.putVideo(captioned) is in flight, the twin's
  /// gallery row is created after Delete's DISPLAY_NAME lookup, so one
  /// orphaned, user-deletable gallery copy can survive Delete even though
  /// the :1208 check prevents _captionedFile from being set. A sweep
  /// would need the twin's path, which is native-assigned and unknowable
  /// to Delete in that window (burnCaptions returns it to the job, not
  /// to the state); the window is the putVideo await (milliseconds), with
  /// no crash, no error, no thumbnail resurrection.
  Future<void> _deleteLastVideo() async {
    final path = _lastVideo;
    if (path == null) return;
    _stopCaptionJob();
    final jobId = _lastBackgroundJobId;
    if (jobId != null) {
      _lastBackgroundJobId = null;
      await _jobAction(jobId, () => _jobs.cancel(jobId));
    }
    final twin = _burnedTwin(path);
    // Issue #56: route on the target platform, not the host OS, so a
    // widget test can drive the iOS leg via debugDefaultTargetPlatformOverride
    // — identical on real devices, where the two always agree.
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      await _deleteLastVideoIos(path, twin);
      return;
    }
    await _deleteLastVideoAndroid(path, twin);
  }

  /// Android Delete (issue #50): one `deleteVideo` channel call per file
  /// (original, then the captioned twin when it derives from the same
  /// recording). The native side deletes the gallery row first and the
  /// cache file after it — so a user-cancelled system confirmation
  /// deletes nothing — and reports what each step did; the status names
  /// what survived on a partial failure. The thumbnail shows the
  /// original, so it goes away once the original is gone — even when the
  /// captioned twin survives a cancelled twin delete (the status then
  /// names the twin that was kept, never 'Video kept.').
  Future<void> _deleteLastVideoAndroid(String path, String? twin) async {
    final results = <_DeleteResult>[];
    for (final target in [path, if (twin != null) twin]) {
      final result = await _deleteVideoNative(target);
      if (result == null || result.cancelled) {
        if (results.isEmpty) {
          // Nothing was deleted yet (gallery-first order on the first
          // file): keep the video and the thumbnail. A channel error
          // already set its own status in _deleteVideoNative.
          if (result != null) _update(() => _status = 'Video kept.');
          return;
        }
        // The original is already gone and only the burned twin
        // survives: never claim the video is kept. Name what survived
        // and drop the thumbnail — it shows a deleted file.
        _update(() {
          _lastVideo = null;
          _lastVideoThumb = null;
          _status = 'Video deleted, '
              '${twin == _mapBurnedFile ? 'map' : 'captioned'} copy kept.';
        });
        return;
      }
      results.add(result);
    }
    final cacheKept = results.any((r) => !r.cacheDeleted);
    final galleryKept = results.any((r) => !r.galleryDeleted);
    if (!cacheKept && !galleryKept) {
      _update(() {
        _lastVideo = null;
        _lastVideoThumb = null;
        _lastFile = null;
        _captionedFile = null;
        _captionSourceFile = null;
        _mapBurnedFile = null;
        _mapBurnedSourceFile = null;
        _status = 'Video deleted.';
      });
      return;
    }
    if (cacheKept && galleryKept) {
      _update(() {
        _status = 'Could not delete video. See settings for details.';
        _error = 'Delete failed for the file and the gallery copy.';
      });
      return;
    }
    _update(() {
      _error = 'Delete incomplete: '
          '${cacheKept ? 'file kept' : 'gallery copy kept'}.';
      _status = cacheKept
          ? 'Gallery copy deleted, file kept.'
          : 'Video deleted from StoryCam, gallery copy kept.';
    });
  }

  /// iOS Delete (issue #50, §6): Dart File.delete on the cache files —
  /// the original plus the captioned twin's cache file when it derives
  /// from the same recording. No Swift handler, no channel call. The
  /// Photos copy is NOT deleted in v1 (PHAssetChangeRequest is possible
  /// with authorization, but it is not built in v1) — it stays in Photos.
  /// Issue #56: track whether anything was already deleted, not just
  /// whether anything failed — the iOS analog of Android's
  /// `results.isEmpty` test in _deleteLastVideoAndroid. If the twin's
  /// delete throws after the original is gone, the status must not claim
  /// total failure: the thumbnail shows the deleted original, so it goes
  /// away, and the kept twin's bookkeeping stays (same two-field clear
  /// as the Android F2 leg).
  Future<void> _deleteLastVideoIos(String path, String? twin) async {
    var deletedAny = false;
    var failed = false;
    for (final target in [path, if (twin != null) twin]) {
      try {
        final file = File(target);
        if (await file.exists()) {
          await _deleteFile(file);
          deletedAny = true;
        }
      } catch (e) {
        failed = true;
        _update(() {
          _status = 'Could not delete video. See settings for details.';
          _error = '$e';
        });
      }
    }
    if (failed) {
      if (!deletedAny) return;
      // The original is already gone and only the burned twin
      // survives: never claim the video is kept. Name what survived
      // and drop the thumbnail — it shows a deleted file. _error keeps
      // naming the twin failure from the catch above.
      _update(() {
        _lastVideo = null;
        _lastVideoThumb = null;
        _status = 'Video deleted, '
            '${twin == _mapBurnedFile ? 'map' : 'captioned'} copy kept.';
      });
      return;
    }
    _update(() {
      _lastVideo = null;
      _lastVideoThumb = null;
      _lastFile = null;
      _captionedFile = null;
      _captionSourceFile = null;
      _mapBurnedFile = null;
      _mapBurnedSourceFile = null;
      _status = 'Video deleted from StoryCam.';
    });
  }

  /// One native `deleteVideo` call. Returns null on a channel error (the
  /// status is set here, same failure pattern as _shareVideo); otherwise
  /// the map reports per-copy results — see ShareChannel.deleteVideo.
  Future<_DeleteResult?> _deleteVideoNative(String target) async {
    try {
      final reply = await _shareChannel
          .invokeMethod<Map<Object?, Object?>>('deleteVideo', {'path': target});
      if (reply == null) throw StateError('deleteVideo returned null');
      return _DeleteResult(
        cacheDeleted: reply['cacheDeleted'] == true,
        galleryDeleted: reply['galleryDeleted'] == true,
        cancelled: reply['cancelled'] == true,
      );
    } catch (e) {
      _update(() {
        _status = 'Could not delete video. See settings for details.';
        _error = '$e';
      });
      return null;
    }
  }

  void _queueCaptions(
    String mp4,
    MapBurnManifest? mapManifest, {
    required bool captionsOn,
  }) {
    final generation = _captionGeneration;
    _update(() => _captionJobs++);
    _captionQueue = _captionQueue.then((_) async {
      if (!mounted) {
        // Screen gone before the job started: no burn runs — drop the
        // pending guard so the next take cleans the frames dir up.
        // The take's gallery save was deferred to this burn (issue
        // #284), so deliver the original instead of stranding it.
        if (mapManifest != null) _pendingMapDirs.remove(mapManifest.framesDir);
        await _deliverDeferredOriginal(mp4);
        return;
      }
      if (generation != _captionGeneration) {
        // Stopped while queued: drop the job; the deferred gallery
        // save lands as the plain original (issue #284).
        if (mapManifest != null) _pendingMapDirs.remove(mapManifest.framesDir);
        await _deliverDeferredOriginal(mp4);
        _update(() => _captionJobs--);
        return;
      }
      await _captionVideo(mp4, generation, mapManifest, captionsOn: captionsOn);
      _update(() => _captionJobs--);
    });
  }

  /// Issue #284: deliver a foreground take's raw video to the
  /// gallery when its deferred save (see _stop) did not end in a
  /// delivered burn — the burn was dropped from the queue, stopped,
  /// failed, or found nothing to burn. Best effort, never throws.
  /// A take the user deleted mid-flight is not resurrected: Delete
  /// removes the source file first, so Gal fails on the missing
  /// file (caught below), and Delete resolves the gallery row by
  /// name at call time, so a delivery landing just before its
  /// delete is removed by it — the residual same-milliseconds
  /// window is the N11 class.
  Future<void> _deliverDeferredOriginal(String mp4) async {
    try {
      await Gal.putVideo(mp4, album: 'StoryCam'); // lever 54
      if (mounted && _lastVideo == mp4) {
        _update(() => _status = 'Video saved to gallery');
      }
    } catch (_) {
      // The original stays in app storage; the burn's own failure
      // notice already named the failure — a failed last-resort
      // save must not mask it or crash the queue.
    }
  }

  bool _captionAborted(int generation) => generation != _captionGeneration;

  /// Stop button on the caption notification (v0.5.3). Bumps the
  /// generation: the in-flight job aborts at the next stage boundary and
  /// queued jobs are dropped. The transcription decode itself is
  /// synchronous FFI and cannot be interrupted mid-decode, so a stop tapped
  /// during transcription lands after the decode, before burn-in — no
  /// captioned video is ever saved after a stop. The take's deferred
  /// gallery save then lands as the plain original (issue #284), so
  /// the video stays intact, uncaptioned.
  void _stopCaptionJob() {
    _captionGeneration++;
    unawaited(_captionNotifier.clear());
  }

  /// One burn pass for captions + map (issue #49, design §5, C2). When
  /// captions are off, the extract/model/transcribe stages are skipped
  /// entirely and the burn runs map-only (words = []); when the map is
  /// off it is the existing captions-only path, unchanged. The empty-words
  /// early return fires only when there is no map manifest either — a
  /// manifest present burns even with words = []. A map-only output never
  /// takes the caption label (N-G): [_captionedFile] is set only when
  /// captions were actually burned.
  ///
  /// Gallery delivery (issue #284): _stop deferred this take's save
  /// to the burn, so exactly one copy lands — the burned file on
  /// success, the plain original on every other exit (no speech, a
  /// stop, a failure), delivered from the finally block below. A
  /// failed burn therefore leaves the original as the gallery video,
  /// with a failure notice and no partial or duplicate entry.
  Future<void> _captionVideo(
    String mp4,
    int generation,
    MapBurnManifest? mapManifest, {
    required bool captionsOn,
  }) async {
    var hasCaptions = false;
    var inBurn = false;
    var burnedOk = false;
    var delivered = false;
    try {
      List<CaptionWord> words = const [];
      String detectedLanguage = '';
      if (captionsOn) {
        await _captionNotifier.showProgress(CaptionStage.extracting, 0);
        if (!mounted || _captionAborted(generation)) return;
        final wav = await _captionPipeline.extractAudio(mp4);
        if (!mounted || _captionAborted(generation)) return;

        await _captionNotifier.showProgress(CaptionStage.preparingModel, 0);
        if (!mounted || _captionAborted(generation)) return;
        final model = await _ensureModel();
        if (!mounted || _captionAborted(generation)) return;

        await _captionNotifier.showProgress(CaptionStage.transcribing, 0);
        if (!mounted || _captionAborted(generation)) return;
        // Let the progress notification paint before the blocking decode.
        await Future<void>.delayed(const Duration(milliseconds: 150));
        if (!mounted || _captionAborted(generation)) return;
        final result = await _transcriber.transcribe(
          wavPath: wav,
          model: model,
          language: _captionLanguage.code,
        );
        if (!mounted || _captionAborted(generation)) return;
        words = result.words;
        detectedLanguage = result.detectedLanguage;
        hasCaptions = words.isNotEmpty;
        if (words.isEmpty && mapManifest == null) {
          await _captionNotifier.showNoSpeech();
          // A clean no-speech run: drop any failure stored by an earlier
          // run — the job succeeded, the stored error is stale.
          unawaited(_lastFailureStore.clear(LastFailureKind.caption));
          return;
        }
      } else if (mapManifest == null) {
        return; // Nothing to burn (the _stop gate should have prevented this).
      }

      if (hasCaptions) {
        await _captionNotifier.showProgress(CaptionStage.burning, 0);
      } else {
        await _captionNotifier.showMapProgress(0);
      }
      if (!mounted || _captionAborted(generation)) return;
      inBurn = true;
      var lastBurnPercent = -1;
      final burned = await _captionPipeline.burnCaptions(
        mp4Path: mp4,
        words: words,
        mapManifest: mapManifest,
        onProgress: (fraction) {
          // Real burn progress (issue #291): the native burner
          // reports frame PTS / source duration while it encodes —
          // feed the progress notification, whole-percent throttled
          // as the notifier contract requires of its caller. Before
          // this the notification sat at the burn stage's base for
          // the whole encode.
          final percent = (fraction * 100).floor();
          if (percent == lastBurnPercent) return;
          lastBurnPercent = percent;
          if (!mounted || _captionAborted(generation)) return;
          if (hasCaptions) {
            unawaited(_captionNotifier.showProgress(
                CaptionStage.burning, fraction));
          } else {
            unawaited(_captionNotifier.showMapProgress(fraction));
          }
        },
      );
      if (!mounted || _captionAborted(generation)) return;
      await Gal.putVideo(burned, album: 'StoryCam');
      delivered = true; // The take's one gallery copy (issue #284).
      if (!mounted || _captionAborted(generation)) return;
      burnedOk = true;
      if (_lastVideo == mp4) {
        _update(() => _status = 'Video saved to gallery');
      }
      _update(() {
        if (hasCaptions) {
          _captionedFile = burned;
          _captionSourceFile = mp4;
        } else {
          // N-G: map-only output (captions off, or on but no speech).
          _mapBurnedFile = burned;
          _mapBurnedSourceFile = mp4;
        }
      });
      if (mapManifest != null) {
        debugPrint('[MAPBURN] DONE original=$mp4 burned=$burned '
            'mapFrames=${mapManifest.frames.length} words=${words.length}');
      }
      if (hasCaptions) {
        await _captionNotifier.showDone(words.length, detectedLanguage);
        // Background jobs emit the same event with job='background' from
        // runCaptionJob (the caption isolate initializes analytics itself).
        Analytics.captionsDone(
            wordCount: words.length,
            language: detectedLanguage,
            captionLanguage: _captionLanguage.code);
      } else {
        await _captionNotifier.showMapDone();
      }
      // The burn succeeded: drop any failure stored by an earlier run.
      unawaited(_lastFailureStore.clear(LastFailureKind.caption));
      // In-app review prompt (#139): the enhanced video is in the
      // gallery and the done notification is shown — the qualifying
      // success moment for a burned take. Only reachable on the
      // burnedOk path: burn failure throws into the catch below, and
      // no-speech, abort and !mounted all return before here.
      unawaited(_maybeRequestReview());
    } catch (e) {
      if (!mounted) return;
      if (_captionAborted(generation) ||
          (e is ModelDownloadException &&
              e.failure == ModelDownloadFailure.stopped)) {
        // The user stopped the job (or the model download it was waiting
        // on): silent — the original video is intact and the notification
        // is already gone. (Checked against the exception, not the
        // manager's latch: the latch stays set until the next fresh model
        // attempt, so it would misclassify a later, unrelated failure —
        // e.g. at extractAudio — as a stop.)
        await _captionNotifier.clear();
        return;
      }
      if (inBurn && mapManifest != null) {
        debugPrint('[MAPBURN] FAILED original=$mp4 '
            'mapFrames=${mapManifest.frames.length} captionsOn=$captionsOn '
            'error=$e');
      }
      _update(() => _error = '$e');
      // Burndiag: persist the failure so it survives a restart. Only
      // this caption/map-burn failure path persists — no other _error
      // assignment does. A user-initiated stop returns above and is
      // never persisted.
      unawaited(_lastFailureStore.save(LastFailureKind.caption, '$e'));
      // Pre-burn failures are caption-job failures (only reachable with
      // captions on); a burn-phase failure names the job that burned.
      if (!inBurn || hasCaptions) {
        await _captionNotifier.showFailed('$e');
      } else {
        await _captionNotifier.showMapFailed('$e');
      }
    } finally {
      // Issue #284: every exit that did not deliver the burned file
      // delivers the original instead, so the deferred take lands in
      // the gallery exactly once whatever happened above.
      if (!delivered) await _deliverDeferredOriginal(mp4);
      // The queued burn consumed the manifest: the frames dir is no
      // longer guarded, and on success it is deleted (design §1) — on
      // failure it stays for the next take's stale-dir cleanup.
      if (mapManifest != null) {
        _pendingMapDirs.remove(mapManifest.framesDir);
        if (burnedOk) {
          try {
            await Directory(mapManifest.framesDir).delete(recursive: true);
          } catch (_) {}
        }
      }
    }
  }

  int _norm(int deg) => ((deg % 360) + 360) % 360;

  Future<void> _setRotation(bool front, int offset) async {
    final norm = _norm(offset);
    _update(() => front ? _frontOffset = norm : _backOffset = norm);
    await _cameraCommand(() => _debug.invokeMethod<void>(
        'setRotationOffset', {'front': front, 'offset': norm}));
  }

  Future<void> _setAspect(bool front, double aspect) async {
    await _cameraCommand(() => _debug.invokeMethod<void>(
        'setAspectOverride', {'front': front, 'aspect': aspect}));
  }

  Future<void> _setMirror(bool on) async {
    _updateSettings(_settings.copyWith(mirrorFront: on));
    await _cameraCommand(
        () => _debug.invokeMethod<void>('setMirrorFront', {'on': on}));
  }

  @override
  void dispose() {
    _updateStateSub?.cancel();
    _jobPoll?.cancel();
    _mapCaptureTimer?.cancel();
    _stopMapLocation();
    if (_ownsMapService) _mapService?.dispose();
    WidgetsBinding.instance.removeObserver(this);
    // Native camera commands cannot be cancelled. Wait for that command only;
    // gallery writes, model downloads and queued captions must not retain the
    // camera session after the screen is removed.
    final pending = _cameraOperation;
    _controller.removeListener(_onControllerForSheet);
    if (pending == null) {
      _controller.dispose();
    } else {
      pending.whenComplete(_controller.dispose);
    }
    _revision.dispose();
    _sheetController.dispose();
    super.dispose();
  }

  Widget _rotationRow(String label, bool front, int offset) {
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 4,
      children: [
        Text(label),
        IconButton(
          tooltip: 'Rotate $label left',
          icon: const Icon(Icons.rotate_left),
          onPressed: () =>
              _guard(() => _setRotation(front, offset - 90), 'Rotation'),
        ),
        Text('$offset°'),
        IconButton(
          tooltip: 'Rotate $label right',
          icon: const Icon(Icons.rotate_right),
          onPressed: () =>
              _guard(() => _setRotation(front, offset + 90), 'Rotation'),
        ),
        for (final d in const [0, 90, 180, 270])
          ChoiceChip(
            label: Text('$d°'),
            selected: offset == d,
            onSelected: (_) => _guard(() => _setRotation(front, d), 'Rotation'),
          ),
      ],
    );
  }

  Widget _aspectRow(String label, bool front, double aspect) {
    return Row(
      children: [
        SizedBox(width: 110, child: Text(label)),
        Expanded(
          child: Slider(
            min: 0,
            max: 2,
            divisions: 40,
            label: aspect == 0 ? 'auto' : aspect.toStringAsFixed(2),
            value: aspect,
            onChanged: (v) => _queueAspect(front, v),
          ),
        ),
        SizedBox(
          width: 52,
          child: Text(
            aspect == 0 ? 'auto' : aspect.toStringAsFixed(2),
            textAlign: TextAlign.right,
          ),
        ),
      ],
    );
  }

  Widget _debugPanel() {
    return Theme(
      data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        title: const Text('Debug tuning'),
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.only(bottom: 8),
        children: [
          _rotationRow('Front rot', true, _frontOffset),
          _rotationRow('Back rot', false, _backOffset),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text('Mirror front'),
            value: _settings.mirrorFront,
            onChanged: (v) => _guard(() => _setMirror(v), 'Mirror'),
          ),
          _aspectRow('Front aspect', true, _frontAspect),
          _aspectRow('Back aspect', false, _backAspect),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: () => _guard(() async {
                _pendingAspects.clear();
                _update(() {
                  _frontAspect = 0;
                  _backAspect = 0;
                });
                await _setAspect(true, 0);
                if (!mounted) return;
                await _setAspect(false, 0);
              }, 'Reset aspect'),
              child: const Text('Reset aspect → auto'),
            ),
          ),
        ],
      ),
    );
  }

  // One GlobalKey per Settings section, so a bottom-menu tap can open the
  // dialog scrolled to that section (issue #20).
  final Map<SettingsSection, GlobalKey> _sectionKeys = {
    for (final section in SettingsSection.values) section: GlobalKey(),
  };

  void _sheet(
      String title, List<Widget> Function(_SheetControllerState) contents,
      {SettingsSection? initialSection}) {
    // Scroll to the requested section once, when the sheet opens.
    var scrolled = false;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: const Color(0xFF19181F),
      builder: (sheetContext) {
        if (initialSection != null && !scrolled) {
          scrolled = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            final sectionContext = _sectionKeys[initialSection]?.currentContext;
            if (sectionContext != null) {
              Scrollable.ensureVisible(sectionContext,
                  alignment: 0.0, duration: const Duration(milliseconds: 200));
            }
          });
        }
        return SafeArea(
          top: false,
          child: FractionallySizedBox(
            heightFactor: .85,
            child: AnimatedBuilder(
              // Issue #86: _revision only. The camera controller used
              // to be merged in here, and it notifies ~2x/s on stats
              // ticks — rebuilding this whole sheet continuously and
              // blocking uiautomator idle. The rows that need
              // controller state listen to _sheetController below,
              // which fires only when isRecording / isInitialized /
              // errorMessage changes.
              animation: _revision,
              builder: (context, _) => Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 8, 8, 0),
                    child: Row(children: [
                      Expanded(
                          child: Text(title,
                              style: Theme.of(context).textTheme.titleLarge)),
                      IconButton(
                          tooltip: 'Close $title',
                          onPressed: () => Navigator.pop(sheetContext),
                          icon: const Icon(Icons.close)),
                    ]),
                  ),
                  Expanded(
                      child: ValueListenableBuilder<_SheetControllerState>(
                    valueListenable: _sheetController,
                    builder: (context, value, _) {
                      // Issue #86 probe counter: counts sheet-content
                      // rebuilds so CI can measure the rebuild rate.
                      _sheetRebuilds++;
                      debugPrint('[SHEET86] REBUILD n=$_sheetRebuilds');
                      return ListView(
                        padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
                        children: contents(value),
                      );
                    },
                  )),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _sectionHeader(SettingsSection section) => Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 4),
        child: Text(section.title,
            key: _sectionKeys[section],
            style: Theme.of(context)
                .textTheme
                .titleMedium
                ?.copyWith(fontWeight: FontWeight.w800)),
      );

  /// The one Settings dialog (issue #20, v2): Map & compass, Front camera,
  /// Rear camera, Captions — plus the existing exposure / session / debug
  /// rows below. A bottom-menu tap opens it at that section; tapping never
  /// toggles the feature directly.
  void _settingsSheet({SettingsSection initialSection = SettingsSection.map}) =>
      _sheet(
        'Camera settings',
        (value) => [
          _sectionHeader(SettingsSection.map),
          const Text('Compass mode'),
          const Text('How the map turns as you move',
              style: TextStyle(fontSize: 12)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              for (final mode in CompassMode.values)
                ChoiceChip(
                  label: Text(mode.label),
                  selected: _settings.compassMode == mode,
                  onSelected: (_) =>
                      _updateSettings(_settings.copyWith(compassMode: mode)),
                ),
            ],
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            // Issue #294: plain name — what the user gets, not the
            // widget's name. This is the same single switch the
            // record-screen location chip writes (mapVisible).
            title: const Text('Place & map on videos'),
            subtitle: const Text(
                'Place name and map circle on the camera screen and in your videos'),
            value: _settings.mapVisible,
            onChanged: _busy
                ? null
                : (v) {
                    if (v) {
                      // Issue #294: turning the switch on is an
                      // enabling moment, same as the chip tap — one
                      // enable path ([_enableLocation] writes the
                      // switch, records the toggle sample, and fires
                      // the system ask when it was never requested).
                      unawaited(_enableLocation());
                    } else {
                      _updateSettings(_settings.copyWith(mapVisible: false));
                      // Issue #49: track sample on every map toggle.
                      _mapRecordToggle(false);
                      _stopMapLocation();
                    }
                  },
          ),
          if (_settings.mapVisible &&
              !_locationGranted &&
              _settings.locationPermissionRequested)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                    'Location permission is off, so the place & map stay hidden.'),
                TextButton(
                    onPressed: openAppSettings,
                    child: const Text('Enable location in settings')),
              ],
            ),
          // Map zoom (issue #47, D5): the same value the pinch writes.
          // Live on drag (state-only _update), saved on release
          // (_updateSettings) — the one sanctioned exception to D1.
          Text('Map zoom ${_settings.mapZoom.toStringAsFixed(1)}'),
          const Text('How close the map looks', style: TextStyle(fontSize: 12)),
          Slider(
            key: const Key('map-zoom-slider'),
            min: CameraSettings.minMapZoom,
            max: CameraSettings.maxMapZoom,
            divisions: 34,
            label: _settings.mapZoom.toStringAsFixed(1),
            value: _settings.mapZoom,
            onChanged: (v) =>
                _update(() => _settings = _settings.copyWith(mapZoom: v)),
            onChangeEnd: (v) => _updateSettings(_settings.copyWith(mapZoom: v)),
          ),
          _sectionHeader(SettingsSection.front),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Mirror selfie'),
            subtitle: const Text('Flip the front preview like a mirror'),
            value: _settings.mirrorFront,
            onChanged:
                _busy ? null : (v) => _guard(() => _setMirror(v), 'Mirror'),
          ),
          _sectionHeader(SettingsSection.rear),
          const Text('Video quality'),
          const Text('Recording resolution', style: TextStyle(fontSize: 12)),
          if (!_supports4k)
            const Text('4K is not available on this device.',
                style: TextStyle(fontSize: 12)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              ChoiceChip(
                label: const Text('1080p'),
                selected: _settings.videoQuality == DualResolution.hd1080,
                onSelected: _busy || value.isRecording
                    ? null
                    // _setVideoQuality is itself _guard-wrapped: wrapping
                    // it in another _guard here would set _busy first and
                    // make the inner guard return immediately (silent
                    // no-op, issue #20 fix round 2 / I1).
                    : (_) => _setVideoQuality(DualResolution.hd1080),
              ),
              ChoiceChip(
                label: const Text('4K'),
                selected: _settings.videoQuality == DualResolution.ultraHd2160,
                onSelected: _busy || value.isRecording || !_supports4k
                    ? null
                    // Same as 1080p above: no outer _guard (I1).
                    : (_) => _setVideoQuality(DualResolution.ultraHd2160),
              ),
            ],
          ),
          _sectionHeader(SettingsSection.captions),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Auto-captions'),
            subtitle: const Text(
                'On-device speech recognition and karaoke subtitles (alpha).'),
            value: _captions,
            onChanged: _busy || value.isRecording ? null : _toggleCaptions,
          ),
          const SizedBox(height: 8),
          const Text('Caption language'),
          const Text(
              'Auto usually works, but it can mishear a short phrase in the wrong language. Pick a language to force it.',
              style: TextStyle(fontSize: 12)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              for (final language in CaptionLanguage.values)
                ChoiceChip(
                  label: Text(language.label),
                  selected: _captionLanguage == language,
                  onSelected: _busy || value.isRecording
                      ? null
                      : (_) => _setCaptionLanguage(language),
                ),
            ],
          ),
          if (_usesBackgroundJobs) ..._backgroundJobCards(),
          if (!_usesBackgroundJobs) ...[
            const Text(
                'The speech model downloads at startup (about 160 MB on first use). Download progress is in the notification shade. Captions run on device once ready. Your original video is always kept.'),
            if (_modelError != null) ...[
              const SizedBox(height: 8),
              Text(_modelError!),
              TextButton(
                onPressed: _prepareModel,
                child: const Text('Retry'),
              ),
            ],
          ],
          // Caption processing state lives in the notification only
          // (v0.5.3): no status text, no progress bar, no queue count
          // here. The busy indicator below is for camera commands only.
          if (_busy) const LinearProgressIndicator(),
          if (!value.isInitialized)
            TextButton(
                onPressed:
                    _busy ? null : () => _guard(_bootstrap, 'Check support'),
                child: const Text('Check camera support again')),
          if (value.isInitialized) ...[
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Circular selfie'),
              subtitle: const Text('Use a circle instead of a rounded square.'),
              value: _circle,
              onChanged: _busy
                  ? null
                  : (v) => _guard(() async {
                        final previous = _circle;
                        _update(() => _circle = v);
                        try {
                          await _cameraCommand(
                              () => _controller.setLayout(_layout()));
                        } catch (_) {
                          _update(() => _circle = previous);
                          rethrow;
                        }
                      }, 'Selfie layout'),
            ),
            if (_evSupported)
              ExpansionTile(
                // Stable key (issue #20 fix round 2 / I5): the _busy
                // indicator above is inserted/removed from this
                // ListView's children, which shifts every unkeyed child
                // below it and remounts this tile collapsed mid-drag.
                // Keyed, its expanded state survives the shift.
                key: const ValueKey('exposure-tile'),
                tilePadding: EdgeInsets.zero,
                title: const Text('Exposure'),
                subtitle: Text(_evLabel(_ev)),
                children: [IgnorePointer(ignoring: _busy, child: _evRow())],
              ),
          ],
          // About StoryCam (lever 45): the sheet had no manual rate
          // or share-the-app path — the automatic review prompt is
          // quota-throttled (lever 40: at most 2 requests ever) and
          // reviews are still 0. Android only: openStoreListing on
          // iOS needs an App Store id we do not have, and the share
          // channel is native Android (iOS hides Share, §6).
          if (!Platform.isIOS) ...[
            const Padding(
              padding: EdgeInsets.only(top: 16, bottom: 4),
              child: Text('About StoryCam',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
            ),
            const Text(
                'Front & back camera at once. Captions run on-device '
                'in Russian and English. Free, no ads, no watermark.',
                style: TextStyle(fontSize: 12)),
            Wrap(
              spacing: 8,
              children: [
                TextButton(
                  key: const Key('rate-storycam'),
                  onPressed: () => unawaited(_rateStoryCam()),
                  child: const Text('Rate StoryCam'),
                ),
                TextButton(
                  key: const Key('share-storycam'),
                  onPressed: () => unawaited(_shareStoryCam()),
                  child: const Text('Share StoryCam'),
                ),
                TextButton(
                  key: const Key('privacy-policy'),
                  onPressed: () => unawaited(_openTrustLink(
                      'https://dzianisv.github.io/dual_cameras/privacy.html')),
                  child: const Text('Privacy policy'),
                ),
                TextButton(
                  key: const Key('report-problem'),
                  onPressed: () => unawaited(_openTrustLink(
                      'https://github.com/dzianisv/dual_cameras/issues')),
                  child: const Text('Report a problem'),
                ),
                TextButton(
                  key: const Key('open-source-licenses'),
                  onPressed: () => showLicensePage(
                      context: context, applicationName: 'StoryCam'),
                  child: const Text('Open-source licenses'),
                ),
              ],
            ),
          ],
          ExpansionTile(
            // Stable key, same hazard as the Exposure tile above (I5):
            // an unkeyed tile below the _busy indicator would remount
            // collapsed when the indicator is inserted or removed.
            key: const ValueKey('session-details-tile'),
            tilePadding: EdgeInsets.zero,
            title: const Text('Session details'),
            children: [
              Text(_status),
              if (_modelError != null) SelectableText(_modelError!),
              if (_error != null) SelectableText(_error!),
              if (value.errorMessage != null)
                SelectableText(value.errorMessage!),
              if (_lastFile != null) SelectableText('Original: $_lastFile'),
              if (_captionedFile != null) ...[
                SelectableText('Caption source: $_captionSourceFile'),
                SelectableText('Captioned: $_captionedFile'),
              ],
              if (_mapBurnedFile != null) ...[
                SelectableText('Map burn source: $_mapBurnedSourceFile'),
                SelectableText('Map burn: $_mapBurnedFile'),
              ],
              if (value.isInitialized)
                FittedBox(
                    fit: BoxFit.scaleDown,
                    child: DualCameraStatsOverlay(_controller)),
            ],
          ),
          if (value.isInitialized)
            // Stable key, same hazard as the Exposure tile (I5, issue
            // #25): the _busy indicator above is inserted/removed from
            // this ListView's children, which shifts every unkeyed child
            // below it and remounts it collapsed. The key must sit on
            // this IgnorePointer — the direct ListView child — not on
            // the ExpansionTile inside _debugPanel(): the wrapper is
            // what shifts, so a key on the tile alone does not survive
            // the shift (verified: the re-query test fails with only
            // the tile keyed). Keyed, the tile's expanded state survives.
            IgnorePointer(
                key: const ValueKey('debug-tuning-panel'),
                ignoring: _busy,
                child: _debugPanel()),
        ],
        initialSection: initialSection,
      );

  Future<void> _record() {
    if (_busy) {
      // The shutter stays enabled while busy (v0.5.2): queue the tap and
      // say so at once instead of dropping it silently. Fired from
      // `_perform`'s finally once the lock frees.
      _pendingRecord = true;
      _update(() => _status = 'Please wait…');
      return Future<void>.value();
    }
    return _guard(() async {
      if (_controller.value.isRecording) {
        await _stop();
      } else {
        _mapRecordCallAt = DateTime.now();
        await _cameraCommand(_controller.startRecording);
        // Issue #49: start the 2 fps map snapshot tick.
        unawaited(_mapStartCapture());
        Analytics.recordStarted(
            captionsOn: _captions, captionLanguage: _captionLanguage.code);
        _update(() {
          _status = 'Recording your story';
        });
      }
    }, 'Recording');
  }

  Future<void> _photo() => _guard(() async {
        final file = await _brandSavedMediaPath(
            await _cameraCommand(_controller.takePhoto));
        _lastFile = file;
        await Gal.putImage(file, album: 'StoryCam');
        _update(() => _status = 'Photo saved to gallery');
      }, 'Photo');

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<DualCameraValue>(
      valueListenable: _controller,
      builder: (context, value, _) {
        final ready = value.isInitialized && !_busy;
        final status = [
          if (value.errorMessage != null)
            'Camera error. See settings for details.'
          else
            _status,
          if (value.thermal != ThermalLevel.nominal)
            'Thermal: ${value.thermal.name}',
          if (_visibleJobError != null) _visibleJobError!,
        ].join('\n');
        return StoryCamera(
          preview: DualCameraPreview(
            _controller,
            placeholder: LayoutBuilder(builder: (context, constraints) {
              return Center(
                  child: SingleChildScrollView(
                primary: false,
                padding: const EdgeInsets.all(24),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.camera_outlined,
                      size: 44, color: Colors.white54),
                  if (constraints.maxHeight > 240) ...[
                    const SizedBox(height: 12),
                    const Text('Every story has two sides',
                        textAlign: TextAlign.center),
                  ],
                ]),
              ));
            }),
          ),
          initialized: value.isInitialized,
          recording: value.isRecording,
          busy: _busy,
          status: status,
          onCapture: value.isInitialized
              ? _record
              : (_caps?.isSupported ?? false)
                  ? (_permissionPermanentlyDenied
                      ? () => unawaited(openAppSettings())
                      : _start)
                  : null,
          onPhoto: ready ? _photo : null,
          onSwap: ready ? _swapPrimary : null,
          onSettings: () => _settingsSheet(),
          // Map circle (issue #20): only when the circle is on AND the
          // location permission was granted. No position yet = plain
          // disc + N arrow. Issue #294: a denial no longer hides the
          // slot silently — the placeholder below says the map is off
          // and offers the enable action in place (still no crash, no
          // repeated prompt).
          // Issue #49: the 2 fps snapshot tick captures the circle
          // for the burn. Issue #302: the RepaintBoundary (stable
          // State key, N-H) wraps ONLY the circle inside MapCircle —
          // wrapping the whole Column made snapshots non-square and
          // squashed the burned disc.
          // Location chip (issue #294): always on the record screen,
          // under the title — the state (on / off / turn on location)
          // and the enable action in one visible place.
          // No place name on the chip: the name renders exactly once,
          // in the place pill under the map circle below.
          locationChip: LocationChip(
            state: _locationChipState,
            onTap: (_busy || value.isRecording) ? null : _onLocationChipTap,
          ),
          mapCircle: _settings.mapVisible && _locationGranted
              ? MapCircle(
                  position: _position,
                  headingDeg: _heading,
                  mode: _settings.compassMode,
                  zoom: _settings.mapZoom,
                  placeName: _placeName,
                  onZoomChanged: (z) =>
                      _updateSettings(_settings.copyWith(mapZoom: z)),
                  // No tile fetches under `flutter test` (hermetic; the
                  // disc + dot + N arrow still render).
                  showTiles: Platform.environment['FLUTTER_TEST'] != 'true',
                  boundaryKey: _mapBoundaryKey,
                )
              : _settings.mapVisible
                  // Issue #294: the feature is on but location is
                  // unavailable — the map slot says so in place, with
                  // the enable action right there, instead of silently
                  // showing nothing. Preview-only like the circle: it
                  // is outside the burn boundary, so it never lands in
                  // a recorded video.
                  ? MapOffPlaceholder(
                      onTap: (_busy || value.isRecording)
                          ? null
                          : _onLocationChipTap,
                    )
                  : null,
          // Lens pills (issue #20): only the active camera's probed
          // lenses; hidden before init (nothing probed yet). The pills
          // stay enabled while busy (issue #48): a tap that lands
          // mid-command queues instead of vanishing silently.
          lensPills: value.isInitialized
              ? LensPills(
                  lenses: _primaryFront ? _lensesFront : _lensesRear,
                  selectedRatio: (_primaryFront
                          ? _settings.frontLens
                          : _settings.rearLens) ??
                      1.0,
                  onSelected: _setLens,
                )
              : null,
          // Filter slider (issue #20): over the video, above the record
          // button. Disabled until the camera is ready.
          filterSlider: FilterSlider(
            selected: _settings.filter,
            onSelected: _setFilter,
            enabled: ready,
          ),
          // Bottom text menu (issue #20): tap opens Settings at the
          // section, never a direct toggle.
          bottomMenu: CameraBottomMenu(
            // Issue #294: the word shows the state at a glance — its
            // documented meaning is "the location circle is shown", so
            // it follows the effective state, not the switch alone: a
            // denied permission no longer renders as a bold "on" while
            // no map exists.
            mapOn: _settings.mapVisible && _locationGranted,
            frontPrimary: _primaryFront,
            captionsOn: _captions,
            onMap: () => _settingsSheet(initialSection: SettingsSection.map),
            onFront: () =>
                _settingsSheet(initialSection: SettingsSection.front),
            onRear: () => _settingsSheet(initialSection: SettingsSection.rear),
            onCaptions: () =>
                _settingsSheet(initialSection: SettingsSection.captions),
            onSettings: () => _settingsSheet(),
          ),
          // Last-video thumbnail (issue #50): only once a video is saved
          // and no command is in flight — hidden before any recording,
          // while recording, and while _busy (e.g. Gal.putVideo still in
          // flight in _stop). Appears on the rebuild after _perform's
          // finally clears _busy. Tapping it opens the Open / Delete /
          // Share menu (_showLastVideoMenu); _shareVideo stays — it is
          // now called from the menu.
          onLastVideoTap: (!_busy && !value.isRecording && _lastVideo != null)
              ? _showLastVideoMenu
              : null,
          lastVideoThumb: _lastVideoThumb,
        );
      },
    );
  }
}

/// One native `deleteVideo` result (issue #50): what the native side
/// deleted for one file. `cancelled` means the user declined the system
/// confirmation — nothing was deleted (the gallery row is deleted before
/// the cache file, so a cancel lands before any delete).
class _DeleteResult {
  const _DeleteResult({
    required this.cacheDeleted,
    required this.galleryDeleted,
    required this.cancelled,
  });

  final bool cacheDeleted;
  final bool galleryDeleted;
  final bool cancelled;
}
