# Lever 50 audit: Android launcher app shortcuts

Related to #139 (lever 50).

## Gap evidence

At main `0065462` StoryCam had no launcher app shortcuts: long-pressing
the launcher icon offered no shortcut into recording.

- `packages/dual_cameras/example/android/app/src/main/res/xml/shortcuts.xml`
  did not exist (contents API 404).
- `AndroidManifest.xml` carried no `android.app.shortcuts` meta-data on
  `.MainActivity`.
- `res/values/` held only `ic_launcher_background.xml` and `styles.xml` —
  no `strings.xml`, so no shortcut labels existed either.

## Fix

One static shortcut, no runtime code:

- `res/xml/shortcuts.xml` — shortcut `record`, enabled, launcher icon,
  short label "Record", long label "Record front & back", intent
  `android.intent.action.VIEW` targeting `app.storycam.MainActivity`
  (the recording screen — the same entry point as a normal launch).
- `res/values/strings.xml` — the two labels as string resources.
- `AndroidManifest.xml` — `android.app.shortcuts` meta-data on
  `.MainActivity` pointing at `@xml/shortcuts`.

Static shortcuts are read by the launcher from the APK; they appear on
API 25+ launchers that support app shortcuts and are simply absent
elsewhere. Tapping the shortcut opens the app exactly like the launcher
icon — it does not start recording by itself, and the label does not
claim it does.

## Guard for future shortcuts

- Labels stay honest: a shortcut label may only promise what tapping it
  actually does today. No shortcut may claim a feature that is not in
  the shipped build.
- If a future shortcut mentions captions, captions are Russian/English
  only — the label must not imply broader language support.
- Keep the set small (Android shows at most 4–5); each new shortcut
  needs the same audit treatment: gap, label honesty, target verified.

## Release timing

Ships in the next cut after 0.5.28 (staged at 20% when this was
written). No release is cut for this change alone.
