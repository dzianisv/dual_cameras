import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import '../analytics.dart';
import 'background_transcriber.dart';
import 'caption_jobs.dart';
import 'caption_pipeline.dart';
import 'model_manager.dart';

/// Append one timestamped stage line to `fgs-runner-breadcrumb.txt`
/// in the temporary (cache) directory (issue #155 fix round 4): the
/// FGS demo workflow pulls this file via `exec-out run-as cat`, so a
/// run that stops before `ready` still names where the runner
/// stopped. Best effort only — a breadcrumb failure must never break
/// the job.
Future<void> _breadcrumb(String stage) async {
  try {
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/fgs-runner-breadcrumb.txt');
    await file.writeAsString(
      '${DateTime.now().toIso8601String()} $stage\n',
      mode: FileMode.append,
      flush: true,
    );
  } catch (_) {
    // Breadcrumbs must never break the job.
  }
}

/// Invoked by the Android worker's headless Flutter engine, not by a screen.
///
/// The optional [models], [transcriber] and [pipeline] parameters exist
/// only for tests: the real transcriber spawns a sherpa-onnx isolate that
/// can never run under `flutter test`, so tests pass fakes returning a
/// fixed [TranscriptionResult] and burn output path. Production callers
/// pass nothing and get the real objects.
Future<void> runCaptionJob({
  ModelManager? models,
  BackgroundTranscriber? transcriber,
  CaptionPipeline? pipeline,
}) async {
  WidgetsFlutterBinding.ensureInitialized();
  // Stage telemetry (issue #139, proof run 48286205685): every stage
  // transition is logcat-visible so a stuck job's evidence names
  // where it stopped. The native worker logs the same transitions
  // under the CaptionJobs tag. Defined and first-called BEFORE any
  // await (proof run 48299303220, Defect D: zero CaptionJobsDart
  // lines meant the Dart entrypoint never ran at all — the first
  // line must land before the first await so a future start failure
  // names its point: no 'runner started' = entrypoint never ran;
  // 'runner started' without 'job input received' = died in init).
  void logStage(String message) => debugPrint('CaptionJobsDart: $message');
  logStage('runner started');
  await _breadcrumb('entry');
  // The background isolate has its own Dart statics, so the main
  // isolate's init does not carry over — init here. With no key this is
  // a no-op (same contract as the foreground path): no init, no network,
  // no event. A failing init leaves the job unaffected.
  await Analytics.init();
  await _breadcrumb('analytics-init-done');
  const channel = CaptionJobs.channel;
  final modelManager = models ?? ModelManager();
  final backgroundTranscriber = transcriber ?? BackgroundTranscriber();
  final captionPipeline = pipeline ?? CaptionPipeline();
  var cancelled = false;
  var lastProgress = -1;
  String? lastStage;
  void checkCancelled() {
    if (cancelled) throw StateError('Caption job stopped');
  }

  Future<void> progress(String stage, int value) async {
    // Dedup on (stage, value), not value alone: keying on value
    // swallowed the "Preparing speech model" -> "Downloading speech
    // model" transition at progress 0, so a downloading job still
    // read as preparing (proof run 48286205685).
    if (cancelled || (value == lastProgress && stage == lastStage)) return;
    lastProgress = value;
    lastStage = stage;
    logStage('progress stage=$stage progress=$value');
    await channel.invokeMethod<void>('progress', {
      'stage': stage,
      'progress': value,
    });
  }

  channel.setMethodCallHandler((call) async {
    if (call.method == 'cancel') {
      cancelled = true;
      modelManager.cancel();
      backgroundTranscriber.cancel();
    }
  });
  try {
    logStage('requesting job input');
    await _breadcrumb('before-ready-invoke');
    final args = await channel.invokeMapMethod<String, Object?>('ready');
    await _breadcrumb('after-ready-returned');
    if (args == null) throw StateError('Missing caption job input');
    logStage('job input received');
    cancelled = cancelled || args['cancelled'] == true;
    checkCancelled();
    final mp4 = args['mp4'] as String;
    // The caption language chosen when the job was enqueued ('' = Auto).
    // The native side stores it with the job; a missing key means Auto.
    final language = args['language'] as String? ?? '';
    await progress('Preparing speech model', 0);
    final prepareWatch = Stopwatch()..start();
    final model = await modelManager.ensureModel(
      onProgress: (value) {
        // Native handler persists and throttles these whole-percentage updates.
        progress('Downloading speech model', (value * 25).floor());
      },
    );
    logStage('speech model ready in ${prepareWatch.elapsed.inSeconds}s');
    checkCancelled();
    await progress('Extracting audio', 25);
    final wav = await captionPipeline.extractAudio(mp4);
    checkCancelled();
    await progress('Transcribing on device', 35);
    final result = await backgroundTranscriber.transcribe(
      wavPath: wav,
      model: model,
      language: language,
      onProgress: (value) =>
          progress('Transcribing on device', 35 + (value * 40).floor()),
    );
    final words = result.words;
    checkCancelled();
    if (words.isEmpty) {
      await channel.invokeMethod<void>('complete', {
        'path': mp4,
        'noSpeech': true,
      });
    } else {
      await progress('Adding captions to video', 75);
      final output = await captionPipeline.burnCaptions(
        mp4Path: mp4,
        words: words,
      );
      checkCancelled();
      // Analytics is belt-and-braces: its own try/catch, so an event
      // failure can never flip a completed job to 'failed'. No event on
      // the noSpeech path above (foreground parity).
      try {
        Analytics.captionsDone(
          wordCount: words.length,
          language: result.detectedLanguage,
          captionLanguage: language,
          job: 'background',
        );
        // Best effort: flush the queued event before `complete`, the
        // terminal signal after which the engine may tear down.
        await Analytics.flush();
      } catch (e) {
        debugPrint('StoryCam: background captions analytics failed: $e');
      }
      await channel.invokeMethod<void>('complete', {
        'path': output,
        'noSpeech': false,
      });
    }
  } catch (error) {
    await _breadcrumb('runner-failed: $error');
    logStage('runner ${cancelled ? 'cancelled' : 'failed'}: $error');
    await channel.invokeMethod<void>(cancelled ? 'cancelled' : 'failed', {
      'error': '$error',
    });
  } finally {
    channel.setMethodCallHandler(null);
  }
}
