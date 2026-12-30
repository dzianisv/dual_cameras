import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:gal/gal.dart';
import 'package:path_provider/path_provider.dart';

import '../analytics.dart';
import 'background_transcriber.dart';
import 'caption_jobs.dart';
import 'caption_models.dart';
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
  // Lever 73: the headless engine has no MainActivity channel
  // registration and must never write referrer state — load the
  // persisted campaign fields only, never resolve here.
  await Analytics.init(resolveInstallReferrer: false);
  await _breadcrumb('analytics-init-done');
  const channel = CaptionJobs.channel;
  final modelManager = models ?? ModelManager();
  final backgroundTranscriber = transcriber ?? BackgroundTranscriber();
  final captionPipeline = pipeline ?? CaptionPipeline();
  var cancelled = false;
  // Burn-phase tracking for the failure label (Stage 4 Finding 2):
  // foreground labels a burn-phase failure by whether words were
  // burned (main.dart _captionVideo: burn + no words -> "Map burn
  // failed"), so the runner reports the same decision with its
  // failed/cancelled message and native persists it on the record.
  var inBurn = false;
  var burnMapOnly = false;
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
    // Issue #139 flip: a job carries whether captions were on and the
    // take's map manifest, mirroring the foreground burn exactly.
    // Missing keys (jobs enqueued before the flip) mean captions on,
    // no map — the pre-flip behavior.
    final captionsOn = args['captionsOn'] != false;
    MapBurnManifest? manifest;
    final manifestJson = args['mapManifest'] as String?;
    if (manifestJson != null && manifestJson.isNotEmpty) {
      try {
        manifest = MapBurnManifest.fromJson(
            Map<String, Object?>.from(jsonDecode(manifestJson) as Map));
      } catch (e) {
        // A malformed manifest degrades to a captions-only burn,
        // never a failed job (foreground parity: a manifest failure
        // is "no map burn", not "no recording").
        logStage('map manifest unreadable, burning without map: $e');
        manifest = null;
      }
    }
    logStage('job input captionsOn=$captionsOn '
        'mapFrames=${manifest?.frames.length}');
    List<CaptionWord> words = const [];
    var detectedLanguage = '';
    if (captionsOn) {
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
      words = result.words;
      detectedLanguage = result.detectedLanguage;
      checkCancelled();
    }
    if (words.isEmpty && manifest == null) {
      // No speech and no map: nothing to burn (foreground parity).
      await channel.invokeMethod<void>('complete', {
        'path': mp4,
        'noSpeech': true,
      });
    } else {
      // Words to burn, a map to burn, or both — one burn pass. A
      // no-speech take with a manifest burns map-only and completes
      // as a burn success (noSpeech=false), exactly like foreground.
      final mapOnly = words.isEmpty;
      inBurn = true;
      burnMapOnly = mapOnly;
      final burnStage =
          mapOnly ? 'Adding map to video' : 'Adding captions to video';
      await progress(burnStage, 75);
      if (manifest != null) {
        // Honest-failure guard (Stage 4 Finding 1c): a retry runs
        // the persisted manifest, whose frames dir may be gone
        // (swept, or deleted by an earlier attempt that settled
        // failed after its burn). The native burner draws fallback
        // discs for missing snapshots instead of failing, so
        // without this check a retry into missing frames would
        // report success with blank discs. Fail the job instead.
        await _validateMapFrames(manifest);
      }
      // Foreground checks aborted right before the burn; mirror it
      // so a cancel landing after the last stage boundary does not
      // run the full burn first.
      checkCancelled();
      final output = await captionPipeline.burnCaptions(
        mp4Path: mp4,
        words: words,
        mapManifest: manifest,
        onProgress: (fraction) {
          // Real burn progress (issue #291): the native burner
          // reports frame PTS / source duration while it encodes.
          // Map it onto 75-95 under the burn stage so the delivery
          // below (97) and `complete` (100) stay distinct — before
          // this, the bar sat at 75 for the whole burn, the longest
          // phase of the job.
          unawaited(progress(burnStage, 75 + (fraction * 20).floor()));
        },
      );
      checkCancelled();
      await progress('Saving to gallery', 97);
      // Issue #284: the take must reach the gallery exactly once,
      // as the burned video. _stop already saved the raw take at
      // record time (save-first, issue #87), so inserting the burn
      // as a second video — the pre-#284 behavior — made every
      // recording appear twice: first without the map, then with
      // it. The worker instead delivers the burn by REPLACING the
      // raw take's gallery row content with the burned bytes (same
      // row, same name), or by inserting it when the take has no
      // row (fixture jobs, row deleted mid-job). Only when native
      // delivery reports failure does the runner fall back to
      // inserting the burned file itself: a duplicate in that
      // degraded case beats a burn that never reaches the gallery.
      // A fallback failure throws into the job's catch below, so
      // the job fails honestly instead of reporting success for a
      // video nobody can see.
      String? delivery;
      try {
        delivery = await channel.invokeMethod<String>('deliverBurned', {
          'mp4': mp4,
          'output': output,
        });
      } catch (_) {
        delivery = null; // Channel/native failure: fall back below.
      }
      if (delivery == 'replaced' || delivery == 'inserted') {
        logStage('burned video delivered to gallery ($delivery)');
      } else {
        await Gal.putVideo(output, album: 'StoryCam'); // lever 54
        logStage('burned video saved to gallery (fallback insert)');
      }
      if (manifest != null) {
        debugPrint('[MAPBURN] DONE original=$mp4 burned=$output '
            'mapFrames=${manifest.frames.length} words=${words.length}');
      }
      if (words.isNotEmpty) {
        // Analytics is belt-and-braces: its own try/catch, so an event
        // failure can never flip a completed job to 'failed'. No event
        // on a map-only burn (foreground parity).
        try {
          Analytics.captionsDone(
            wordCount: words.length,
            language: detectedLanguage,
            captionLanguage: language,
            job: 'background',
          );
          // Best effort: flush the queued event before `complete`, the
          // terminal signal after which the engine may tear down.
          await Analytics.flush();
        } catch (e) {
          debugPrint('StoryCam: background captions analytics failed: $e');
        }
      }
      await channel.invokeMethod<void>('complete', {
        'path': output,
        'noSpeech': false,
        // The runner decides map-only (no words burned); native
        // forwards it into the record so the stage/notification
        // never take the caption label for a map-only output
        // (foreground parity, N-G).
        'mapOnly': mapOnly,
      });
      // The frames dir is NOT deleted here (Stage 4 Findings 1+6):
      // the worker deletes it after the `complete` write persists,
      // validating that it is a map_frames_* dir under the cache
      // dir before the recursive delete. The runner deleting the
      // persisted manifest's dir unvalidated — or before the
      // outcome is durable — is what let a retry burn fallback
      // discs and report success. A throw anywhere above leaves
      // the dir guarded for the retry.
    }
  } catch (error) {
    await _breadcrumb('runner-failed: $error');
    logStage('runner ${cancelled ? 'cancelled' : 'failed'}: $error');
    await channel.invokeMethod<void>(cancelled ? 'cancelled' : 'failed', {
      'error': '$error',
      // Burn-phase label decision (Stage 4 Finding 2): true only
      // when the failure happened inside a map-only burn (no words
      // to burn), mirroring the foreground's showMapFailed gate.
      'mapOnly': inBurn && burnMapOnly,
    });
  } finally {
    channel.setMethodCallHandler(null);
  }
}

/// Fail the job honestly when the manifest's frames are gone
/// (Stage 4 Finding 1c): the frames dir must exist and every named
/// snapshot file must be present. Visibility-only frames (file
/// null) name no file and are skipped. The native burner never
/// fails on a missing snapshot — it draws a fallback disc — so
/// this check is what stands between a retry into missing frames
/// and a false "Map ready".
Future<void> _validateMapFrames(MapBurnManifest manifest) async {
  if (!await Directory(manifest.framesDir).exists()) {
    throw StateError('Map frames missing: the map snapshots for '
        'this video are gone. Your original video is kept.');
  }
  for (final frame in manifest.frames) {
    final name = frame.file;
    if (name == null) continue;
    if (!await File('${manifest.framesDir}/$name').exists()) {
      throw StateError('Map frames missing: snapshot $name is gone. '
          'Your original video is kept.');
    }
  }
}
