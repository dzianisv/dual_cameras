# Splash screen audit — lever 49

Surface: Android launch/splash screen. Not covered by levers 1-48
(lever 47 launcher icon, lever 48 website favicon/manifest).

## Proven gap (main 6a74b07)

The app UI is dark-only (`ThemeData` brightness dark, scaffold
`0xFF19181F`), but the launch surface was still the default Flutter
template:

- `res/drawable/launch_background.xml`: `@android:color/white`
- `res/drawable-v21/launch_background.xml`: `?android:colorBackground`
- No `values-v31` `windowSplashScreenBackground` (Android 12+ splash
  background fell back to the window background)
- `NormalTheme` window background `?android:colorBackground` (white
  in light mode behind the dark UI)

First open flashed unbranded white against the navy `#0D0B35` brand.

## Fix

- Both `launch_background.xml` files: solid `@color/ic_launcher_background`
  (the existing brand navy sampled from the icon art corners).
- New `values-v31/styles.xml` and `values-night-v31/styles.xml`:
  `windowSplashScreenBackground` set to the same navy. Both are needed
  because the night qualifier outranks the version qualifier in
  Android resource resolution. The splash icon stays the launcher
  icon, whose background is the same navy, so it blends in.
- `NormalTheme` window background: brand navy in light and night
  styles.

Resource-only change; no Dart/Kotlin, no new dependency. Ships in the
next release cut after 0.5.28 (production staged 20%).

## Guard

Keep launch/splash backgrounds on `@color/ic_launcher_background` so
icon, splash, and first frame stay one color. If the brand color
changes, update `ic_launcher_background.xml` only.
