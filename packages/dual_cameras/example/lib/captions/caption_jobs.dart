import 'dart:convert';

import 'package:flutter/services.dart';

import 'caption_pipeline.dart';

/// Durable Android jobs. This bridge owns no work or video files: the native
/// scheduler survives the widget, activity and app process that enqueued it.
class CaptionJobs {
  static const channel = MethodChannel('dual_cameras_example/caption_jobs');

  /// Queue a caption job for [mp4]. [language] is the sherpa-onnx code
  /// chosen when the job was enqueued ('' = Auto); the native side stores
  /// it with the job and the headless runner reads it back from `ready`,
  /// so a job always uses the language that was current at enqueue time.
  ///
  /// [captionsOn] false queues a map-only job (issue #139 flip): the
  /// runner skips model/extract/transcribe and burns only the map.
  /// [mapManifest] carries the take's map snapshots as JSON so the
  /// background burn draws the map circle in the same pass as the
  /// captions, exactly like the foreground burn.
  Future<String> enqueue(String mp4,
      {String language = '',
      bool captionsOn = true,
      MapBurnManifest? mapManifest}) async {
    final id = await channel.invokeMethod<String>('enqueue', {
      'mp4': mp4,
      'language': language,
      'captionsOn': captionsOn,
      'mapManifest':
          mapManifest == null ? null : jsonEncode(mapManifest.toJson()),
    });
    if (id == null || id.isEmpty) {
      throw StateError('Caption job was not queued');
    }
    return id;
  }

  Future<List<CaptionJob>> list() async {
    final jobs = await channel.invokeListMethod<Object?>('list') ?? [];
    return jobs
        .map(
            (job) => CaptionJob.fromMap(Map<Object?, Object?>.from(job as Map)))
        .toList();
  }

  Future<bool> notificationsEnabled() async =>
      await channel.invokeMethod<bool>('notificationsEnabled') ?? false;
  Future<String?> retry(String id) =>
      channel.invokeMethod<String>('retry', {'id': id});
  Future<void> cancel(String id) => channel.invokeMethod('cancel', {'id': id});
  Future<void> open(String id) => channel.invokeMethod('open', {'id': id});
  Future<void> share(String id) => channel.invokeMethod('share', {'id': id});
}

class CaptionJob {
  const CaptionJob(
      {required this.id,
      required this.state,
      required this.stage,
      required this.progress,
      this.output,
      this.error,
      this.noSpeech = false,
      this.captionsOn = true,
      this.mapManifest});

  factory CaptionJob.fromMap(Map<Object?, Object?> map) => CaptionJob(
        id: map['id'] as String,
        state: map['state'] as String? ?? 'queued',
        stage: map['stage'] as String? ?? 'Waiting to start',
        progress: ((map['progress'] as num?)?.toInt() ?? 0).clamp(0, 100),
        output: map['output'] as String?,
        error: map['error'] as String?,
        noSpeech: map['noSpeech'] == true,
        captionsOn: map['captionsOn'] != false,
        mapManifest: map['mapManifest'] as String?,
      );

  final String id, state, stage;
  final int progress;
  final String? output, error;

  /// The take's map manifest JSON as enqueued (issue #139 flip), or
  /// null when the take had no map burn. The native `list` payload
  /// forwards it so the UI can guard the manifest's frames dir from
  /// the stale-dir sweep while the job is non-terminal.
  final String? mapManifest;

  /// Whether captions were on when the job was enqueued. False is a
  /// map-only job: its labels name the map burn, never captions
  /// (foreground parity, N-G). Defaults true for pre-flip payloads.
  final bool captionsOn;

  /// The frames dir named by [mapManifest], decoded null-safely: a
  /// missing or malformed manifest yields null (nothing to guard).
  String? get mapFramesDir {
    final json = mapManifest;
    if (json == null || json.isEmpty) return null;
    try {
      final decoded = jsonDecode(json);
      if (decoded is Map && decoded['dir'] is String) {
        final dir = decoded['dir'] as String;
        return dir.isEmpty ? null : dir;
      }
    } catch (_) {
      // Malformed manifest JSON: no dir to guard.
    }
    return null;
  }

  /// True when the take had no speech: the isolate runner reports
  /// `complete` with `noSpeech: true` and the original as the output
  /// (nothing burned). Native-side requirement (issue #139): the
  /// native `list` payload must carry the runner's `complete`
  /// noSpeech flag through, so the UI can tell a no-speech finish
  /// from a burn success. Dart defaults to false when absent.
  final bool noSpeech;
  bool get canStop => state == 'queued' || state == 'running';
  bool get active => canStop || state == 'cancelling';
  bool get ready => state == 'succeeded' && output != null;

  String get label => switch (state) {
        'queued' => captionsOn ? 'Captions queued' : 'Map burn queued',
        'running' => '$stage · $progress%',
        'succeeded' =>
          stage.isEmpty ? (captionsOn ? 'Captions ready' : 'Map ready') : stage,
        'cancelling' =>
          captionsOn ? 'Stopping captions…' : 'Stopping map burn…',
        'cancelled' => captionsOn
            ? 'Captions stopped · original kept'
            : 'Map burn stopped · original kept',
        'failed' => captionsOn
            ? 'Captions failed · original kept'
            : 'Map burn failed · original kept',
        _ => stage,
      };
}
