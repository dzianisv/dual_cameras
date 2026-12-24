# Play implied-feature filtering audit (lever 67, 2026-12-24)

Manifest-only fix for #139, branched from main `cdb2b81`. No app
code, listing, website, or version changes; no release is cut by
this PR — the declarations ship with the next Play cut. Play stays
0.5.28 staged at 20% where stated; captions stay Russian/English
only; no ratings or download counts were added.

## Surface

Google Play device filtering for the StoryCam Android app
(`packages/dual_cameras/example/android/app/src/main/AndroidManifest.xml`).
Play decides which devices may install the app from the manifest's
`<uses-feature>` declarations. Where a feature is not declared
explicitly, Play infers it from the requested permissions.

## Gap (proven at main cdb2b81)

The manifest declares four hardware-adjacent permissions and zero
`<uses-feature>` elements (verified by code search: no
`uses-feature` anywhere in the repo at main):

- `android.permission.CAMERA` — manifest line 5
- `android.permission.RECORD_AUDIO` — line 6
- `android.permission.ACCESS_FINE_LOCATION` — line 8
- `android.permission.ACCESS_COARSE_LOCATION` — line 9

So Play infers required hardware from those permissions, including
two features the app does not actually require (autofocus and
location). Devices lacking either are filtered out of the Play
listing even though StoryCam would run on them.

## Implied features (Android documentation)

Per the Android `<uses-feature>` reference, these permissions imply
hardware features when no explicit declaration is present, and an
explicit `<uses-feature>` declaration takes precedence over the
implied one:

| Permission | Implied feature(s) |
| --- | --- |
| `CAMERA` | `android.hardware.camera`, `android.hardware.camera.autofocus` |
| `RECORD_AUDIO` | `android.hardware.microphone` |
| `ACCESS_FINE_LOCATION` / `ACCESS_COARSE_LOCATION` | `android.hardware.location` |

The fix declares all four features explicitly:
`android.hardware.camera` required, `android.hardware.microphone`
required, `android.hardware.camera.autofocus` not required,
`android.hardware.location` not required.

## Why location and autofocus are optional here

- **Location.** It only feeds the optional map circle on the camera
  screen (issue #20). `packages/dual_cameras/example/lib/map/map_location.dart`
  degrades every failure — no permission, location off, no sensor —
  to "no data": the circle falls back to a plain disc and recording
  is unaffected. Denying location does not block recording (also
  stated in the lever 64 permission-expectations audit). A device
  with no location hardware can run StoryCam; it just shows no map
  position.
- **Autofocus.** The app sets no focus mode anywhere: code search
  for `autofocus` and `focusMode` across the repo returns zero hits
  at main. Recording uses the camera's default behavior, so a
  fixed-focus camera is not a blocker.

## Why camera and microphone stay required

Dual-camera recording with sound is the product (lever 44): without
a camera there is nothing to record, and without a microphone the
recorded video has no audio track for captions. Declaring either
optional would offer the app to devices where its core function
cannot work. They are declared `android:required="true"` explicitly
so the requirement is stated, not inferred.

## Rejected alternatives

- **Microphone optional.** Rejected: there is no silent-record
  fallback in the app. Making the microphone optional without that
  code would admit devices where recording/captioning breaks.
- **Front-camera declaration** (`android.hardware.camera.front`).
  Rejected: dual recording uses front and back cameras, but the
  implied `android.hardware.camera` requirement already covers
  "has a camera"; adding a front-camera requirement would only
  narrow the audience further, and declaring it optional adds
  nothing Play does not already allow.
- **Touchscreen / leanback declarations.** Out of scope for this
  lever: no permission implies them, and TV/leanback support is a
  separate product decision, not a filtering correction.

## Verification plan

- `build-apk` workflow on the PR branch: the manifest must compile
  and package into the APK unchanged apart from the four
  declarations.
- `emulator-smoke-test` workflow on the PR branch: app still
  installs and launches (the emulator has camera/microphone, so
  required features are satisfied; optional ones change nothing).
- After the next Play cut, the Play Console device catalog /
  supported-device count should reflect location and autofocus no
  longer being required. That readback belongs to the release, not
  this PR; no device-count claim is made here.
- Test-count delta: zero. No tests added or changed; this is a
  manifest declaration plus this audit doc.

## Honesty notes

- This widens install eligibility only for devices without location
  hardware or autofocus. It does not add any capability: on such a
  device the map circle shows no position, exactly as it does today
  when location permission is denied.
- No audience-size, rating, or download claim is made; the actual
  supported-device change is only visible in Play Console after a
  release ships. Play remains 0.5.28 staged at 20% until the next
  cut, and captions remain Russian/English only.
