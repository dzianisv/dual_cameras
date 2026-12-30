import 'dart:convert';
import 'dart:io';

import 'package:dual_cameras_example/analytics.dart';
import 'package:dual_cameras_example/captions/background_transcriber.dart';
import 'package:dual_cameras_example/captions/caption_job_runner.dart';
import 'package:dual_cameras_example/captions/caption_jobs.dart';
import 'package:dual_cameras_example/captions/caption_models.dart';
import 'package:dual_cameras_example/captions/caption_pipeline.dart';
import 'package:dual_cameras_example/captions/model_manager.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

// Fakes for the FFI/native boundary only (see the mock-test exception
// recorded on issue #41): the real transcriber spawns a sherpa-onnx
// isolate that can never run under `flutter test`, and the pipeline
// calls native code. The fakes stand in for that boundary; the test
// still exercises the real `runCaptionJob` orchestration and the real
// `Analytics.capture` path with an injected sink.
class FakeModelManager extends ModelManager {
  int ensureCalls = 0;

  @override
  Future<WhisperModelFiles> ensureModel({
    required void Function(double progress) onProgress,
  }) async {
    ensureCalls++;
    onProgress(1);
    return const WhisperModelFiles(
      encoder: 'encoder',
      decoder: 'decoder',
      tokens: 'tokens',
      vad: 'vad',
    );
  }

  @override
  void cancel() {}
}

class FakeTranscriber extends BackgroundTranscriber {
  FakeTranscriber({
    this.words = const [
      CaptionWord(text: 'hello', start: 0, end: 0.5),
      CaptionWord(text: 'world', start: 0.5, end: 1),
    ],
    this.detectedLanguage = 'en',
    this.failTranscribe = false,
  });

  final List<CaptionWord> words;
  final String detectedLanguage;
  final bool failTranscribe;
  int transcribeCalls = 0;

  @override
  Future<TranscriptionResult> transcribe({
    required String wavPath,
    required WhisperModelFiles model,
    required void Function(double) onProgress,
    String language = '',
  }) async {
    transcribeCalls++;
    if (failTranscribe) throw StateError('transcribe exploded');
    onProgress(1);
    return TranscriptionResult(
      words: words,
      detectedLanguage: detectedLanguage,
      timingsValid: true,
    );
  }

  @override
  void cancel() {}
}

class FakePipeline extends CaptionPipeline {
  FakePipeline({this.failBurn = false});

  final bool failBurn;
  int extractCalls = 0;
  final List<(List<CaptionWord>, MapBurnManifest?)> burns = [];

  /// Whether the manifest's snapshot file existed at burn time —
  /// the retry proof (Finding 1): a retry must burn real frames,
  /// not a swept dir's fallback disc.
  final List<bool> burnFramesPresent = [];

  @override
  Future<String> extractAudio(String mp4Path) async {
    extractCalls++;
    return '/tmp/fake.wav';
  }

  @override
  Future<String> burnCaptions({
    required String mp4Path,
    required List<CaptionWord> words,
    MapBurnManifest? mapManifest,
    void Function(double fraction)? onProgress,
  }) async {
    burns.add((words, mapManifest));
    burnFramesPresent.add(mapManifest != null &&
        File('${mapManifest.framesDir}/map_0.png').existsSync());
    if (failBurn) throw StateError('burn exploded');
    return '/tmp/fake-captioned.mp4';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Mirrors test/analytics_test.dart: injected no-op initializer + capture
  // sink, no key, no network. `flutter test` runs without
  // --dart-define POSTHOG_API_KEY, so the no-key test sees the real empty
  // key and the gating logic is genuinely exercised.
  const testKey = 'phc_test_analytics_key';
  late List<(String, Map<String, Object>)> seen;
  late List<String> galSaved;
  late List<Object?> galAlbums;
  bool galFailPutVideo = false;
  // Issue #284: the worker delivers the burn natively (replace /
  // insert) when the runner calls `deliverBurned`; the mock answers
  // this verdict. 'failed' (or a throw) sends the runner down its
  // Gal fallback insert — the gal mock above then decides.
  String fakeDelivery = 'replaced';

  setUp(() {
    Analytics.resetForTest();
    seen = [];
    galSaved = [];
    galAlbums = [];
    galFailPutVideo = false;
    fakeDelivery = 'replaced';
    // Mock the `gal` channel (MethodChannelGal): `requestPermission`
    // grants, `putVideo` records the saved path. Since issue #284
    // the runner only touches Gal on its delivery fallback (native
    // delivery reported failure) — without the mock, `flutter test`
    // has no Gal plugin and a fallback leg would throw
    // MissingPluginException.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('gal'), (call) async {
      if (call.method == 'requestPermission') return true;
      if (call.method == 'putVideo') {
        if (galFailPutVideo) {
          throw PlatformException(
              code: 'save_failed', message: 'gallery unavailable');
        }
        galSaved.add((call.arguments as Map)['path'] as String);
        galAlbums.add((call.arguments as Map)['album']);
        return null;
      }
      return null;
    });
  });

  tearDown(() {
    Analytics.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('gal'), null);
  });

  Future<void> initAnalyticsForTest({
    Future<void> Function(String apiKey)? initializer,
    void Function(String event, Map<String, Object> properties)? sink,
  }) async {
    await Analytics.init(
      apiKeyOverride: testKey,
      initializer: initializer ?? (_) async {},
      versionOverride: '0.5.10+15',
      installSourceOverride: 'unknown',
      captureSink:
          sink ?? ((event, properties) => seen.add((event, properties))),
    );
  }

  /// Mock `caption_jobs` channel answering `ready` with a Russian job,
  /// recording every call. Returns the recorded calls. [readyArgs]
  /// merge over the defaults (captionsOn / mapManifest legs).
  List<MethodCall> installChannelMock(
      {Map<String, Object?> readyArgs = const {}}) {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CaptionJobs.channel, (call) async {
      calls.add(call);
      if (call.method == 'ready') {
        return {
          'mp4': '/tmp/story.mp4',
          'language': 'ru',
          'cancelled': false,
          ...readyArgs,
        };
      }
      if (call.method == 'deliverBurned') return fakeDelivery;
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CaptionJobs.channel, null));
    return calls;
  }

  Future<List<MethodCall>> runFakeJob({
    BackgroundTranscriber? transcriber,
    FakeModelManager? models,
    FakePipeline? pipeline,
    Map<String, Object?> readyArgs = const {},
  }) async {
    final calls = installChannelMock(readyArgs: readyArgs);
    await runCaptionJob(
      models: models ?? FakeModelManager(),
      transcriber: transcriber ?? FakeTranscriber(),
      pipeline: pipeline ?? FakePipeline(),
    );
    return calls;
  }

  /// A real temp frames dir + manifest JSON for the map legs (the
  /// runner must NOT delete the dir — native deletes it after the
  /// complete write persists — so the test needs a real directory
  /// to observe that it survives the runner).
  (Directory, String) mapManifestFixture() {
    final dir = Directory.systemTemp.createTempSync('storycam-mapframes-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    File('${dir.path}/map_0.png').writeAsBytesSync([1, 2, 3]);
    final manifest = MapBurnManifest(framesDir: dir.path, frames: const [
      MapBurnFrame(file: 'map_0.png', tMs: 0, mapVisible: true),
    ]);
    return (dir, jsonEncode(manifest.toJson()));
  }

  List<String> progressStages(List<MethodCall> calls) => [
        for (final call in calls.where((c) => c.method == 'progress'))
          (call.arguments as Map)['stage'] as String,
      ];

  test('Stop before ready acknowledges cancellation without preparing a model',
      () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CaptionJobs.channel, (call) async {
      calls.add(call);
      if (call.method == 'ready') return {'cancelled': true};
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CaptionJobs.channel, null));

    await runCaptionJob();

    expect(calls.map((call) => call.method), ['ready', 'cancelled']);
  });

  test('background job emits exactly one captions_done with a key', () async {
    await initAnalyticsForTest();
    final calls = await runFakeJob();

    final done = seen.where((event) => event.$1 == 'captions_done').toList();
    expect(done, hasLength(1));
    expect(done.single.$2['word_count'], 2);
    expect(done.single.$2['language'], 'en');
    expect(done.single.$2['caption_language'], 'ru');
    expect(done.single.$2['job'], 'background');
    expect(done.single.$2['app_version'], '0.5.10+15');
    expect(done.single.$2['install_source'], 'unknown');
    // The job itself completed normally.
    expect(calls.last.method, 'complete');
    expect(calls.last.arguments['path'], '/tmp/fake-captioned.mp4');
    expect(calls.last.arguments['noSpeech'], isFalse);
    // Issue #284: the burn is delivered by the worker replacing
    // the raw take's gallery row — the runner must NOT insert a
    // second gallery video itself.
    final deliver =
        calls.where((call) => call.method == 'deliverBurned').toList();
    expect(deliver, hasLength(1));
    expect(deliver.single.arguments['mp4'], '/tmp/story.mp4');
    expect(deliver.single.arguments['output'], '/tmp/fake-captioned.mp4');
    expect(galSaved, isEmpty);
  });

  test('background job emits nothing without a key', () async {
    // No Analytics.init with a key: runCaptionJob's own init() sees the
    // empty --dart-define and stays off.
    final calls = await runFakeJob();

    expect(Analytics.isInitialized, isFalse);
    expect(seen, isEmpty);
    expect(calls.last.method, 'complete');
    expect(calls.last.arguments['noSpeech'], isFalse);
  });

  test('noSpeech job emits no captions_done', () async {
    await initAnalyticsForTest();
    final calls = await runFakeJob(
      transcriber: FakeTranscriber(words: const [], detectedLanguage: ''),
    );

    expect(
      seen.where((event) => event.$1 == 'captions_done'),
      isEmpty,
    );
    expect(calls.last.method, 'complete');
    expect(calls.last.arguments['path'], '/tmp/story.mp4');
    expect(calls.last.arguments['noSpeech'], isTrue);
    // No burn, no gallery save: the original is already there.
    expect(galSaved, isEmpty);
  });

  test('analytics failure does not break the job', () async {
    // Throwing initializer: init stays off, the job still completes.
    await Analytics.init(
      apiKeyOverride: testKey,
      initializer: (_) async {
        throw Exception('PostHog unreachable');
      },
      captureSink: (event, properties) => seen.add((event, properties)),
    );
    expect(Analytics.isInitialized, isFalse);
    var calls = await runFakeJob();
    expect(calls.last.method, 'complete');
    expect(calls.last.arguments['noSpeech'], isFalse);
    expect(seen, isEmpty);

    // Throwing capture sink: the event is dropped, the job still completes.
    Analytics.resetForTest();
    await initAnalyticsForTest(
      sink: (_, __) {
        throw Exception('transport down');
      },
    );
    expect(Analytics.isInitialized, isTrue);
    calls = await runFakeJob();
    expect(calls.last.method, 'complete');
    expect(calls.last.arguments['noSpeech'], isFalse);
  });

  test('map-only job burns the map without touching the speech pipeline',
      () async {
    // Issue #139 flip: captions off + a map manifest queues a
    // map-only job. The runner must skip model/extract/transcribe,
    // burn the map, complete as a burn success, and emit no
    // captions_done. The frames dir survives the runner (Finding 1:
    // native deletes it after the complete write persists).
    await initAnalyticsForTest();
    final (dir, manifestJson) = mapManifestFixture();
    final models = FakeModelManager();
    final transcriber = FakeTranscriber();
    final pipeline = FakePipeline();
    final calls = await runFakeJob(
      models: models,
      transcriber: transcriber,
      pipeline: pipeline,
      readyArgs: {'captionsOn': false, 'mapManifest': manifestJson},
    );
    expect(models.ensureCalls, 0);
    expect(transcriber.transcribeCalls, 0);
    expect(pipeline.extractCalls, 0);
    expect(pipeline.burns, hasLength(1));
    expect(pipeline.burns.single.$1, isEmpty);
    expect(pipeline.burns.single.$2?.framesDir, dir.path);
    expect(pipeline.burns.single.$2?.frames.single.file, 'map_0.png');
    expect(progressStages(calls), contains('Adding map to video'));
    expect(progressStages(calls), isNot(contains('Adding captions to video')));
    expect(calls.last.method, 'complete');
    expect(calls.last.arguments['path'], '/tmp/fake-captioned.mp4');
    expect(calls.last.arguments['noSpeech'], isFalse);
    expect(calls.last.arguments['mapOnly'], isTrue);
    expect(seen.where((event) => event.$1 == 'captions_done'), isEmpty);
    // Issue #284: the map-only burn is delivered like every burn —
    // the worker replaces the take's gallery row with it, so the
    // recorded video carries the map and stays a single video.
    expect(
        calls.where((call) => call.method == 'deliverBurned'), hasLength(1));
    expect(galSaved, isEmpty);
    expect(dir.existsSync(), isTrue,
        reason: 'runner leaves the frames dir for native deletion '
            'after the complete write persists (Finding 1)');
  });

  test('no-speech take with a manifest burns map-only, not noSpeech', () async {
    // Foreground parity: words empty + manifest present burns the
    // map and completes noSpeech=false (the review prompt fires);
    // only words-empty WITHOUT a manifest stays noSpeech=true.
    await initAnalyticsForTest();
    final (dir, manifestJson) = mapManifestFixture();
    final pipeline = FakePipeline();
    final calls = await runFakeJob(
      transcriber: FakeTranscriber(words: const [], detectedLanguage: ''),
      pipeline: pipeline,
      readyArgs: {'captionsOn': true, 'mapManifest': manifestJson},
    );
    expect(pipeline.burns, hasLength(1));
    expect(pipeline.burns.single.$1, isEmpty);
    expect(pipeline.burns.single.$2?.framesDir, dir.path);
    expect(progressStages(calls), contains('Adding map to video'));
    expect(calls.last.method, 'complete');
    expect(calls.last.arguments['path'], '/tmp/fake-captioned.mp4');
    expect(calls.last.arguments['noSpeech'], isFalse);
    expect(calls.last.arguments['mapOnly'], isTrue);
    expect(seen.where((event) => event.$1 == 'captions_done'), isEmpty);
    expect(dir.existsSync(), isTrue,
        reason: 'runner leaves the frames dir for native (Finding 1)');
  });

  test('captions and map burn in one pass with analytics', () async {
    await initAnalyticsForTest();
    final (dir, manifestJson) = mapManifestFixture();
    final pipeline = FakePipeline();
    final calls = await runFakeJob(
      pipeline: pipeline,
      readyArgs: {'captionsOn': true, 'mapManifest': manifestJson},
    );
    expect(pipeline.burns, hasLength(1));
    expect(pipeline.burns.single.$1, hasLength(2));
    expect(pipeline.burns.single.$2?.framesDir, dir.path);
    expect(progressStages(calls), contains('Adding captions to video'));
    expect(calls.last.method, 'complete');
    expect(calls.last.arguments['noSpeech'], isFalse);
    expect(calls.last.arguments['mapOnly'], isFalse);
    expect(seen.where((event) => event.$1 == 'captions_done'), hasLength(1));
    expect(dir.existsSync(), isTrue,
        reason: 'runner leaves the frames dir for native (Finding 1)');
  });

  test('malformed manifest degrades to a captions-only burn', () async {
    final pipeline = FakePipeline();
    final calls = await runFakeJob(
      pipeline: pipeline,
      readyArgs: {'captionsOn': true, 'mapManifest': '{not json'},
    );
    expect(pipeline.burns, hasLength(1));
    expect(pipeline.burns.single.$2, isNull);
    expect(calls.last.method, 'complete');
    expect(calls.last.arguments['noSpeech'], isFalse);
  });

  test('failed burn keeps the frames dir and a retry burns real frames',
      () async {
    // Finding 1: a failed job's frames dir must survive for Retry —
    // the runner never deletes it, and the retry's burn finds the
    // snapshots (not a swept dir that would burn the fallback disc).
    final (dir, manifestJson) = mapManifestFixture();
    final failing = FakePipeline(failBurn: true);
    var calls = await runFakeJob(
      pipeline: failing,
      readyArgs: {'captionsOn': true, 'mapManifest': manifestJson},
    );
    expect(calls.last.method, 'failed');
    // Finding 4: words were being burned -> not a map-only
    // failure; native labels it a caption failure.
    expect(calls.last.arguments['mapOnly'], isFalse);
    expect(dir.existsSync(), isTrue,
        reason: 'failed job keeps its frames dir for Retry');
    expect(File('${dir.path}/map_0.png').existsSync(), isTrue);
    // Retry: the same manifest burns again, snapshots present.
    final retrying = FakePipeline();
    calls = await runFakeJob(
      pipeline: retrying,
      readyArgs: {'captionsOn': true, 'mapManifest': manifestJson},
    );
    expect(calls.last.method, 'complete');
    expect(retrying.burns.single.$2?.framesDir, dir.path);
    expect(retrying.burnFramesPresent, [isTrue],
        reason: 'retry burns the real snapshots');
  });

  test('no-speech burn failure reports the map-only outcome', () async {
    // Finding 4 headline case: captions ON + no speech + manifest,
    // burn fails -> native must read "Map burn failed" (foreground
    // parity), which keys on the runner's mapOnly decision.
    final (dir, manifestJson) = mapManifestFixture();
    final calls = await runFakeJob(
      transcriber: FakeTranscriber(words: const [], detectedLanguage: ''),
      pipeline: FakePipeline(failBurn: true),
      readyArgs: {'captionsOn': true, 'mapManifest': manifestJson},
    );
    expect(calls.last.method, 'failed');
    expect(calls.last.arguments['mapOnly'], isTrue);
    expect(dir.existsSync(), isTrue,
        reason: 'failed map burn keeps its frames for Retry');
  });

  test('map-only burn failure reports mapOnly=true', () async {
    final (dir, manifestJson) = mapManifestFixture();
    final calls = await runFakeJob(
      pipeline: FakePipeline(failBurn: true),
      readyArgs: {'captionsOn': false, 'mapManifest': manifestJson},
    );
    expect(calls.last.method, 'failed');
    expect(calls.last.arguments['mapOnly'], isTrue);
    expect(dir.existsSync(), isTrue);
  });

  test('pre-burn failure reports mapOnly=false', () async {
    // A transcription failure is a caption failure even with a
    // manifest present: the burn never started.
    final (dir, manifestJson) = mapManifestFixture();
    final calls = await runFakeJob(
      transcriber: FakeTranscriber(failTranscribe: true),
      readyArgs: {'captionsOn': true, 'mapManifest': manifestJson},
    );
    expect(calls.last.method, 'failed');
    expect(calls.last.arguments['mapOnly'], isFalse);
    expect(dir.existsSync(), isTrue);
  });

  test('missing frames fail honestly instead of burning fallback discs',
      () async {
    // Finding 1 honest-failure guard: a retry whose frames are
    // gone must fail, never burn fallback discs and report
    // success. The burn is not even attempted.
    final (dir, manifestJson) = mapManifestFixture();
    File('${dir.path}/map_0.png').deleteSync();
    final pipeline = FakePipeline();
    final calls = await runFakeJob(
      pipeline: pipeline,
      readyArgs: {'captionsOn': false, 'mapManifest': manifestJson},
    );
    expect(calls.last.method, 'failed');
    expect(calls.last.arguments['error'], contains('Map frames missing'));
    expect(calls.last.arguments['mapOnly'], isTrue);
    expect(pipeline.burns, isEmpty,
        reason: 'no burn attempted without its snapshots');
  });

  test('gallery delivery failure fails the job instead of reporting success',
      () async {
    // Issue #49 flip fix, #284 shape: a burn whose gallery delivery
    // fails must settle failed — reporting success for a video that
    // lives only in the app cache is the original bug. Native
    // delivery reports 'failed' AND the runner's Gal fallback
    // insert throws: nothing reached the gallery.
    fakeDelivery = 'failed';
    galFailPutVideo = true;
    final calls = await runFakeJob();
    expect(calls.last.method, 'failed');
    expect(calls.last.arguments['mapOnly'], isFalse);
    expect(galSaved, isEmpty);
  });

  test('map-only gallery delivery failure reports mapOnly=true', () async {
    final (dir, manifestJson) = mapManifestFixture();
    fakeDelivery = 'failed';
    galFailPutVideo = true;
    final calls = await runFakeJob(
      readyArgs: {'captionsOn': false, 'mapManifest': manifestJson},
    );
    expect(calls.last.method, 'failed');
    expect(calls.last.arguments['mapOnly'], isTrue);
    expect(dir.existsSync(), isTrue,
        reason: 'failed job keeps its frames dir for Retry');
  });

  test('native delivery failure falls back to the Gal insert', () async {
    // Issue #284: when the worker cannot deliver natively, the
    // runner inserts the burned file itself (the pre-#284 route),
    // so the burn still reaches the gallery and the job completes.
    fakeDelivery = 'failed';
    final calls = await runFakeJob();
    expect(calls.last.method, 'complete');
    expect(calls.last.arguments['noSpeech'], isFalse);
    expect(galSaved, ['/tmp/fake-captioned.mp4']);
    expect(galAlbums, ['StoryCam']); // lever 54: branded album
  });
}
