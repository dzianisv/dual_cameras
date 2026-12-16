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
      this.mapOnly = false,
      this.mp4 = '',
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
        mapOnly: map['mapOnly'] == true,
        mp4: map['mp4'] as String? ?? '',
        mapManifest: map['mapManifest'] as String?,
      );

  final String id, state, stage;
  final int progress;
  final String? output, error;

  /// The take's source mp4, as enqueued. The native `list` payload
  /// forwards it so the UI can map a succeeded job back to its take
  /// and point the last-video twin at the burned output (issue #49
  /// flip fix). '' for pre-flip payloads, which carry no mp4 key.
  final String mp4;

  /// The take's map manifest JSON as enqueued (issue #139 flip), or
  /// null when the take had no map burn. The native `list` payload
  /// forwards it so the UI can guard the manifest's frames dir from
  /// the stale-dir sweep while the job is non-terminal.
  final String? mapManifest;

  /// Whether captions were on when the job was enqueued. False is a
  /// map-only job: its labels name the map burn, never captions
  /// (foreground parity, N-G). Defaults true for pre-flip payloads.
  final bool captionsOn;

  /// The runner's burn-phase decision, persisted by native: true
  /// when the job's burn burned (or, on failure, was burning) no
  /// words — a map-only burn. A captions-on take with no speech
  /// whose map burn fails reads "Map burn failed" from this flag,
  /// exactly like the foreground (Stage 4 Finding 2); [captionsOn]
  /// alone cannot tell that case from a caption failure.
  final bool mapOnly;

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
  // Value equality over every field (SHEET86): the native `list`
  // payload builds fresh CaptionJob instances on every 1 s poll, so
  // identity comparison always reads as "changed" and the poll
  // rebuilt the open Settings sheet once a second. With value
  // equality the poll can drop an unchanged list. Every field is
  // included, not only the visible ones, so no consumer (label,
  // twin pointing, frames-dir guard) can miss a real change.
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CaptionJob &&
          id == other.id &&
          state == other.state &&
          stage == other.stage &&
          progress == other.progress &&
          output == other.output &&
          error == other.error &&
          noSpeech == other.noSpeech &&
          captionsOn == other.captionsOn &&
          mapOnly == other.mapOnly &&
          mp4 == other.mp4 &&
          mapManifest == other.mapManifest;

  @override
  int get hashCode => Object.hash(id, state, stage, progress, output,
      error, noSpeech, captionsOn, mapOnly, mp4, mapManifest);

  bool get canStop => state == 'queued' || state == 'running';
  bool get active => canStop || state == 'cancelling';
  bool get ready => state == 'succeeded' && output != null;

  /// True when this job's burn is (or was) map-only: captions off,
  /// or captions on but the runner's burn burned no words. Labels
  /// for terminal burn outcomes key on this, not [captionsOn]
  /// alone (Stage 4 Finding 2). The stage derivation mirrors
  /// native's failedStage (Stage 4 delta Finding 1): a
  /// captions-on no-speech take reports mapOnly only on settle,
  /// so a stop landing in its map burn is told from the stage —
  /// "Adding map to video" (burn in flight) or "Stopping map
  /// burn" (stop() overwrote the stage before the settle).
  bool get _mapBurn =>
      mapOnly ||
      !captionsOn ||
      stage == 'Adding map to video' ||
      stage == 'Stopping map burn';

  // Terminal labels key on the native stage first: native decides
  // caption-vs-map failure from the work actually in flight and
  // writes it into the stage (including native-settled failures
  // derived from the last burn stage), and the card must not
  // re-decide it. Payloads without a decided stage fall back to
  // the runner's persisted mapOnly decision ([_mapBurn]).
  String get label => switch (state) {
        'queued' => captionsOn ? 'Captions queued' : 'Map burn queued',
        'running' => '$stage · $progress%',
        'succeeded' =>
          stage.isEmpty ? (captionsOn ? 'Captions ready' : 'Map ready') : stage,
        'cancelling' =>
          (stage == 'Stopping captions' || stage == 'Stopping map burn')
              ? '$stage…'
              : (_mapBurn ? 'Stopping map burn…' : 'Stopping captions…'),
        'cancelled' =>
          (stage == 'Captions stopped' || stage == 'Map burn stopped')
              ? '$stage · original kept'
              : (_mapBurn
                  ? 'Map burn stopped · original kept'
                  : 'Captions stopped · original kept'),
        'failed' => (stage == 'Captions failed' || stage == 'Map burn failed')
            ? '$stage · original kept'
            : (_mapBurn
                ? 'Map burn failed · original kept'
                : 'Captions failed · original kept'),
        _ => stage,
      };
}
