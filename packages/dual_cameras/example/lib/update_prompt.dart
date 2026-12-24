import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// Play in-app update (flexible flow only), behind an injectable seam
/// (lever 63, issue #139).
///
/// Mirrors [ReviewPrompt]: the production implementation talks to the
/// native `dual_cameras_example/update` channel (UpdateChannel.kt,
/// Play Core `app-update:2.1.0` — no pub dependency); widget tests
/// inject a fake, so no test ever touches Play. The throttle decision
/// and its persistence live here too, so main.dart only orchestrates
/// *when* (idle gate, deferred pending flag) and this file decides
/// *whether*.
///
/// Flexible only, ever: there is deliberately no immediate-update
/// method on this facade, so no caller can request the blocking flow.

/// Play `UpdateAvailability` values, as reported by the native check.
enum UpdateAvailability {
  unknown(0),
  notAvailable(1),
  available(2),

  /// A flexible flow was started earlier and has not finished. Consent
  /// was already given: branch on [UpdateCheck.installStatus] —
  /// downloading/pending means listen only, never re-consent.
  inProgress(3);

  const UpdateAvailability(this.code);

  final int code;

  static UpdateAvailability fromCode(Object? code) => values.firstWhere(
      (value) => value.code == code,
      orElse: () => UpdateAvailability.unknown);
}

/// Play `InstallStatus` values, from the check and the state stream.
enum UpdateInstallStatus {
  unknown(0),
  pending(1),
  downloading(2),
  installing(3),
  installed(4),
  failed(5),
  canceled(6),
  downloaded(11);

  const UpdateInstallStatus(this.code);

  final int code;

  static UpdateInstallStatus fromCode(Object? code) => values.firstWhere(
      (value) => value.code == code,
      orElse: () => UpdateInstallStatus.unknown);

  /// No further states will arrive for this flow; the native listener
  /// unregisters on these.
  bool get isTerminal =>
      this == UpdateInstallStatus.downloaded ||
      this == UpdateInstallStatus.installed ||
      this == UpdateInstallStatus.failed ||
      this == UpdateInstallStatus.canceled;
}

/// One Play update check. [stalenessDays] may be null (Play does not
/// always know); it is carried for observability and is never a gate —
/// during a staged rollout only the cohort is offered the update, and
/// gating on staleness would delay exactly that cohort.
class UpdateCheck {
  const UpdateCheck({
    required this.availability,
    required this.flexibleAllowed,
    required this.availableVersionCode,
    required this.priority,
    required this.installStatus,
    this.stalenessDays,
  });

  final UpdateAvailability availability;
  final bool flexibleAllowed;
  final int availableVersionCode;

  /// 0–5, set per release via the Play Developer API
  /// `inAppUpdatePriority` (Console uploads default to 0). Play
  /// aggregates the max across version codes between installed and
  /// available, across tracks.
  final int priority;
  final UpdateInstallStatus installStatus;
  final int? stalenessDays;
}

/// How a flexible-flow start ended, from the activity result.
///
/// The throttle slot is burned only when the consent dialog was
/// actually shown: [accepted] (`RESULT_OK`) and [declined]
/// (`RESULT_CANCELED`) write the store; [failed]
/// (`RESULT_IN_APP_UPDATE_FAILED`, start returned false, or a native
/// `SendIntentException`) must not — the user never saw a prompt.
/// Process death during the dialog delivers no outcome and writes
/// nothing, so the next launch may prompt again; that is deliberate.
enum UpdateStartOutcome { accepted, declined, failed }

abstract class UpdatePrompt {
  /// Whether the Play update flow can exist on this platform at all.
  /// Checked before any store/path_provider IO, so platforms without
  /// Play (iOS, widget-test hosts) stay a silent no-op.
  bool get isSupported;

  /// Ask Play whether an update exists. Throws on any channel/Play
  /// failure (sideload, no Play Store, emulator) — the caller swallows.
  Future<UpdateCheck> check();

  /// Start the flexible flow: Play's consent dialog, then a background
  /// download. Resolves when the dialog resolves, not when the
  /// download finishes (that is [installStates]).
  Future<UpdateStartOutcome> startFlexible();

  /// Install a downloaded update and restart the app. False (or a
  /// throw) means it did not start; the caller re-offers later.
  Future<bool> completeUpdate();

  /// Install-state changes for a consented download. Subscribe before
  /// [startFlexible] so DOWNLOADED cannot be missed.
  Stream<UpdateInstallStatus> get installStates;
}

/// Production [UpdatePrompt]: the native UpdateChannel.
class PlayUpdatePrompt implements UpdatePrompt {
  PlayUpdatePrompt({
    MethodChannel? channel,
    EventChannel? stateChannel,
    bool? isAndroid,
  })  : _channel =
            channel ?? const MethodChannel('dual_cameras_example/update'),
        _stateChannel = stateChannel ??
            const EventChannel('dual_cameras_example/update_state'),
        _isAndroid = isAndroid ?? Platform.isAndroid;

  final MethodChannel _channel;
  final EventChannel _stateChannel;
  final bool _isAndroid;

  @override
  bool get isSupported => _isAndroid;

  @override
  Future<UpdateCheck> check() async {
    final raw = await _channel.invokeMapMethod<String, Object?>('check');
    if (raw == null) {
      throw StateError('update check returned nothing');
    }
    return UpdateCheck(
      availability: UpdateAvailability.fromCode(raw['availability']),
      flexibleAllowed: raw['flexibleAllowed'] == true,
      availableVersionCode: (raw['availableVersionCode'] as num?)?.toInt() ?? 0,
      priority: (raw['priority'] as num?)?.toInt() ?? 0,
      installStatus: UpdateInstallStatus.fromCode(raw['installStatus']),
      stalenessDays: (raw['stalenessDays'] as num?)?.toInt(),
    );
  }

  @override
  Future<UpdateStartOutcome> startFlexible() async {
    final raw = await _channel.invokeMethod<String>('startFlexible');
    return switch (raw) {
      'accepted' => UpdateStartOutcome.accepted,
      'declined' => UpdateStartOutcome.declined,
      _ => UpdateStartOutcome.failed,
    };
  }

  @override
  Future<bool> completeUpdate() async =>
      await _channel.invokeMethod<bool>('completeUpdate') ?? false;

  @override
  Stream<UpdateInstallStatus> get installStates => _stateChannel
      .receiveBroadcastStream()
      .map(UpdateInstallStatus.fromCode);
}

/// When the consent dialog was last shown, and for which version.
class UpdatePromptState {
  const UpdatePromptState({
    required this.lastPromptedVersionCode,
    required this.lastPromptAtMs,
  });

  final int lastPromptedVersionCode;
  final int lastPromptAtMs;

  Map<String, Object?> toJson() => {
        'lastPromptedVersionCode': lastPromptedVersionCode,
        'lastPromptAtMs': lastPromptAtMs,
      };

  static UpdatePromptState? fromJson(Object? json) {
    if (json is! Map) return null;
    final version = json['lastPromptedVersionCode'];
    final atMs = json['lastPromptAtMs'];
    if (version is! num || atMs is! num) return null;
    return UpdatePromptState(
      lastPromptedVersionCode: version.toInt(),
      lastPromptAtMs: atMs.toInt(),
    );
  }
}

/// Persists [UpdatePromptState] across sessions.
///
/// One JSON file in the app documents directory — the same precedent
/// as `CaptionLanguageStore`/`CameraSettingsStore` (file-based, sync
/// IO inside so widget tests never hang in the fake-async zone, no
/// shared_preferences). A missing, unreadable, or corrupt file means
/// "never prompted"; a failed save only means the next launch may
/// prompt again, never a crash. Separate from CameraSettings: this
/// is bookkeeping, not a user choice.
class UpdatePromptStore {
  UpdatePromptStore({
    Future<Directory> Function()? documentsDirectory,
  }) : _documentsDirectory =
            documentsDirectory ?? getApplicationDocumentsDirectory;

  final Future<Directory> Function() _documentsDirectory;

  static const _fileName = 'update_prompt_state.json';

  Future<File> _file() async {
    final dir = await _documentsDirectory();
    return File('${dir.path}/$_fileName');
  }

  Future<UpdatePromptState?> load() async {
    try {
      final file = await _file();
      if (!file.existsSync()) return null;
      return UpdatePromptState.fromJson(
          jsonDecode(file.readAsStringSync()));
    } catch (_) {
      return null;
    }
  }

  Future<void> save(UpdatePromptState state) async {
    try {
      final file = await _file();
      file.writeAsStringSync(jsonEncode(state.toJson()), flush: true);
    } catch (_) {
      // Best effort only — see [load].
    }
  }
}

/// Minimum gap between consent prompts for *different* versions, so
/// back-to-back cuts cannot prompt twice in a weekend. A priority
/// >= 4 release bypasses this floor (still flexible, still
/// idle-gated) — but never the same-version interval below.
const updatePromptGlobalFloor = Duration(days: 3);

/// Minimum gap before re-prompting for the *same* version after the
/// dialog was shown (accepted or declined).
const updatePromptSameVersionInterval = Duration(days: 7);

/// Whether the consent dialog may be shown for [check] given the
/// persisted [state] (null = never prompted) at [now].
///
/// First prompt for a version is immediate, subject to the global
/// floor; the same version re-prompts at most weekly. A
/// A `lastPromptAtMs` in the future (clock set forward, then
/// corrected) is treated as eligible instead of suppressing prompts
/// until future + interval.
bool updatePromptEligible({
  required UpdateCheck check,
  required UpdatePromptState? state,
  required DateTime now,
}) {
  if (state == null) return true;
  final elapsedMs = now.millisecondsSinceEpoch - state.lastPromptAtMs;
  if (elapsedMs < 0) return true;
  final elapsed = Duration(milliseconds: elapsedMs);
  if (check.availableVersionCode == state.lastPromptedVersionCode) {
    return elapsed >= updatePromptSameVersionInterval;
  }
  if (check.priority >= 4) return true;
  return elapsed >= updatePromptGlobalFloor;
}
