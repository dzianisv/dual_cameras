import 'package:flutter/material.dart';

/// State of the record-screen location control (issue #294).
///
/// Derived from the one persisted switch (`CameraSettings.mapVisible`)
/// plus the live permission state — the chip is a second door to the
/// same switch the Settings sheet writes, never a second setting.
enum LocationChipState {
  /// Feature on and permission granted: the map circle is live.
  on,

  /// The feature itself is off (the Settings switch is off too).
  off,

  /// The feature is on but the location permission is missing, so no
  /// map can be shown. The chip is the call to action.
  needsPermission,
}

/// The location control on the record screen (issue #294, wireframe
/// `docs/wireframes/location-chip-v1.svg`).
///
/// Den spent ~5 minutes looking for how to enable location: the only
/// control was a switch named "Location circle" inside the Settings
/// sheet, and with the permission denied the map silently never
/// appeared. This chip sits under the title on the record screen and
/// always says which state location is in:
///
/// * [LocationChipState.on] — dark chip, green pin, "Location on".
///   The place name itself renders exactly once on the record
///   screen: in the place pill under the map circle (issue #47).
///   The chip says the state and carries the tap; it does not repeat
///   the name the pill already shows.
/// * [LocationChipState.off] — dark chip, pin-off icon, "Location off".
/// * [LocationChipState.needsPermission] — yellow chip, dark text,
///   "Turn on location": the one state that needs the user, so it is
///   the one that shouts.
///
/// One tap: on → turn the feature off; off / needsPermission → enable
/// (the parent asks the system permission at that moment, or opens the
/// system app settings when the permission was denied before).
class LocationChip extends StatelessWidget {
  const LocationChip({
    super.key,
    required this.state,
    required this.onTap,
  });

  final LocationChipState state;
  final VoidCallback? onTap;

  String get _label => switch (state) {
        LocationChipState.on => 'Location on',
        LocationChipState.off => 'Location off',
        LocationChipState.needsPermission => 'Turn on location',
      };

  @override
  Widget build(BuildContext context) {
    final needs = state == LocationChipState.needsPermission;
    final background =
        needs ? const Color(0xFFFFD23E) : Colors.black.withValues(alpha: 0.55);
    final foreground = needs ? const Color(0xFF111111) : Colors.white;
    final icon = switch (state) {
      LocationChipState.on => Icons.location_on,
      LocationChipState.off => Icons.location_off_outlined,
      LocationChipState.needsPermission => Icons.location_on,
    };
    final iconColor =
        state == LocationChipState.on ? const Color(0xFF7EE2A0) : foreground;
    return Semantics(
      container: true,
      button: true,
      enabled: onTap != null,
      label: _label,
      hint: switch (state) {
        LocationChipState.on => 'Turns location off',
        LocationChipState.off => 'Turns location on',
        LocationChipState.needsPermission => 'Turns location on',
      },
      onTap: onTap,
      child: ExcludeSemantics(
        child: GestureDetector(
          key: const Key('location-chip'),
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: Container(
            constraints: const BoxConstraints(minHeight: 38),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: background,
              borderRadius: BorderRadius.circular(19),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 18, color: iconColor),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    _label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: foreground,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The in-place stand-in for the map circle when the feature is on but
/// location is unavailable (issue #294): the map slot itself says the
/// map is off and why, with the enable action right there — never a
/// silently missing map. Preview-only, exactly like the real circle:
/// it is not part of the burn boundary, so it can never land in a
/// recorded video.
///
/// Same disc as the circle it replaces (120 px, the [MapCircle]
/// default size), with the label in a pill under it — the same shape
/// as the circle's place pill. The label deliberately does NOT live
/// inside the disc: at text scale 2.0 "Location off" wraps to three
/// lines inside the 120 px circle and the fixed-height column
/// overflowed by 29 px (layout tests, all three sizes). Under the
/// disc the text can grow and wrap with the user's text size, and
/// the whole column stays one tap target.
class MapOffPlaceholder extends StatelessWidget {
  const MapOffPlaceholder({super.key, required this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      button: true,
      enabled: onTap != null,
      label: 'Location off',
      hint: 'Turns location on',
      onTap: onTap,
      child: ExcludeSemantics(
        child: GestureDetector(
          key: const Key('map-off-placeholder'),
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 120,
                height: 120,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.black.withValues(alpha: 0.45),
                  border: Border.all(color: Colors.white, width: 2),
                ),
                child: const Center(
                  child: Icon(Icons.location_off_outlined,
                      color: Colors.white, size: 30),
                ),
              ),
              const SizedBox(height: 4),
              // Label pill under the disc (see the class doc): text
              // here wraps and grows at large text scales instead of
              // overflowing a fixed-height circle.
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.55),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('Location off',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w700)),
                    Text('Tap to turn on',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.white, fontSize: 12)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
