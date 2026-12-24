# Lever 71 audit/design — localize launcher shortcut and widget system strings

Issue 139 (first 100 installs). Stage 2 design only: this document is the
whole change in this PR. No strings are implemented yet; implementation
waits for independent Stage 2 review PASS.

## Surface and criterion

The Play listing, screenshots, and release notes (whatsnew) already live
in 7 locales: en-US, ru-RU, es-ES, pt-BR, hi-IN, id, de-DE. A user who
installs from a localized listing then meets English on the first system
surfaces Android shows after install — the long-press launcher shortcut
and the home-screen widget picker/tile.

Criterion: those first system surfaces should match the user's language
for every locale the listing already promises. This is a consistency /
retention surface for installs the localized listing already earns, not
a new acquisition claim.

## Evidence at main 0c4c88f

Verified via the GitHub API at
`0c4c88fe67140cea065b5076419dd1961d140ea8`:

- `packages/dual_cameras/example/android/app/src/main/res/values/strings.xml`
  is the only `strings.xml`. It holds exactly 4 strings:
  - `shortcut_record_short` = "Record"
  - `shortcut_record_long` = "Record front & back"
  - `widget_label` = "Record front & back"
  - `widget_description` = "Open StoryCam to record front and back cameras at once"
- No `values-ru`, `values-es`, `values-pt`, `values-hi`, `values-in`, or
  `values-de` directory exists under `res/` (the tree at that SHA has
  only `values/`, `xml/`, and the other default resource dirs). So on a
  Russian/Spanish/Portuguese/Hindi/Indonesian/German device, Android
  falls back to the English defaults above.
- Consumers, all already wired to these string resources (no code change
  needed):
  - `res/xml/shortcuts.xml` (lever 50): `shortcutShortLabel` =
    `@string/shortcut_record_short`, `shortcutLongLabel` =
    `@string/shortcut_record_long`.
  - `res/xml/storycam_widget_info.xml` (lever 55): `description` =
    `@string/widget_description`.
  - `AndroidManifest.xml` widget receiver (lever 55): `android:label` =
    `@string/widget_label`. The application label itself is the literal
    "StoryCam" and stays as is (see Honesty limits).

Because every consumer already references `@string/...`, localization is
pure resource addition: Android picks the matching `values-<lang>`
directory by device locale automatically.

## Planned fix (implementation stage, after review PASS)

Add six files, 4 strings each, same keys and order as the default file:

- `res/values-ru/strings.xml`
- `res/values-es/strings.xml`
- `res/values-pt/strings.xml`
- `res/values-hi/strings.xml`
- `res/values-in/strings.xml`
- `res/values-de/strings.xml`

Critical qualifier note: Indonesian uses the legacy Android resource
qualifier `in`, not Play's locale code `id`. Android resource directory
qualifiers still use the old ISO 639 codes for a few languages
(Indonesian `in`, Hebrew `iw`, Yiddish `ji`); a `values-id` directory
would never match an Indonesian device and the strings would silently
fall back to English. Play Console uses modern BCP 47 (`id`), which is
why the listing locale and the resource directory legitimately differ.

Planned translations (order: `shortcut_record_short`,
`shortcut_record_long`, `widget_label`, `widget_description`):

| Locale dir | shortcut_record_short | shortcut_record_long | widget_label | widget_description |
|---|---|---|---|---|
| values-ru | Записать | Фронт и тыл сразу | Фронт и тыл сразу | Открыть StoryCam и снимать фронт и тыл сразу |
| values-es | Grabar | Grabar frontal y trasera | Grabar frontal y trasera | Abre StoryCam para grabar con la cámara frontal y trasera a la vez |
| values-pt | Gravar | Gravar frontal e traseira | Gravar frontal e traseira | Abra o StoryCam para gravar com as câmeras frontal e traseira ao mesmo tempo |
| values-hi | रिकॉर्ड करें | फ्रंट और बैक रिकॉर्ड करें | फ्रंट और बैक रिकॉर्ड करें | StoryCam खोलें और फ्रंट व बैक कैमरे से एक साथ रिकॉर्ड करें |
| values-in | Rekam | Rekam depan & belakang | Rekam depan & belakang | Buka StoryCam untuk merekam kamera depan dan belakang sekaligus |
| values-de | Aufnehmen | Front- und Rückkamera aufnehmen | Front- und Rückkamera aufnehmen | StoryCam öffnen und Front- und Rückkamera gleichzeitig aufnehmen |

XML escaping in implementation: `&` becomes `&amp;` (values-in long/label).
No other special characters need escaping; apostrophes: none present.

### Short-label length check

Android guidance for `shortcutShortLabel` is roughly 10 characters
visible; longer labels truncate gracefully in the launcher rather than
breaking layout, and the long label is shown where space allows.

| Locale | Short label | Characters | Verdict |
|---|---|---|---|
| en (default) | Record | 6 | fits |
| ru | Записать | 8 | fits |
| es | Grabar | 6 | fits |
| pt | Gravar | 6 | fits |
| hi | रिकॉर्ड करें | 12 code points | Devanagari combining marks render as ~7 visible glyphs; fits visually, worst case graceful truncation |
| in | Rekam | 5 | fits |
| de | Aufnehmen | 9 | fits |

All short labels are within or visually within guidance. Long labels and
the widget description have no hard limit; truncation there is graceful.

## Honesty limits

- This localizes only the 4 system strings above. The in-app UI remains
  English; this does not claim app localization, and no listing copy
  should imply the app itself is localized.
- Captions remain Russian/English only; nothing here changes or claims
  caption language coverage.
- The app label stays "StoryCam" in every locale (brand name, manifest
  literal, not a string resource).
- No new capability is claimed: shortcut and widget still just open the
  app's recording screen, same as the launcher icon.

## Surfaces audited and rejected

- **Notification channels** — already named and described; no unnamed /
  undescribed channel gap to fix in this lever.
- **32-bit ABI** — absence is deliberate (64-bit only build); not a gap
  to reopen here.
- **App label** — "StoryCam" is the brand name in all locales; localizing
  it would hurt recognition, rejected.
- **Landscape / tablet layouts** — out of scope for this lever; no
  evidence tying them to the localized-listing install criterion above.

## Verification plan (implementation PR)

- `build-apk` CI on the PR head: resource compilation (aapt2) is the
  proof the six new `strings.xml` files are well-formed and link; a
  malformed file or bad qualifier fails the build.
- Emulator smoke on the PR head: app installs and launches unchanged
  (no runtime code touched).
- If CI artifacts expose the APK, `aapt2 dump resources` (or
  `aapt2 dump strings`) on it to show the localized values present for
  ru/es/pt/hi/in/de; if artifacts are not available, build success plus
  the resource-compile step stands as the evidence and that limit is
  stated in the PR.
- Test-count delta: 0 expected (resources only, no Dart/Kotlin change).

## Release timing

Ships in the next cut after 0.5.28 (vc35, staged 20%). No release cut is
made for this lever; it rides the next regular release.
