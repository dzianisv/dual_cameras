# Lever 57 — Android backup / device-transfer rules audit

Issue #139. Surface not covered by levers 1–56 (lever 53 was in-app
trust/support links). Audited at main `1f6daee`.

## Proven gap

`packages/dual_cameras/example/android/app/src/main/AndroidManifest.xml`
declared no `android:allowBackup`, `android:dataExtractionRules`, or
`android:fullBackupContent`, so Android Auto Backup used the platform
default: back up the whole app data dir.

The caption model (~162 MB) lives in
`getApplicationDocumentsDirectory()/sherpa-whisper-base`
(`model_manager.dart`, `_dirName = 'sherpa-whisper-base'`), which on
Android is `app_flutter/sherpa-whisper-base` under the app data dir.
The small settings stores live beside it in the same directory
(`camera_settings.dart`, `caption_language_store.dart`,
`last_failure_store.dart`).

Android Auto Backup cloud quota is 25 MB per app. With the model in
the backup set, cloud backup fails or skips once captions have been
used, so settings never restore on a new phone — and the behavior was
an unconsidered default, not a decision. Device-to-device transfer
behavior was likewise accidental.

## Fix

- Manifest: explicit `android:allowBackup="true"`,
  `android:dataExtractionRules="@xml/data_extraction_rules"`,
  `android:fullBackupContent="@xml/backup_rules"`.
- `res/xml/data_extraction_rules.xml` (API 31+): cloud backup excludes
  `root/app_flutter/sherpa-whisper-base/` only. No `<device-transfer>`
  section, so the platform default transfers everything
  device-to-device, model included — a new phone skips the 162 MB
  re-download.
- `res/xml/backup_rules.xml` (API 30 and below): same cloud exclusion.
- Settings/stores stay in cloud backup and restore on a new phone.
  The model re-downloads on first use after a cloud restore,
  hash-verified as before. Recordings live in the gallery/cache, not
  the data dir, so nothing user-created changes.
- Guard test in `example/test/widget_test.dart` asserts the manifest
  attributes and both rule files exclude exactly the model path.

## Rejected surfaces

- Per-app language picker: the app has no `supportedLocales`/UI
  localization (captions are Russian/English only); declaring locales
  would be dishonest.
- Play in-app updates: heavy dependency, Play auto-update already
  covers Play installs, and the emulator cannot prove the flow.
- Blog RSS feed: weak conversion link next to a proven quota break.

Ships in the next release cut after 0.5.28 (vc35 staged 20% on Play).
No new SEO article/locale; pcqpcq/fluttergems channels stay held
(Total impressions ~188/day, above the 131–174/day cooling band).
