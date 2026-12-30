import 'dart:async';

import 'dart:convert';
import 'dart:io';

import 'package:dual_cameras_example/captions/caption_jobs.dart';
import 'package:dual_cameras_example/captions/caption_pipeline.dart';
import 'package:dual_cameras_example/main.dart';
import 'package:dual_cameras_example/map/camera_settings.dart';
import 'package:dual_cameras_example/review_prompt.dart';
import 'package:dual_cameras_platform_interface/dual_cameras_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'widget_test.dart'
    show FakeCamera, FakeMapLocationService, FakeModelManager, FakeReviewPrompt;

class FakeJobs extends CaptionJobs {
  List<CaptionJob> jobs = [];
  bool notifications = true;
  bool failOpen = false;
  bool failList = false;
  bool failEnqueue = false;
  final List<String> enqueued = [],
      enqueuedLanguages = [],
      stopped = [],
      opened = [],
      shared = [],
      retried = [];
  final List<bool> enqueuedCaptionsOn = [];
  final List<MapBurnManifest?> enqueuedManifests = [];
  Completer<void>? cancelGate;
  @override
  Future<List<CaptionJob>> list() async {
    if (failList) throw StateError('list failed');
    return List.of(jobs);
  }

  @override
  Future<bool> notificationsEnabled() async => notifications;
  @override
  Future<String> enqueue(String mp4,
      {String language = '',
      bool captionsOn = true,
      MapBurnManifest? mapManifest}) async {
    if (failEnqueue) throw StateError('enqueue failed');
    enqueued.add(mp4);
    enqueuedLanguages.add(language);
    enqueuedCaptionsOn.add(captionsOn);
    enqueuedManifests.add(mapManifest);
    return 'new-job';
  }

  @override
  Future<void> cancel(String id) async {
    stopped.add(id);
    await cancelGate?.future;
  }

  @override
  Future<void> open(String id) async {
    if (failOpen) throw StateError('open failed');
    opened.add(id);
  }

  @override
  Future<void> share(String id) async {
    shared.add(id);
  }

  @override
  Future<String?> retry(String id) async {
    retried.add(id);
    return 'retry-job';
  }
}

void main() {
  late FakeCamera camera;
  late FakeJobs jobs;
  late FakeModelManager model;
  late DualCamerasPlatform previous;
  final saved = <String>[];

  setUp(() {
    previous = DualCamerasPlatform.instance;
    camera = FakeCamera();
    DualCamerasPlatform.instance = camera;
    jobs = FakeJobs();
    model = FakeModelManager();
    saved.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('flutter.baseflow.com/permissions/methods'),
            (call) async {
      // Issue #46: _start checks status before requesting — see
      // widget_test.dart setUp for why this must answer
      // checkPermissionStatus. Keys are Permission values (camera=1,
      // microphone=7); anything else reads as denied.
      if (call.method == 'requestPermissions') {
        return {for (final value in call.arguments as List) value: 1};
      }
      if (call.method == 'checkPermissionStatus') {
        final value = call.arguments as int;
        return (value == 1 || value == 7) ? 1 : 0;
      }
      return null;
    });
    // Issue #46: _autoStart awaits the settings load (path_provider) —
    // an unmocked channel never replies in widget tests, so the load
    // would hang and auto-init would never fire (see widget_test).
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('gal'), (call) async {
      saved.add(call.method);
      return null;
    });
  });
  tearDown(() async {
    DualCamerasPlatform.instance = previous;
    await camera.eventController.close();
  });

  /// A settings store seeded with captions OFF (issue #139), for the
  /// test that exercises the toggle-on flow itself.
  CameraSettingsStore captionsOffStore() {
    final dir =
        Directory.systemTemp.createTempSync('storycam-bg-captions-off-');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/camera_settings.json').writeAsStringSync(
        jsonEncode(const CameraSettings(captionsEnabled: false).toJson()));
    return CameraSettingsStore(documentsDirectory: () async => dir);
  }

  Future<void> launch(WidgetTester tester,
      {CameraSettingsStore? cameraSettingsStore,
      ReviewPrompt? reviewPrompt,
      bool? backgroundCaptions = true,
      bool withMap = false}) async {
    await tester.pumpWidget(DemoApp(
        modelManager: model,
        captionJobs: jobs,
        backgroundCaptions: backgroundCaptions,
        cameraSettingsStore: cameraSettingsStore,
        mapLocationService: withMap ? FakeMapLocationService() : null,
        reviewPrompt: reviewPrompt));
    await tester.pumpAndSettle();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
    });
  }

  Future<void> sheet(WidgetTester tester) async {
    await tester.ensureVisible(find.byKey(const Key('menu-captions')));
    await tester.tap(find.byKey(const Key('menu-captions')));
    await tester.pumpAndSettle();
  }

  testWidgets(
      'Android defers model work to job and shows restored progress + Stop',
      (tester) async {
    // Phone-tall surface (issue #20 fix round 2 / T2): on the default
    // 800x600 surface the job card's Stop sits below the fold
    // (y=627.4), so the tap misses. Same trap the sibling
    // 'denied notifications…' test documents; same fix.
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    jobs.jobs = [
      const CaptionJob(
          id: 'one',
          state: 'running',
          stage: 'Transcribing on device',
          progress: 48)
    ];
    await launch(tester);
    expect(model.calls, 0);
    // The top banner is gone (v0.5.2): job progress lives in the Captions
    // sheet and the notification shade, not on the camera screen.
    await sheet(tester);
    expect(find.text('Transcribing on device · 48%'), findsOneWidget);
    expect(
        tester
            .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator))
            .value,
        .48);
    jobs.cancelGate = Completer<void>();
    await tester.tap(find.text('Stop'));
    await tester.pump();
    await tester.tap(find.text('Stop'));
    await tester.pump();
    expect(jobs.stopped, ['one']);
    jobs.jobs = [
      const CaptionJob(
          id: 'one', state: 'cancelling', stage: 'Stopping', progress: 48)
    ];
    jobs.cancelGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Stopping captions…'), findsOneWidget);
    expect(find.text('Stop'), findsNothing);
  });

  testWidgets(
      'unchanged job polls do not rebuild the open sheet (SHEET86)',
      (tester) async {
    // Regression: the 1 s _refreshJobs poll published its list
    // unconditionally, and _update bumps the _revision the Settings
    // sheet listens to, so the open sheet rebuilt once a second
    // (27 rebuilds in 30 s idle in the vc32 emulator gate, limit 3).
    // Fresh-but-equal job instances (what the native list payload
    // returns every poll) must not rebuild it; a real progress
    // change still must, and Stop still works.
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    // Non-const on purpose: each call is a fresh instance, like the
    // native payload, so only value equality can read as unchanged.
    CaptionJob running(int progress) => CaptionJob(
        id: 'one',
        state: 'running',
        stage: 'Transcribing on device',
        progress: progress);
    final previousDebugPrint = debugPrint;
    try {
      jobs.jobs = [running(48)];
      var rebuilds = 0;
      debugPrint = (message, {wrapWidth}) {
        if (message?.contains('[SHEET86] REBUILD') ?? false) rebuilds++;
      };
      await launch(tester);
      await sheet(tester);
      expect(find.text('Transcribing on device · 48%'), findsOneWidget);
      rebuilds = 0;
      for (var i = 0; i < 5; i++) {
        jobs.jobs = [running(48)];
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
      }
      expect(rebuilds, 0,
          reason: 'unchanged polls must not rebuild the open sheet');
      jobs.jobs = [running(49)];
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(rebuilds, greaterThan(0),
          reason: 'a real progress change still rebuilds the sheet');
      expect(find.text('Transcribing on device · 49%'), findsOneWidget);
      await tester.tap(find.text('Stop'));
      await tester.pumpAndSettle();
      expect(jobs.stopped, ['one']);
    } finally {
      // Restore in-body, not addTearDown: the framework checks
      // foundation debug vars before tearDowns run.
      debugPrint = previousDebugPrint;
    }
  });

  testWidgets(
      'stopping a captions-on map burn reads map wording, not captions',
      (tester) async {
    // Stage 4 delta Finding 1: a captions-on no-speech take in
    // its map burn (stage "Adding map to video", mapOnly not yet
    // reported) stopped by the user must read "Stopping map
    // burn…" and settle on "Map burn stopped" — captionsOn alone
    // mislabeled it as a captions stop.
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    jobs.jobs = [
      const CaptionJob(
          id: 'one',
          state: 'running',
          stage: 'Adding map to video',
          progress: 75)
    ];
    await launch(tester);
    await sheet(tester);
    expect(find.text('Adding map to video · 75%'), findsOneWidget);
    jobs.cancelGate = Completer<void>();
    await tester.tap(find.text('Stop'));
    await tester.pump();
    await tester.tap(find.text('Stop'));
    await tester.pump();
    expect(jobs.stopped, ['one']);
    // Native stop() derived the map wording from the burn stage.
    jobs.jobs = [
      const CaptionJob(
          id: 'one',
          state: 'cancelling',
          stage: 'Stopping map burn',
          progress: 75)
    ];
    jobs.cancelGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Stopping map burn…'), findsOneWidget);
    expect(find.text('Stopping captions…'), findsNothing);
    // The burn outlasts the cancel grace: the no-ack settle
    // lands on the derived terminal string.
    jobs.jobs = [
      const CaptionJob(
          id: 'one',
          state: 'cancelled',
          stage: 'Map burn stopped',
          progress: 75)
    ];
    // One poll cycle (pollJobs is declared further down this file).
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.text('Map burn stopped · original kept'), findsOneWidget);
    expect(find.text('Captions stopped · original kept'), findsNothing);
  });

  testWidgets(
      'leaving screen does not cancel native jobs; reopening restores Open/Share',
      (tester) async {
    // Phone-tall surface (issue #20 fix round 2 / T2): the job card's
    // Open/Share sit below the fold on the default 800x600 surface,
    // so the taps miss. See the sibling 'denied notifications…' test.
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    jobs.jobs = [
      const CaptionJob(
          id: 'one', state: 'running', stage: 'Adding captions', progress: 80)
    ];
    await launch(tester);
    await tester.pumpWidget(const SizedBox());
    expect(jobs.stopped, isEmpty);
    jobs.jobs = [
      const CaptionJob(
          id: 'one',
          state: 'succeeded',
          stage: 'Captions ready',
          progress: 100,
          output: '/private/result.mp4')
    ];
    await launch(tester);
    await sheet(tester);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Share'));
    await tester.pumpAndSettle();
    expect(jobs.opened, ['one']);
    expect(jobs.shared, ['one']);
  });

  testWidgets('denied notifications keep progress and Stop available in app',
      (tester) async {
    // The sheet is 85% of the viewport, and on the default 800x600 test
    // surface the job card's Stop sits 1 px below the fold (y=601) —
    // every scroll-based attempt to reach it failed: scrollUntilVisible
    // with the default finder throws (several Scrollables), with
    // find.byType(Scrollable).last and with an ancestor-scoped
    // Scrollable it silently scrolled nothing (iterations 4 and 6), and
    // ensureVisible cannot find a lazily-built ListView child at all
    // (iteration 5). Give this test a phone-tall surface instead
    // (a real phone is ~844 logical px tall; the 600 px default is the
    // artificial part), so the card is visible and the Stop taps
    // directly. The test proves the Stop action, not sheet scrolling.
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    jobs.notifications = false;
    jobs.jobs = [
      const CaptionJob(
          id: 'one', state: 'running', stage: 'Downloading model', progress: 10)
    ];
    await launch(tester);
    // v0.5.2: the top banner is gone — the "track progress here" text
    // lives in the Captions sheet's job card, not on the camera screen.
    expect(find.textContaining('Track progress and Stop here'), findsNothing);
    await sheet(tester);
    expect(find.text('Enable notifications in settings'), findsOneWidget);
    expect(find.textContaining('Jobs still run'), findsOneWidget);
    // Tap the Stop in the sheet's job card (not the one on the main
    // screen behind the sheet): scope to the Card showing this job's
    // label.
    final sheetStop = find.descendant(
      of: find.ancestor(
        of: find.textContaining('Downloading model'),
        matching: find.byType(Card),
      ),
      matching: find.text('Stop'),
    );
    await tester.tap(sheetStop);
    await tester.pumpAndSettle();
    expect(jobs.stopped, ['one']);
  });

  testWidgets('failed jobs expose useful error and explicit Retry',
      (tester) async {
    // Phone-tall surface (issue #20 fix round 2 / T2): the job card's
    // Retry sits below the fold on the default 800x600 surface.
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    jobs.jobs = [
      const CaptionJob(
          id: 'one',
          state: 'failed',
          stage: 'Failed',
          progress: 5,
          error:
              'Speech model download interrupted. Check your connection and retry.')
    ];
    await launch(tester);
    await sheet(tester);
    expect(find.textContaining('original kept'), findsWidgets);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(jobs.retried, ['one']);
  });

  testWidgets(
      'successful polling preserves action errors until an action succeeds',
      (tester) async {
    // Phone-tall surface (issue #20 fix round 2 / T2): the job card's
    // Open sits below the fold on the default 800x600 surface.
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    jobs.jobs = [
      const CaptionJob(
          id: 'one',
          state: 'succeeded',
          stage: 'Captions ready',
          progress: 100,
          output: '/result.mp4')
    ];
    jobs.failOpen = true;
    await launch(tester);
    await sheet(tester);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Close Camera settings'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    await sheet(tester);
    expect(find.textContaining('Could not complete that action'), findsWidgets);
    jobs.failOpen = false;
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Could not complete that action'), findsNothing);
  });

  testWidgets('list and notification permission failures remain handled',
      (tester) async {
    jobs.failList = true;
    // Seeded off (#139): the tap below is the toggle-on flow, which
    // requests the notification permission.
    await launch(tester, cameraSettingsStore: captionsOffStore());
    await sheet(tester);
    expect(find.textContaining('Could not load caption jobs'), findsWidgets);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('flutter.baseflow.com/permissions/methods'),
            (call) async {
      throw PlatformException(code: 'permission_request_failed');
    });
    await tester.tap(find.widgetWithText(SwitchListTile, 'Auto-captions'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
        find.textContaining('Could not request notifications'), findsWidgets);
  });

  testWidgets(
      'recordings are saved then handed to native queue without UI inference',
      (tester) async {
    await launch(tester);
    await sheet(tester);
    // Issue #285: captions are OFF by default — assert that, then
    // turn them on so the takes below enqueue caption jobs.
    expect(
        tester
            .widget<SwitchListTile>(
                find.widgetWithText(SwitchListTile, 'Auto-captions'))
            .value,
        isFalse);
    await tester.tap(find.widgetWithText(SwitchListTile, 'Auto-captions'));
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<SwitchListTile>(
                find.widgetWithText(SwitchListTile, 'Auto-captions'))
            .value,
        isTrue);
    await tester.tap(find.byTooltip('Close Camera settings'));
    await tester.pumpAndSettle();
    // Issue #46: the camera auto-initialized on open; no 'Open camera' tap.
    expect(find.byTooltip('Start recording'), findsOneWidget);
    for (var n = 0; n < 2; n++) {
      await tester.tap(find.byTooltip('Start recording'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Stop recording'));
      await tester.pumpAndSettle();
    }
    expect(saved.where((method) => method == 'putVideo').length, 2);
    expect(jobs.enqueued, ['/tmp/story.mp4', '/tmp/story.mp4']);
    // Auto by default: the enqueue call carries '' as the language.
    expect(jobs.enqueuedLanguages, ['', '']);
    expect(model.calls, 0);
    expect(camera.starts, 2);
  });

  // In-app review prompt (issue #139): in the background variant the
  // qualifying success moment is the caption burn finishing, not the
  // save that queued it. _refreshJobs diffs each 1 s poll against the
  // previous list; FakeJobs.enqueue returns 'new-job', and list()
  // returns jobs.jobs, so the tests drive the job's life by replacing
  // jobs.jobs between polls.
  Future<void> recordWithCaptions(WidgetTester tester) async {
    // Captions are OFF by default (#285): turn the switch on for
    // the caption-job flows below and assert it reads on.
    await sheet(tester);
    final tile = tester.widget<SwitchListTile>(
        find.widgetWithText(SwitchListTile, 'Auto-captions'));
    if (!tile.value) {
      await tester.tap(find.widgetWithText(SwitchListTile, 'Auto-captions'));
      await tester.pumpAndSettle();
    }
    expect(
        tester
            .widget<SwitchListTile>(
                find.widgetWithText(SwitchListTile, 'Auto-captions'))
            .value,
        isTrue);
    await tester.tap(find.byTooltip('Close Camera settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Start recording'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Stop recording'));
    await tester.pumpAndSettle();
  }

  Future<void> pollJobs(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
  }

  // Permission-request counting (Finding 5): replaces the setUp
  // permission mock with one that records every requested permission
  // value (camera=1, microphone=7, notification=17) and grants all
  // but, optionally, notifications.
  List<int> requestedPermissions = [];
  void countPermissionRequests({bool grantNotification = true}) {
    requestedPermissions = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('flutter.baseflow.com/permissions/methods'),
            (call) async {
      if (call.method == 'requestPermissions') {
        final values = (call.arguments as List).cast<int>();
        requestedPermissions.addAll(values);
        return {
          for (final value in values)
            value: (value == 17 && !grantNotification) ? 0 : 1
        };
      }
      if (call.method == 'checkPermissionStatus') {
        final value = call.arguments as int;
        return (value == 1 || value == 7) ? 1 : 0;
      }
      return null;
    });
  }

  int notificationRequests() =>
      requestedPermissions.where((value) => value == 17).length;

  // Real temp dir + channel mocks for map-capture takes (same setup
  // as the map-only test below): path_provider points at the temp
  // dir so frames dirs are real, the thumbnail channel answers, and
  // /tmp/story.mp4 exists for the save path.
  Directory installMapCaptureMocks() {
    final tempDir = Directory.systemTemp.createTempSync('storycam-bg-map-');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async {
      if (call.method == 'getTemporaryDirectory') return tempDir.path;
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'), null));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dual_cameras_example/thumbnail'),
            (call) async => base64Decode(
                'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='));
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dual_cameras_example/thumbnail'), null));
    File('/tmp/story.mp4').writeAsStringSync('fake-video');
    addTearDown(() {
      final file = File('/tmp/story.mp4');
      if (file.existsSync()) file.deleteSync();
    });
    return tempDir;
  }

  // Record one map take: start, wait for THIS take's snapshot to
  // land fully (PNG count grows past the pre-take count, newest
  // file's size stable), stop, wait for the enqueue.
  Future<void> recordMapTake(
      WidgetTester tester, Directory tempDir, int expectedEnqueues) async {
    List<File> pngs() => tempDir
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.contains('map_') && f.path.endsWith('.png'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    final before = pngs().length;
    await tester.tap(find.byTooltip('Start recording'));
    await tester.pumpAndSettle();
    // _mapStartCapture now awaits a fresh job list + real sweep IO
    // before the snapshot tick starts, and the tick is a fake-async
    // periodic timer: advance fake time each iteration (pump with a
    // duration) alongside the real-IO waits, with a generous budget.
    var stable = false;
    var lastBytes = -1;
    for (var i = 0; !stable && i < 150; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump(const Duration(milliseconds: 100));
      final files = pngs();
      if (files.length <= before) continue;
      final bytes = files.last.lengthSync();
      if (bytes > 0 && bytes == lastBytes) stable = true;
      lastBytes = bytes;
    }
    expect(stable, isTrue, reason: 'no map snapshot landed for this take');
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.pump();
    await tester.tap(find.byTooltip('Stop recording'));
    await tester.pumpAndSettle();
    for (var i = 0; jobs.enqueued.length < expectedEnqueues && i < 50; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
    }
    expect(jobs.enqueued.length, expectedEnqueues);
  }

  testWidgets(
      'background burn success requests the review once at completion, not at save',
      (tester) async {
    final review = FakeReviewPrompt();
    await launch(tester, reviewPrompt: review);
    await recordWithCaptions(tester);
    // The save only queued the job: no prompt yet, not even an
    // availability check.
    expect(jobs.enqueued, ['/tmp/story.mp4']);
    expect(review.requests, 0);
    expect(review.availabilityChecks, 0);
    jobs.jobs = [
      const CaptionJob(
          id: 'new-job',
          state: 'running',
          stage: 'Adding captions',
          progress: 80)
    ];
    await pollJobs(tester);
    expect(review.requests, 0);
    jobs.jobs = [
      const CaptionJob(
          id: 'new-job',
          state: 'succeeded',
          stage: 'Captions ready',
          progress: 100,
          output: '/tmp/story-captioned.mp4')
    ];
    await pollJobs(tester);
    expect(review.requests, 1);
    // Repeat polls of the same succeeded job never re-request.
    await pollJobs(tester);
    await pollJobs(tester);
    expect(review.requests, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'background burn failure and cancellation never request the review',
      (tester) async {
    final review = FakeReviewPrompt();
    await launch(tester, reviewPrompt: review);
    await recordWithCaptions(tester);
    expect(jobs.enqueued, ['/tmp/story.mp4']);
    jobs.jobs = [
      const CaptionJob(
          id: 'new-job',
          state: 'running',
          stage: 'Transcribing on device',
          progress: 40)
    ];
    await pollJobs(tester);
    jobs.jobs = [
      const CaptionJob(
          id: 'new-job',
          state: 'failed',
          stage: 'Failed',
          progress: 40,
          error: 'Caption burn failed.')
    ];
    await pollJobs(tester);
    expect(review.requests, 0);
    // Same rule for a cancelled job: observed active, then cancelling,
    // then cancelled — still no prompt.
    jobs.jobs = [
      ...jobs.jobs,
      const CaptionJob(
          id: 'two', state: 'running', stage: 'Adding captions', progress: 60)
    ];
    await pollJobs(tester);
    jobs.jobs = [
      jobs.jobs.first,
      const CaptionJob(
          id: 'two', state: 'cancelling', stage: 'Stopping', progress: 60)
    ];
    await pollJobs(tester);
    jobs.jobs = [
      jobs.jobs.first,
      const CaptionJob(
          id: 'two', state: 'cancelled', stage: 'Stopped', progress: 60)
    ];
    await pollJobs(tester);
    await pollJobs(tester);
    expect(review.requests, 0);
    expect(review.availabilityChecks, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'a failed background enqueue saves the original and never requests the review',
      (tester) async {
    final review = FakeReviewPrompt();
    jobs.failEnqueue = true;
    await launch(tester, reviewPrompt: review);
    await recordWithCaptions(tester);
    // The enqueue threw: the original is saved, the queue error shows,
    // and no prompt fires at save or on later polls (foreground
    // parity: a failed burn never prompts).
    expect(saved.where((method) => method == 'putVideo').length, 1);
    // The status line joins the save message and the queue error.
    expect(find.textContaining('Video saved to gallery'), findsOneWidget);
    expect(find.textContaining('Could not queue captions'), findsWidgets);
    await pollJobs(tester);
    await pollJobs(tester);
    expect(review.requests, 0);
    expect(review.availabilityChecks, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('background no-speech finish never requests the review',
      (tester) async {
    final review = FakeReviewPrompt();
    await launch(tester, reviewPrompt: review);
    await recordWithCaptions(tester);
    expect(jobs.enqueued, ['/tmp/story.mp4']);
    jobs.jobs = [
      const CaptionJob(
          id: 'new-job',
          state: 'running',
          stage: 'Transcribing on device',
          progress: 40)
    ];
    await pollJobs(tester);
    // No speech: the runner completes with the original as output and
    // noSpeech true — nothing was burned, so no prompt.
    jobs.jobs = [
      const CaptionJob(
          id: 'new-job',
          state: 'succeeded',
          stage: 'Captions ready',
          progress: 100,
          output: '/tmp/story.mp4',
          noSpeech: true)
    ];
    await pollJobs(tester);
    await pollJobs(tester);
    expect(review.requests, 0);
    expect(review.availabilityChecks, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a job already succeeded at launch never requests the review',
      (tester) async {
    final review = FakeReviewPrompt();
    jobs.jobs = [
      const CaptionJob(
          id: 'one',
          state: 'succeeded',
          stage: 'Captions ready',
          progress: 100,
          output: '/private/result.mp4')
    ];
    await launch(tester, reviewPrompt: review);
    await pollJobs(tester);
    await pollJobs(tester);
    expect(review.requests, 0);
    expect(review.availabilityChecks, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'captions off with the map on enqueues a map-only job (issue #139 flip)',
      (tester) async {
    // The flip's new leg: a map-only take (captions off, location
    // circle on) must queue a background job carrying captionsOn=false
    // + the manifest — before the flip it got no burn at all in the
    // background variant (N-F). The frames dir stays guarded while
    // the job has not succeeded, the save does not request the
    // review, and once the job succeeds the next take's stale sweep
    // may delete the dir (on device native deletes it at the
    // complete write; the sweep is the backstop).
    final review = FakeReviewPrompt();
    final tempDir = Directory.systemTemp.createTempSync('storycam-bg-maponly-');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async {
      if (call.method == 'getTemporaryDirectory') return tempDir.path;
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'), null));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dual_cameras_example/thumbnail'),
            (call) async => base64Decode(
                'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='));
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dual_cameras_example/thumbnail'), null));
    File('/tmp/story.mp4').writeAsStringSync('fake-video');
    addTearDown(() {
      final file = File('/tmp/story.mp4');
      if (file.existsSync()) file.deleteSync();
    });
    await launch(tester,
        cameraSettingsStore: captionsOffStore(),
        reviewPrompt: review,
        withMap: true);
    expect(find.byKey(const Key('map-circle')), findsOneWidget);
    await tester.tap(find.byTooltip('Start recording'));
    await tester.pumpAndSettle();
    // Snapshot capture is real async I/O: wait for the first snapshot
    // to land fully (same stability wait as the foreground map-only
    // test in widget_test.dart).
    var snapshotBytes = 0;
    var snapshotStable = false;
    for (var i = 0; !snapshotStable && i < 50; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      final files = tempDir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.contains('map_') && f.path.endsWith('.png'))
          .toList();
      final bytes = files.isEmpty ? 0 : files.first.lengthSync();
      if (bytes > 0 && bytes == snapshotBytes) snapshotStable = true;
      snapshotBytes = bytes;
    }
    expect(snapshotStable, isTrue, reason: 'no map snapshot landed');
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.pump();
    await tester.tap(find.byTooltip('Stop recording'));
    await tester.pumpAndSettle();
    for (var i = 0; jobs.enqueued.isEmpty && i < 50; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
    }
    // The map-only take queued exactly one job, captions off, with a
    // manifest naming the take's frames dir.
    expect(jobs.enqueued, ['/tmp/story.mp4']);
    expect(jobs.enqueuedCaptionsOn, [false]);
    final manifest = jobs.enqueuedManifests.single;
    expect(manifest, isNotNull);
    expect(manifest!.frames, isNotEmpty);
    expect(Directory(manifest.framesDir).existsSync(), isTrue,
        reason: 'frames dir guarded while the job is non-terminal');
    // The save only queued the burn: no review request yet.
    expect(review.requests, 0);
    // Job runs, then succeeds (map burn done): the review fires once,
    // and the frames-dir guard drops with the terminal state.
    jobs.jobs = [
      CaptionJob(
          id: 'new-job',
          state: 'running',
          stage: 'Adding map to video',
          progress: 80,
          captionsOn: false,
          mapManifest: jsonEncode(manifest.toJson()))
    ];
    await pollJobs(tester);
    expect(review.requests, 0);
    jobs.jobs = [
      CaptionJob(
          id: 'new-job',
          state: 'succeeded',
          stage: 'Map ready',
          progress: 100,
          output: '/tmp/story-map.mp4',
          captionsOn: false,
          mapManifest: jsonEncode(manifest.toJson()))
    ];
    await pollJobs(tester);
    expect(review.requests, 1);
    // Next take: the stale sweep now deletes the finished job's dir.
    await tester.tap(find.byTooltip('Start recording'));
    await tester.pumpAndSettle();
    for (var i = 0; Directory(manifest.framesDir).existsSync() && i < 50; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
    }
    expect(Directory(manifest.framesDir).existsSync(), isFalse,
        reason: 'succeeded job dir swept on the next take');
    await tester.tap(find.byTooltip('Stop recording'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'failed job frames dir survives takes for Retry; swept after success',
      (tester) async {
    // Finding 1: Retry re-queues the same manifest, so a failed
    // job's frames dir must stay guarded across later takes (the
    // old terminal-drop let the sweep delete it, and the retry
    // burned the fallback disc as a fake "Map ready"). Only success
    // releases the dir.
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final tempDir = installMapCaptureMocks();
    await launch(tester,
        cameraSettingsStore: captionsOffStore(), withMap: true);
    await recordMapTake(tester, tempDir, 1);
    final manifest = jobs.enqueuedManifests.single!;
    final framesDir = Directory(manifest.framesDir);
    expect(framesDir.existsSync(), isTrue);
    // The job fails: the dir stays guarded.
    jobs.jobs = [
      CaptionJob(
          id: 'new-job',
          state: 'failed',
          stage: 'Map burn failed',
          progress: 80,
          error: 'burn exploded',
          captionsOn: false,
          mapManifest: jsonEncode(manifest.toJson()))
    ];
    await pollJobs(tester);
    // Retry from the sheet re-queues the same job.
    await sheet(tester);
    expect(find.textContaining('Map burn failed'), findsWidgets);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(jobs.retried, ['new-job']);
    await tester.tap(find.byTooltip('Close Camera settings'));
    await tester.pumpAndSettle();
    // Next take: the stale sweep must NOT delete the failed dir.
    await recordMapTake(tester, tempDir, 2);
    expect(framesDir.existsSync(), isTrue,
        reason: 'failed job dir guarded for Retry across takes');
    expect(
        File('${framesDir.path}/map_0.png').existsSync() ||
            framesDir.listSync().isNotEmpty,
        isTrue,
        reason: 'the snapshots themselves survive for the retry burn');
    // The job succeeds: the guard drops and the next take sweeps.
    jobs.jobs = [
      CaptionJob(
          id: 'new-job',
          state: 'succeeded',
          stage: 'Map ready',
          progress: 100,
          output: '/tmp/story-map.mp4',
          captionsOn: false,
          mapManifest: jsonEncode(manifest.toJson()))
    ];
    await pollJobs(tester);
    await tester.tap(find.byTooltip('Start recording'));
    await tester.pumpAndSettle();
    for (var i = 0; framesDir.existsSync() && i < 50; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
    }
    expect(framesDir.existsSync(), isFalse,
        reason: 'succeeded job dir swept on the next take');
    await tester.tap(find.byTooltip('Stop recording'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('stale sweep skips when the fresh job list fails to load',
      (tester) async {
    // Finding 2: the sweep must await a fresh list() and skip
    // entirely when it fails — sweeping on the empty/stale cache
    // after a restart would delete a queued job's frames.
    final tempDir = installMapCaptureMocks();
    final stale = Directory('${tempDir.path}/map_frames_999')
      ..createSync(recursive: true);
    File('${stale.path}/map_0.png').writeAsBytesSync([1, 2, 3]);
    jobs.failList = true;
    await launch(tester,
        cameraSettingsStore: captionsOffStore(), withMap: true);
    await recordMapTake(tester, tempDir, 1);
    expect(stale.existsSync(), isTrue,
        reason: 'sweep skipped: the fresh list() failed');
    // Once the list loads again, the sweep reclaims the stale dir.
    jobs.failList = false;
    await recordMapTake(tester, tempDir, 2);
    expect(stale.existsSync(), isFalse,
        reason: 'sweep runs once the fresh list loads');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'notification permission is requested once at the first background enqueue',
      (tester) async {
    // Finding 5: POST_NOTIFICATIONS is requested at first use,
    // once per session. Since #285 the first use on a fresh install
    // is the captions toggle-on (recordWithCaptions below); a
    // session that never toggles (stored captions-on) is covered
    // by the same once-per-session request at the first enqueue.
    countPermissionRequests();
    await launch(tester);
    expect(notificationRequests(), 0,
        reason: 'no request before any job exists');
    await recordWithCaptions(tester);
    expect(jobs.enqueued, ['/tmp/story.mp4']);
    expect(notificationRequests(), 1,
        reason: 'first enqueue requests the permission');
    await recordWithCaptions(tester);
    expect(jobs.enqueued, ['/tmp/story.mp4', '/tmp/story.mp4']);
    expect(notificationRequests(), 1,
        reason: 'once per session, never per take');
    expect(tester.takeException(), isNull);
  });

  testWidgets('denied notification permission still enqueues background jobs',
      (tester) async {
    // Finding 5: denial is swallowed gracefully — jobs still run
    // and no error surfaces on the enqueue path.
    countPermissionRequests(grantNotification: false);
    await launch(tester);
    await recordWithCaptions(tester);
    expect(jobs.enqueued, ['/tmp/story.mp4']);
    expect(notificationRequests(), 1);
    await sheet(tester);
    expect(
        find.textContaining('Could not request notifications'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('no injected flag on the host stays foreground (default seam)',
      (tester) async {
    // The production default is Platform.isAndroid (issue #139 flip):
    // widget tests run on the host, where that is false, so a launch
    // with NO injected flag must take the foreground path — the
    // recording saves and no background job is enqueued. (The
    // injected-flag tests above cover the Android background path.)
    await launch(tester,
        backgroundCaptions: null, cameraSettingsStore: captionsOffStore());
    await tester.tap(find.byTooltip('Start recording'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Stop recording'));
    await tester.pumpAndSettle();
    expect(saved.where((method) => method == 'putVideo').length, 1);
    expect(jobs.enqueued, isEmpty);
    expect(tester.takeException(), isNull);
  });
}
