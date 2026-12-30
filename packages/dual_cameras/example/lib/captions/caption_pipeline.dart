import 'dart:convert';

import 'package:flutter/services.dart';

import 'caption_models.dart';

/// Platform-channel bridge to the example app's native captions post-processing
/// (audio extraction + caption burn-in). Everything runs on-device.
class CaptionPipeline {
  static const MethodChannel _channel =
      MethodChannel('dual_cameras_example/captions');

  /// Extract the mp4's audio track to a 16 kHz mono WAV for the transcriber.
  /// Returns the WAV path.
  Future<String> extractAudio(String mp4Path) async {
    final wav = await _channel.invokeMethod<String>(
      'extractAudio',
      {'mp4': mp4Path},
    );
    if (wav == null || wav.isEmpty) {
      throw StateError('extractAudio returned no path');
    }
    return wav;
  }

  /// Burn karaoke word-highlight captions into a copy of the mp4 — and,
  /// when [mapManifest] is present, the map circle too (issue #49, one
  /// pass: map first, then captions). Returns the burned mp4 path. The
  /// original file is left untouched.
  ///
  /// [onProgress] (issue #291): while the burn runs, the native
  /// burner reports the real fraction burned (frame PTS / source
  /// duration) back on this channel as `burnProgress` calls,
  /// throttled natively to whole-percent changes, ending at exactly
  /// 1.0 on success. A source with no duration reports nothing —
  /// no fabricated percent.
  Future<String> burnCaptions({
    required String mp4Path,
    required List<CaptionWord> words,
    MapBurnManifest? mapManifest,
    void Function(double fraction)? onProgress,
  }) async {
    final wordsJson = jsonEncode(words.map((w) => w.toJson()).toList());
    if (onProgress != null) {
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'burnProgress') {
          final fraction = (call.arguments as num?)?.toDouble();
          if (fraction != null) {
            onProgress(fraction.clamp(0.0, 1.0).toDouble());
          }
        }
      });
    }
    try {
      final out = await _channel.invokeMethod<String>(
        'burnCaptions',
        {
          'mp4': mp4Path,
          'words': wordsJson,
          // Lever 52: honest burned-file name suffix — a map-only
          // burn (no words) must not land in the gallery labeled
          // as captioned (N-G parity with the notifications).
          'outputSuffix': words.isNotEmpty ? 'captions' : 'map',
          'mapManifest':
              mapManifest == null ? null : jsonEncode(mapManifest.toJson()),
        },
      );
      if (out == null || out.isEmpty) {
        throw StateError('burnCaptions returned no path');
      }
      return out;
    } finally {
      if (onProgress != null) _channel.setMethodCallHandler(null);
    }
  }
}

/// One map-burn entry (issue #49): a snapshot PNG in the take's frames
/// dir ([file] is the bare name, e.g. `map_1234.png`), its take-relative
/// capture time, and whether the map was visible then. [file] is null for
/// a visibility-only sample (a map toggle, or a tick while the map was
/// off) — the burner draws nothing (off) or the fallback disc (on, no
/// snapshot yet) for those.
class MapBurnFrame {
  const MapBurnFrame({
    required this.file,
    required this.tMs,
    required this.mapVisible,
  });

  final String? file;
  final int tMs;
  final bool mapVisible;

  Map<String, Object?> toJson() =>
      {'file': file, 'tMs': tMs, 'mapVisible': mapVisible};

  factory MapBurnFrame.fromJson(Map<String, Object?> json) => MapBurnFrame(
        file: json['file'] as String?,
        tMs: (json['tMs'] as num?)?.toInt() ?? 0,
        mapVisible: json['mapVisible'] == true,
      );
}

/// The map manifest for one take (issue #49): the snapshot dir + the
/// time-ordered entries the burner draws from. Null on the channel means
/// the map was off — the existing captions-only path, unchanged.
class MapBurnManifest {
  const MapBurnManifest({required this.framesDir, required this.frames});

  final String framesDir;
  final List<MapBurnFrame> frames;

  Map<String, Object?> toJson() => {
        'dir': framesDir,
        'frames': frames.map((f) => f.toJson()).toList(),
      };

  /// Inverse of [toJson] (issue #139 background jobs: the manifest
  /// crosses to the headless runner as JSON through the native job
  /// store). Throws on a malformed payload — callers that must not
  /// fail the job on a bad manifest catch and degrade to no map.
  factory MapBurnManifest.fromJson(Map<String, Object?> json) =>
      MapBurnManifest(
        framesDir: json['dir'] as String? ?? '',
        frames: [
          for (final frame in (json['frames'] as List<Object?>? ?? const []))
            MapBurnFrame.fromJson(
                Map<String, Object?>.from(frame as Map)),
        ],
      );
}
