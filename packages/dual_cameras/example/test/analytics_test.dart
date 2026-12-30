import 'dart:async';
import 'dart:io';

import 'package:dual_cameras_example/analytics.dart';
import 'package:dual_cameras_example/main.dart';
import 'package:dual_cameras_platform_interface/dual_cameras_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'widget_test.dart' as wt;

void main() {
  // The no-key tests assume `flutter test` runs without
  // --dart-define POSTHOG_API_KEY (true in CI). If a key were defined,
  // the "no key" test would see a non-empty key and fail — correctly,
  // since the gating logic would then be untested.
  const testKey = 'phc_test_analytics_key';

  late Directory stateDir;
  late List<(String, Map<String, Object>)> seen;

  setUp(() {
    Analytics.resetForTest();
    stateDir = Directory.systemTemp.createTempSync('analytics_test_');
    seen = [];
  });

  tearDown(() {
    Analytics.resetForTest();
    if (stateDir.existsSync()) stateDir.deleteSync(recursive: true);
  });

  Future<void> initForTest({
    Future<void> Function(String apiKey)? initializer,
    void Function(String event, Map<String, Object> properties)? sink,
    String installSource = 'unknown',
    bool resolveInstallReferrer = true,
    Future<Map<String, Object?>?> Function()? installReferrerResolver,
  }) async {
    await Analytics.init(
      apiKeyOverride: testKey,
      initializer: initializer ?? (_) async {},
      versionOverride: '0.5.10+15',
      installSourceOverride: installSource,
      captureSink:
          sink ?? ((event, properties) => seen.add((event, properties))),
      documentsDirectory: () async => stateDir,
      resolveInstallReferrer: resolveInstallReferrer,
      installReferrerResolver: installReferrerResolver,
    );
  }

  File stateFile() => File('${stateDir.path}/analytics_state.json');

  List<String> eventsNamed(String name) =>
      seen.where((e) => e.$1 == name).map((e) => e.$1).toList();

  test('no key: init is a no-op and PostHog stays uninitialized', () async {
    var initializerCalls = 0;
    var resolverCalls = 0;
    await Analytics.init(
      initializer: (_) async {
        initializerCalls++;
      },
      documentsDirectory: () async => stateDir,
      installReferrerResolver: () async {
        resolverCalls++;
        return {'status': 'ok', 'utm_source': 'website'};
      },
    );
    expect(initializerCalls, 0);
    // Lever 73: no key means no referrer resolution and no state file.
    expect(resolverCalls, 0);
    expect(stateFile().existsSync(), isFalse);
    expect(Analytics.isInitialized, isFalse);
  });

  test('key present: init runs once with that key', () async {
    final seenKeys = <String>[];
    await Analytics.init(
      apiKeyOverride: testKey,
      initializer: (key) async {
        seenKeys.add(key);
      },
    );
    expect(seenKeys, [testKey]);
    expect(Analytics.isInitialized, isTrue);
  });

  test('failing initializer: init does not throw, analytics stays off',
      () async {
    await Analytics.init(
      apiKeyOverride: testKey,
      initializer: (_) async {
        throw Exception('PostHog unreachable');
      },
    );
    expect(Analytics.isInitialized, isFalse);
  });

  testWidgets('app boots with no key and analytics stays uninitialized',
      (tester) async {
    // Same harness as widget_test.dart: a fake camera platform plus the
    // permission/gallery channel mocks DemoScreen needs to mount.
    final previousPlatform = DualCamerasPlatform.instance;
    final fake = wt.FakeCamera();
    final model = wt.FakeModelManager();
    DualCamerasPlatform.instance = fake;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('flutter.baseflow.com/permissions/methods'),
            (call) async {
      // Issue #46: _start checks status before requesting — see
      // widget_test.dart setUp for why this must answer
      // checkPermissionStatus. Keys are Permission values (camera=1,
      // microphone=7); anything else reads as denied.
      if (call.method == 'requestPermissions') return {1: 1, 7: 1};
      if (call.method == 'checkPermissionStatus') {
        return {1: 1, 7: 1}[call.arguments as int] ?? 0;
      }
      return null;
    });
    // Issue #46: _autoStart awaits the settings load, which reads the
    // documents directory via path_provider — an unmocked channel never
    // replies in widget tests, so the load would hang and auto-init
    // would never fire. A null reply means defaults (see widget_test).
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('gal'), (call) async {
      return null;
    });
    addTearDown(() async {
      DualCamerasPlatform.instance = previousPlatform;
      await fake.eventController.close();
    });

    await Analytics.init();
    expect(Analytics.isInitialized, isFalse);

    await tester
        .pumpWidget(DemoApp(modelManager: model, backgroundCaptions: false));
    await tester.pumpAndSettle();
    // Issue #46: the camera auto-initializes on open when permissions are
    // granted — the boot state is a live camera, not 'Open camera'.
    expect(find.byTooltip('Start recording'), findsOneWidget);
    expect(Analytics.isInitialized, isFalse);
    // No-key build writes no state file.
    expect(File('${stateDir.path}/analytics_state.json').existsSync(), isFalse);
  });

  test('capture before init is a no-op and never throws', () async {
    // No init at all: nothing to observe, just no throw.
    Analytics.capture('record_started');
    await initForTest();
    expect(Analytics.isInitialized, isTrue);
    Analytics.capture('record_started',
        properties: {'captions_on': false, 'caption_language': 'auto'});
    expect(eventsNamed('record_started'), hasLength(1));
    Analytics.resetForTest();
    Analytics.capture('record_started');
    expect(eventsNamed('record_started'), hasLength(1));
  });

  test('capture with a failing transport never throws', () async {
    await Analytics.init(
      apiKeyOverride: testKey,
      initializer: (_) async {},
      captureSink: (_, __) {
        throw Exception('transport down');
      },
    );
    expect(() => Analytics.capture('record_started'), returnsNormally);
    expect(Analytics.isInitialized, isTrue);
  });

  test('capture attaches app_version and install_source', () async {
    await initForTest();
    Analytics.capture('share_done', properties: {'captions_on': true});
    expect(seen, hasLength(1));
    expect(seen.single.$1, 'share_done');
    expect(seen.single.$2['app_version'], '0.5.10+15');
    expect(seen.single.$2['install_source'], 'unknown');
    expect(seen.single.$2['captions_on'], isTrue);
    // Lever 73: unattributed events carry no campaign keys at all.
    expect(seen.single.$2.containsKey('install_utm_source'), isFalse);
    expect(seen.single.$2.containsKey('install_utm_medium'), isFalse);
    expect(seen.single.$2.containsKey('install_utm_campaign'), isFalse);
  });

  test('model_download_failed carries http_status only when provided',
      () async {
    await initForTest();
    Analytics.modelDownloadFailed(reason: 'server', httpStatus: 503);
    Analytics.modelDownloadFailed(reason: 'storage');
    expect(eventsNamed('model_download_failed'), hasLength(2));
    expect(seen[0].$2['reason'], 'server');
    expect(seen[0].$2['http_status'], 503);
    expect(seen[1].$2['reason'], 'storage');
    expect(seen[1].$2.containsKey('http_status'), isFalse);
  });

  test('app_open reports first_open once, then false', () async {
    await initForTest();
    await Analytics.appOpen();
    await Analytics.appOpen();
    expect(eventsNamed('app_open'), hasLength(2));
    expect(seen[0].$2['first_open'], isTrue);
    expect(seen[1].$2['first_open'], isFalse);
    // Lever 73: non-Play install reports not_play, no campaign keys.
    expect(seen[0].$2['install_referrer_status'], 'not_play');
    expect(seen[0].$2.containsKey('install_utm_source'), isFalse);
    // Persisted: a fresh init over the same state dir still says false.
    Analytics.resetForTest();
    await initForTest();
    await Analytics.appOpen();
    expect(eventsNamed('app_open'), hasLength(3));
    expect(seen[2].$2['first_open'], isFalse);
  });

  test('core_action_repeat fires on the 2nd recording, not the 1st', () async {
    await initForTest();
    await Analytics.coreActionDone(captionsOn: true, captionLanguage: 'ru');
    expect(eventsNamed('core_action_done'), hasLength(1));
    expect(eventsNamed('core_action_repeat'), isEmpty);
    await Analytics.coreActionDone(captionsOn: true, captionLanguage: 'ru');
    expect(eventsNamed('core_action_done'), hasLength(2));
    expect(eventsNamed('core_action_repeat'), hasLength(1));
    expect(seen.last.$2['recording_number'], 2);
    expect(seen.last.$2['caption_language'], 'ru');
    // Persisted: a fresh init over the same state dir counts 3.
    Analytics.resetForTest();
    await initForTest();
    await Analytics.coreActionDone(captionsOn: false, captionLanguage: '');
    expect(eventsNamed('core_action_repeat'), hasLength(2));
    expect(seen.last.$2['recording_number'], 3);
    expect(seen.last.$2['caption_language'], 'auto');
  });


  // Lever 73 (issue #139): Play install-referrer attribution.
  group('install referrer', () {
    test('sanitization: only allowlisted fields reach events and disk',
        () async {
      // (channel result, expected install_utm_* fields, dropped values
      // that must appear nowhere in the persisted state file)
      final cases = <(Map<String, Object?>, Map<String, Object>, List<String>)>[
        (
          {
            'status': 'ok',
            'utm_source': 'website',
            'utm_medium': 'cta',
            'utm_campaign': 'offline-captions-russian-english',
            'gclid': 'gclid-secret-123',
          },
          {
            'install_utm_source': 'website',
            'install_utm_medium': 'cta',
            'install_utm_campaign': 'offline-captions-russian-english',
          },
          ['gclid-secret-123', 'gclid'],
        ),
        (
          {'status': 'ok', 'utm_source': 'share', 'utm_medium': 'video'},
          {'install_utm_source': 'share', 'install_utm_medium': 'video'},
          [],
        ),
        (
          {
            'status': 'ok',
            'utm_source': 'evil-source',
            'utm_medium': 'evil-medium',
            'utm_campaign': 'evil-campaign',
          },
          {},
          ['evil-source', 'evil-medium', 'evil-campaign'],
        ),
        (
          {
            'status': 'ok',
            'utm_source': 'website',
            'utm_medium': 'bogus-medium',
            'utm_campaign': '404',
          },
          {'install_utm_source': 'website', 'install_utm_campaign': '404'},
          ['bogus-medium'],
        ),
        (
          {
            'status': 'ok',
            'utm_source': 123,
            'utm_medium': true,
            'utm_campaign': null,
          },
          {},
          [],
        ),
        (
          {
            'status': 'ok',
            'utm_source': 'Website',
            'utm_medium': ' cta',
            'utm_campaign': 'Home',
          },
          {},
          ['Website', 'Home'],
        ),
        (
          {
            'status': 'ok',
            'utm_source': 'website',
            'utm_campaign': 'a' * 100,
          },
          {'install_utm_source': 'website'},
          ['a' * 100],
        ),
      ];
      for (final (result, expected, dropped) in cases) {
        Analytics.resetForTest();
        seen.clear();
        if (stateFile().existsSync()) stateFile().deleteSync();
        await initForTest(
          installSource: 'play',
          installReferrerResolver: () async => result,
        );
        await Analytics.appOpen();
        final open = seen.single.$2;
        expect(
          open['install_referrer_status'],
          expected.isEmpty ? 'organic_or_untagged' : 'attributed',
          reason: '$result',
        );
        for (final key in [
          'install_utm_source',
          'install_utm_medium',
          'install_utm_campaign',
        ]) {
          expect(open[key], expected[key], reason: '$result $key');
        }
        final persisted = stateFile().readAsStringSync();
        for (final value in dropped) {
          expect(persisted.contains(value), isFalse,
              reason: '$value persisted for $result');
        }
      }
      // Unknown channel status is a transient error: pending, no
      // fields, one attempt consumed.
      Analytics.resetForTest();
      seen.clear();
      if (stateFile().existsSync()) stateFile().deleteSync();
      await initForTest(
        installSource: 'play',
        installReferrerResolver: () async =>
            {'status': 'weird_status', 'utm_source': 'website'},
      );
      await Analytics.appOpen();
      expect(seen.single.$2['install_referrer_status'], 'pending');
      expect(seen.single.$2.containsKey('install_utm_source'), isFalse);
      expect(stateFile().readAsStringSync(),
          contains('"install_referrer_attempts":1'));
    });

    test('persistence and terminal semantics, hand-edited state scrubbed',
        () async {
      var resolverCalls = 0;
      Future<Map<String, Object?>?> attributed() async {
        resolverCalls++;
        return {
          'status': 'ok',
          'utm_source': 'website',
          'utm_medium': 'qr',
          'utm_campaign': 'home',
        };
      }

      await initForTest(
          installSource: 'play', installReferrerResolver: attributed);
      await Analytics.appOpen();
      expect(seen.last.$2['install_referrer_status'], 'attributed');
      expect(seen.last.$2['install_utm_medium'], 'qr');
      expect(resolverCalls, 1);

      // Fresh init over the same state dir: campaign attaches from
      // disk, resolver never called again.
      Analytics.resetForTest();
      seen.clear();
      await initForTest(
          installSource: 'play', installReferrerResolver: attributed);
      await Analytics.appOpen();
      expect(resolverCalls, 1);
      expect(seen.single.$2['install_referrer_status'], 'attributed');
      expect(seen.single.$2['install_utm_source'], 'website');
      expect(seen.single.$2['install_utm_campaign'], 'home');

      // Organic and unsupported are terminal the same way.
      for (final (result, status) in <(Map<String, Object?>, String)>[
        ({'status': 'ok'}, 'organic_or_untagged'),
        ({'status': 'feature_not_supported'}, 'unsupported'),
      ]) {
        Analytics.resetForTest();
        seen.clear();
        stateFile().deleteSync();
        var calls = 0;
        Future<Map<String, Object?>?> resolver() async {
          calls++;
          return result;
        }

        await initForTest(
            installSource: 'play', installReferrerResolver: resolver);
        await Analytics.appOpen();
        expect(seen.last.$2['install_referrer_status'], status);
        expect(seen.last.$2.containsKey('install_utm_source'), isFalse);
        Analytics.resetForTest();
        seen.clear();
        await initForTest(
            installSource: 'play', installReferrerResolver: resolver);
        await Analytics.appOpen();
        expect(calls, 1, reason: '$status must be terminal');
        expect(seen.single.$2['install_referrer_status'], status);
      }

      // Hand-edited state: non-allowlisted fields attach nothing on
      // load and are scrubbed from the file on the next save; the
      // one valid field survives.
      Analytics.resetForTest();
      seen.clear();
      stateFile().writeAsStringSync(
        '{"recordings_completed":0,"first_open_seen":true,'
        '"install_utm_source":"evil-source","install_utm_medium":"cta",'
        '"install_utm_campaign":"not-a-slug",'
        '"install_referrer_status":"attributed",'
        '"install_referrer_attempts":1}',
      );
      var handEditedCalls = 0;
      await initForTest(
        installSource: 'play',
        installReferrerResolver: () async {
          handEditedCalls++;
          return {'status': 'ok'};
        },
      );
      await Analytics.appOpen();
      expect(handEditedCalls, 0);
      expect(seen.single.$2.containsKey('install_utm_source'), isFalse);
      expect(seen.single.$2['install_utm_medium'], 'cta');
      expect(seen.single.$2.containsKey('install_utm_campaign'), isFalse);
      final scrubbed = stateFile().readAsStringSync();
      expect(scrubbed.contains('evil-source'), isFalse);
      expect(scrubbed.contains('not-a-slug'), isFalse);
      expect(scrubbed.contains('"install_utm_medium":"cta"'), isTrue);
    });

    test('retry cap: transient retries, then terminal unavailable',
        () async {
      var resolverCalls = 0;
      Future<Map<String, Object?>?> unavailable() async {
        resolverCalls++;
        return {'status': 'service_unavailable'};
      }

      for (var launch = 1; launch <= 5; launch++) {
        Analytics.resetForTest();
        seen.clear();
        await initForTest(
            installSource: 'play', installReferrerResolver: unavailable);
        await Analytics.appOpen();
        expect(resolverCalls, launch);
        expect(
          seen.single.$2['install_referrer_status'],
          launch < 5 ? 'pending' : 'unavailable',
          reason: 'launch $launch',
        );
        expect(stateFile().readAsStringSync(),
            contains('"install_referrer_attempts":$launch'));
      }
      // Sixth launch: terminal, resolver not called.
      Analytics.resetForTest();
      seen.clear();
      await initForTest(
          installSource: 'play', installReferrerResolver: unavailable);
      await Analytics.appOpen();
      expect(resolverCalls, 5);
      expect(seen.single.$2['install_referrer_status'], 'unavailable');

      // A resolver that throws (the default resolver's timeout lands
      // here too) still consumes the pre-persisted attempt.
      Analytics.resetForTest();
      seen.clear();
      stateFile().deleteSync();
      await initForTest(
        installSource: 'play',
        installReferrerResolver: () async =>
            throw TimeoutException('channel timed out'),
      );
      await Analytics.appOpen();
      expect(seen.single.$2['install_referrer_status'], 'pending');
      expect(stateFile().readAsStringSync(),
          contains('"install_referrer_attempts":1'));

      // Crash case: attempts already at cap with no terminal status
      // persists and reports unavailable, resolver never called.
      Analytics.resetForTest();
      seen.clear();
      stateFile().writeAsStringSync(
        '{"recordings_completed":0,"first_open_seen":true,'
        '"install_referrer_attempts":5}',
      );
      var crashCalls = 0;
      await initForTest(
        installSource: 'play',
        installReferrerResolver: () async {
          crashCalls++;
          return {'status': 'ok', 'utm_source': 'website'};
        },
      );
      await Analytics.appOpen();
      expect(crashCalls, 0);
      expect(seen.single.$2['install_referrer_status'], 'unavailable');
      expect(stateFile().readAsStringSync(),
          contains('"install_referrer_status":"unavailable"'));
    });

    test('precedence, campaign on all events, background shape', () async {
      await initForTest(
        installSource: 'play',
        installReferrerResolver: () async => {
          'status': 'ok',
          'utm_source': 'website',
          'utm_medium': 'cta',
          'utm_campaign': 'home',
        },
      );
      await Analytics.appOpen();
      // Caller properties cannot spoof reserved keys.
      Analytics.capture('share_done', properties: {
        'app_version': 'spoofed',
        'install_source': 'spoofed',
        'install_utm_source': 'share',
        'install_utm_campaign': 'privacy',
      });
      final spoof = seen.last.$2;
      expect(spoof['app_version'], '0.5.10+15');
      expect(spoof['install_source'], 'play');
      expect(spoof['install_utm_source'], 'website');
      expect(spoof['install_utm_campaign'], 'home');

      Analytics.recordStarted(captionsOn: false, captionLanguage: '');
      await Analytics.coreActionDone(captionsOn: false, captionLanguage: '');
      Analytics.captionsDone(
          wordCount: 3, language: 'ru', captionLanguage: 'ru');
      Analytics.shareDone(captionsOn: false);
      Analytics.modelReady(cached: true);
      Analytics.modelDownloadFailed(reason: 'server', httpStatus: 503);
      for (final (event, properties) in seen) {
        expect(properties['install_utm_source'], 'website',
            reason: event);
        expect(properties['install_utm_medium'], 'cta', reason: event);
        expect(properties['install_utm_campaign'], 'home', reason: event);
      }
      expect(
        seen
            .firstWhere((e) => e.$1 == 'model_download_failed')
            .$2['install_utm_campaign'],
        'home',
      );

      // Background shape: init(resolveInstallReferrer: false) over
      // the persisted state attaches the campaign, never calls the
      // resolver, and never writes referrer state.
      final before = stateFile().readAsStringSync();
      Analytics.resetForTest();
      seen.clear();
      var backgroundCalls = 0;
      await initForTest(
        installSource: 'play',
        resolveInstallReferrer: false,
        installReferrerResolver: () async {
          backgroundCalls++;
          return {'status': 'ok', 'utm_source': 'share'};
        },
      );
      Analytics.captionsDone(
        wordCount: 3,
        language: 'ru',
        captionLanguage: 'ru',
        job: 'background',
      );
      expect(backgroundCalls, 0);
      expect(seen.single.$1, 'captions_done');
      expect(seen.single.$2['job'], 'background');
      expect(seen.single.$2['install_utm_source'], 'website');
      expect(seen.single.$2['install_utm_campaign'], 'home');
      expect(stateFile().readAsStringSync(), before);
    });
  });

  group('hook firing (capture sink)', () {
    late wt.FakeCamera fake;
    late wt.FakeModelManager model;
    late DualCamerasPlatform previousPlatform;

    setUp(() {
      previousPlatform = DualCamerasPlatform.instance;
      fake = wt.FakeCamera();
      model = wt.FakeModelManager();
      DualCamerasPlatform.instance = fake;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('flutter.baseflow.com/permissions/methods'),
              (call) async {
        // Issue #46: _start checks status before requesting — see
        // widget_test.dart setUp for why this must answer
        // checkPermissionStatus. Keys are Permission values (camera=1,
        // microphone=7); anything else reads as denied.
        if (call.method == 'requestPermissions') return {1: 1, 7: 1};
        if (call.method == 'checkPermissionStatus') {
          return {1: 1, 7: 1}[call.arguments as int] ?? 0;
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
        return null;
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('dual_cameras_example/share'),
              (call) async => null);
    });

    tearDown(() async {
      DualCamerasPlatform.instance = previousPlatform;
      await fake.eventController.close();
    });

    Future<void> openCamera(WidgetTester tester) async {
      await tester
          .pumpWidget(DemoApp(modelManager: model, backgroundCaptions: false));
      await tester.pumpAndSettle();
      // Issue #46: the camera auto-initializes on open — no tap.
      expect(find.byTooltip('Start recording'), findsOneWidget);
      expect(find.text('Ready to tell your story'), findsOneWidget);
    }

    // Lever 73: coreActionDone completes through Analytics' serialized
    // state-write queue, and the stop flow's real dart:io rename /
    // gallery save only completes on the real event loop, so the hook
    // can land after pumpAndSettle returns. Flush real-async turns
    // until the expected core_action_done events have landed, then
    // settle (PR #252 pattern). Assertions stay unchanged and still
    // fail if the event never lands.
    Future<void> flushCoreActionDone(WidgetTester tester, int count) async {
      for (var i = 0;
          eventsNamed('core_action_done').length < count && i < 50;
          i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump();
      }
      await tester.pumpAndSettle();
    }

    testWidgets('model_ready fires when the model loads (cached)',
        (tester) async {
      await initForTest();
      await openCamera(tester);
      // _prepareModel runs at startup; the fake reports no intermediate
      // progress, so the model counts as cached.
      expect(eventsNamed('model_ready'), hasLength(1));
      expect(seen.single.$2['cached'], isTrue);
      expect(seen.single.$2['app_version'], '0.5.10+15');
      expect(tester.takeException(), isNull);
    });

    testWidgets('model_download_failed fires with a reason code',
        (tester) async {
      model.fail = true;
      await initForTest();
      await openCamera(tester);
      expect(eventsNamed('model_download_failed'), hasLength(1));
      expect(seen.single.$2['reason'], 'download');
      expect(eventsNamed('model_ready'), isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('record, stop, repeat and share fire at their hooks',
        (tester) async {
      await initForTest();
      await openCamera(tester);
      expect(eventsNamed('model_ready'), hasLength(1));

      await tester.tap(find.byTooltip('Start recording'));
      await tester.pumpAndSettle();
      expect(eventsNamed('record_started'), hasLength(1));
      // Issue #285: captions are off by default.
      expect(seen.last.$2['captions_on'], isFalse);
      expect(seen.last.$2['caption_language'], 'auto');

      await tester.tap(find.byTooltip('Stop recording'));
      await tester.pumpAndSettle();
      await flushCoreActionDone(tester, 1);
      expect(eventsNamed('core_action_done'), hasLength(1));
      expect(eventsNamed('core_action_repeat'), isEmpty);

      // Share needs the saved file to exist on disk.
      File('/tmp/story.mp4').writeAsStringSync('fake-video');
      addTearDown(() {
        final file = File('/tmp/story.mp4');
        if (file.existsSync()) file.deleteSync();
      });
      // Issue #50: the Share button is gone — Share is a menu item
      // behind the last-video thumbnail now.
      await tester.tap(find.byKey(const Key('last-video-thumbnail')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('last-video-menu-share')));
      await tester.pumpAndSettle();
      expect(eventsNamed('share_done'), hasLength(1));

      // Second recording: the repeat event fires with number 2.
      await tester.tap(find.byTooltip('Start recording'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Stop recording'));
      await tester.pumpAndSettle();
      await flushCoreActionDone(tester, 2);
      expect(eventsNamed('record_started'), hasLength(2));
      expect(eventsNamed('core_action_done'), hasLength(2));
      expect(eventsNamed('core_action_repeat'), hasLength(1));
      expect(seen.last.$2['recording_number'], 2);
      expect(tester.takeException(), isNull);
    });
  });
}
