import 'dart:convert';
import 'dart:io';

import 'package:dual_cameras/dual_cameras.dart';
import 'package:path_provider/path_provider.dart';

/// Which way the map turns (issue #20, wireframe v1 proposal — Den to
/// confirm). Heading-up is the default: the map rotates with the compass
/// and the direction of travel stays pointing up.
enum CompassMode {
  /// Map rotates with the heading; you stay pointing up.
  headingUp('heading-up', 'Heading-up'),

  /// Map fixed north-up; the map stays still while the heading changes.
  northUp('north-up', 'North-up');

  const CompassMode(this.code, this.label);

  final String code;
  final String label;

  static CompassMode fromCode(String? code) =>
      values.firstWhere((value) => value.code == code,
          orElse: () => CompassMode.headingUp);
}

/// Which section of the Settings dialog a bottom-menu tap opens.
/// Tapping a menu item opens the dialog at that section — it never toggles
/// the feature directly (Den, 2026-11-14).
enum SettingsSection {
  map('Map & compass'),
  front('Front camera'),
  rear('Rear camera'),
  captions('Captions');

  const SettingsSection(this.title);

  final String title;
}

/// The camera-screen settings (issue #20): map & compass, front/rear
/// camera, captions language lives with the captions code. One JSON file,
/// same file-based precedent as [CaptionLanguageStore] — no
/// shared_preferences.
class CameraSettings {
  const CameraSettings({
    this.compassMode = CompassMode.headingUp,
    this.mapVisible = true,
    this.mirrorFront = true,
    this.videoQuality = DualResolution.hd1080,
    this.filter = VideoFilter.none,
    this.frontLens,
    this.rearLens,
    this.locationPermissionRequested = false,
    this.mapZoom = 16.0,
    this.captionsEnabled = false,
  });

  final CompassMode compassMode;

  /// Place & map feature on/off — the one switch behind both doors:
  /// the Settings entry ("Place & map on videos") and the record-
  /// screen location chip (issue #294). The Map menu word shows the
  /// effective state (this on AND the permission granted).
  final bool mapVisible;

  /// Mirror selfie (Front camera section; wires the existing debug-channel
  /// capability — same default as the in-memory value it replaces).
  final bool mirrorFront;

  /// Recording resolution. 4K ([DualResolution.ultraHd2160]) only when the
  /// device probe passes; the UI never offers it otherwise.
  final DualResolution videoQuality;

  /// Last picked filter, restored on launch.
  final VideoFilter filter;

  /// Last picked lens ratio per facing, re-applied when the API still
  /// offers it (null = main lens).
  final double? frontLens;
  final double? rearLens;

  /// Location permission has been requested once. A denial is remembered:
  /// the app never re-prompts in a loop — the Settings dialog points at
  /// the system settings instead.
  final bool locationPermissionRequested;

  /// Map circle zoom (issue #47): the single source of truth — the
  /// persisted setting IS the live zoom (pinch and the Settings slider
  /// write the same value). Range 2–19, default 16.0 = the old fixed
  /// zoom, so the map looks exactly as before until Den touches it.
  final double mapZoom;

  /// Auto-captions on/off (issue #139; default flipped by issue
  /// #285): OFF by default and persisted. A fresh install records
  /// plain video — no model download, no burn — until the user turns
  /// captions on. Only the DEFAULT changed: a stored value is
  /// honored on load exactly as saved, so an install that already
  /// stored `true` keeps captions on.
  final bool captionsEnabled;

  /// Allowed map zoom range (issue #47, D2; floor widened to 2.0 by
  /// issue #82 so a whole region / Bali island fits in the map circle):
  /// max 19 is the tile layer's maxNativeZoom; zoom 2 shows a whole
  /// region (~4,643 km across in the circle), zoom 1 would show a
  /// quarter of the world and stays out of range deliberately.
  static const double minMapZoom = 2.0;
  static const double maxMapZoom = 19.0;
  static const double defaultMapZoom = 16.0;

  /// Clamp a stored zoom into the allowed range.
  static double clampMapZoom(double value) =>
      value.clamp(minMapZoom, maxMapZoom);

  CameraSettings copyWith({
    CompassMode? compassMode,
    bool? mapVisible,
    bool? mirrorFront,
    DualResolution? videoQuality,
    VideoFilter? filter,
    double? frontLens,
    double? rearLens,
    bool? locationPermissionRequested,
    double? mapZoom,
    bool? captionsEnabled,
  }) {
    return CameraSettings(
      compassMode: compassMode ?? this.compassMode,
      mapVisible: mapVisible ?? this.mapVisible,
      mirrorFront: mirrorFront ?? this.mirrorFront,
      videoQuality: videoQuality ?? this.videoQuality,
      filter: filter ?? this.filter,
      frontLens: frontLens ?? this.frontLens,
      rearLens: rearLens ?? this.rearLens,
      locationPermissionRequested:
          locationPermissionRequested ?? this.locationPermissionRequested,
      mapZoom: mapZoom ?? this.mapZoom,
      captionsEnabled: captionsEnabled ?? this.captionsEnabled,
    );
  }

  Map<String, Object?> toJson() => {
        'compassMode': compassMode.code,
        'mapVisible': mapVisible,
        'mirrorFront': mirrorFront,
        'videoQuality': videoQuality.name,
        'filter': filter.name,
        'frontLens': frontLens,
        'rearLens': rearLens,
        'locationPermissionRequested': locationPermissionRequested,
        'mapZoom': mapZoom,
        'captionsEnabled': captionsEnabled,
      };

  static CameraSettings fromJson(Map<String, Object?> json) {
    DualResolution qualityFrom(String? name) =>
        DualResolution.values.firstWhere((v) => v.name == name,
            orElse: () => DualResolution.hd1080);
    VideoFilter filterFrom(String? name) {
      // Legacy name: the GTA filter was renamed to Vice City (issue #61);
      // a saved 'gta' pick keeps its look. A saved 'gta3' has no
      // mapping — it falls back to Original below, as before.
      if (name == 'gta') return VideoFilter.viceCity;
      return VideoFilter.values
          .firstWhere((v) => v.name == name, orElse: () => VideoFilter.none);
    }
    double? lensFrom(Object? value) =>
        value is num ? value.toDouble() : null;
    double zoomFrom(Object? value) => value is num
        ? CameraSettings.clampMapZoom(value.toDouble())
        : CameraSettings.defaultMapZoom;
    return CameraSettings(
      compassMode: CompassMode.fromCode(json['compassMode'] as String?),
      mapVisible: json['mapVisible'] as bool? ?? true,
      mirrorFront: json['mirrorFront'] as bool? ?? true,
      videoQuality: qualityFrom(json['videoQuality'] as String?),
      filter: filterFrom(json['filter'] as String?),
      frontLens: lensFrom(json['frontLens']),
      rearLens: lensFrom(json['rearLens']),
      locationPermissionRequested:
          json['locationPermissionRequested'] as bool? ?? false,
      mapZoom: zoomFrom(json['mapZoom']),
      captionsEnabled: json['captionsEnabled'] as bool? ?? false,
    );
  }
}

/// Persists [CameraSettings] across sessions.
///
/// One JSON file in the app documents directory — the same precedent as
/// `CaptionLanguageStore` (one text file via `path_provider`, sync IO
/// inside so widget tests never hang in the fake-async zone). A missing,
/// unreadable, or corrupt file means defaults; a failed save only means
/// the next session starts on defaults again, never a crash.
class CameraSettingsStore {
  CameraSettingsStore({
    Future<Directory> Function()? documentsDirectory,
  }) : _documentsDirectory =
            documentsDirectory ?? getApplicationDocumentsDirectory;

  final Future<Directory> Function() _documentsDirectory;

  static const _fileName = 'camera_settings.json';

  Future<File> _file() async {
    final dir = await _documentsDirectory();
    return File('${dir.path}/$_fileName');
  }

  Future<CameraSettings> load() async {
    try {
      final file = await _file();
      if (!file.existsSync()) return const CameraSettings();
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map<String, Object?>) return const CameraSettings();
      return CameraSettings.fromJson(decoded);
    } catch (_) {
      return const CameraSettings();
    }
  }

  Future<void> save(CameraSettings settings) async {
    try {
      final file = await _file();
      file.writeAsStringSync(jsonEncode(settings.toJson()), flush: true);
    } catch (_) {
      // Best effort only — see [load].
    }
  }
}
