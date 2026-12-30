import 'dart:typed_data';

import 'package:dual_cameras_example/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';

import 'gallery_probe.dart';

// Issue #79, Track B step 2: the camera-flow instrumentation test.
// Drives the real camera flow end to end — open camera, record ONE
// 30 s take with map + captions ON, stop — and asserts the video EXISTS
// in MediaStore with duration > 0, from inside the test, via the native
// GalleryProbeChannel. Runs and passes on the CI emulator, where the
// front-vs-rear feeds-differ assertion SKIPS (same test pattern on both
// feeds); on a real device (Firebase Test Lab) the same test runs with
// --dart-define=STORYCAM_REAL_DEVICE=true and feeds-differ RUNS.
//
// UI labels (verified against lib/): the shutter carries its label as a
// Semantics label + Tooltip message, not a Text widget — so the shutter
// is found with find.byTooltip, never find.text. The switches are
// SwitchListTiles (find the Switch ancestor of the title Text). The
// Settings sheet closes with the 'Close Camera settings' tooltip button.

// Build-time flag (default false): only a real device gets distinct
// front/rear feeds. CI emulator builds pass no dart-define, so the
// feeds-differ block SKIPS and the test still passes. Test Lab builds
// pass --dart-define=STORYCAM_REAL_DEVICE=true to `flutter build apk`
// AND as base64 -Pdart-defines to `gradlew assembleAndroidTest` (the
// define must reach the test bundle, not just lib/main.dart).
const bool _realDevice = bool.fromEnvironment('STORYCAM_REAL_DEVICE');

// Same fractional boxes + thresholds as tools/preview_diff.py.
const List<double> _frontBoxFrac = <double>[0.52, 0.67, 0.76, 0.79];
const List<double> _rearBoxFrac = <double>[0.55, 0.28, 0.95, 0.45];
const double _minMeanDiff = 5.0;
const double _minMeanBrightness = 8.0;

void main() {
  final IntegrationTestWidgetsFlutterBinding binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('camera flow: 30 s take with map + captions, video in MediaStore',
      (WidgetTester tester) async {
    final int testStartEpoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final GalleryProbe probe = GalleryProbe();

    await tester.pumpWidget(const DemoApp());
    await tester.pump();

    // 1. Camera init (auto-init, issue #46): wait for 'Start recording'
    // up to 60 s, polling every 1 s. If absent, tap 'Open camera' once
    // (the retry), wait a further 30 s, then fail with a screenshot +
    // the visible status text in the failure message.
    final bool ready = await _waitFor(
      tester,
      find.byTooltip('Start recording'),
      const Duration(seconds: 60),
    );
    if (!ready) {
      if (find.byTooltip('Open camera').evaluate().isNotEmpty) {
        await tester.tap(find.byTooltip('Open camera'));
        await tester.pump();
      }
      final bool retried = await _waitFor(
        tester,
        find.byTooltip('Start recording'),
        const Duration(seconds: 30),
      );
      if (!retried) {
        final String status = tester
            .widgetList<Text>(find.byType(Text))
            .map((Text t) => t.data ?? '')
            .where((String s) => s.isNotEmpty)
            .join(' | ');
        try {
          await binding.convertFlutterSurfaceToImage();
          final List<int> shot =
              await binding.takeScreenshot('camera-flow-init-failed');
          await probe.saveScreenshot('camera-flow-init-failed.png', shot);
        } catch (_) {
          // Best-effort failure evidence only; the fail below is the signal.
        }
        fail('camera did not initialize: no Start recording after 60 s '
            '+ one Open camera retry + 30 s. Visible text: $status');
      }
    }

    // 2. Settings: verify 'Place & map on videos' ON and 'Auto-captions' ON
    // (read the switch state, tap only if OFF), then close the sheet.
    await tester.tap(find.byKey(const Key('menu-settings')));
    await tester.pump();
    expect(
      await _waitFor(
        tester,
        find.text('Place & map on videos'),
        const Duration(seconds: 10),
      ),
      isTrue,
      reason: 'Settings sheet did not open',
    );
    await _ensureSwitchOn(tester, 'Place & map on videos');
    await _ensureSwitchOn(tester, 'Auto-captions');
    await tester.tap(find.byTooltip('Close Camera settings'));
    await tester.pump();
    expect(
      await _waitFor(
        tester,
        find.byTooltip('Start recording'),
        const Duration(seconds: 10),
      ),
      isTrue,
      reason: 'camera screen did not come back after closing Settings',
    );

    // 3. Record. Mid-recording (~15 s) take one dual-preview screenshot
    // via takeScreenshot, after convertFlutterSurfaceToImage() (required
    // on Android before takeScreenshot, or the camera Texture may
    // capture black). takeScreenshot itself writes NO file anywhere —
    // it returns the PNG bytes in memory only (Flutter SDK
    // _callback_io.dart: captureScreenshot channel call) — so the PNG
    // only exists because the probe saves it. saveScreenshot writes
    // TWO copies (best-effort: a save failure must not fail the test):
    // MediaStore.Downloads (/sdcard/Download/storycam-feeds-diff.png,
    // the CI emulator `adb pull` path) and a plain file in the app's
    // external-files dir
    // (/sdcard/Android/data/app.storycam/files/storycam-feeds-diff.png).
    // Firebase Test Lab pulls NEITHER by default: the proof-gate gcloud
    // run must pass
    // --directories-to-pull /sdcard/Download,/sdcard/Android/data/app.storycam/files
    // (the Console UI has no such field). Either copy then lands in the
    // results bucket under artifacts/sdcard/... .
    await tester.tap(find.byTooltip('Start recording'));
    await tester.pump();
    final DateTime recordStart = DateTime.now();
    await _waitWithPump(tester, const Duration(seconds: 15));
    await binding.convertFlutterSurfaceToImage();
    await tester.pump();
    final List<int> screenshotBytes =
        await binding.takeScreenshot('feeds-diff');
    try {
      await probe.saveScreenshot('storycam-feeds-diff.png', screenshotBytes);
      // ignore: avoid_print
      print('FEEDS-DIFF PNG saved: /sdcard/Download/storycam-feeds-diff.png'
          ' + /sdcard/Android/data/app.storycam/files/storycam-feeds-diff.png');
    } catch (e) {
      // Best-effort evidence only: the feeds-differ assertion below runs
      // on the in-memory bytes, and a save failure must not fail the test.
      // ignore: avoid_print
      print('FEEDS-DIFF PNG save failed (best-effort, continuing): $e');
    }

    // Feeds-differ assertion: real-device-only. On the emulator it
    // prints SKIP and the test still passes.
    if (_realDevice) {
      _expectFeedsDiffer(screenshotBytes);
    } else {
      // ignore: avoid_print
      print('SKIP: feeds-differ is real-device-only');
    }

    // 4. Record 30 s total, then stop. Wait for the 'Last video' tile
    // (<= 30 s) — a secondary UI signal only; the MediaStore poll below
    // is the proof.
    final Duration elapsed = DateTime.now().difference(recordStart);
    if (elapsed < const Duration(seconds: 30)) {
      await _waitWithPump(tester, const Duration(seconds: 30) - elapsed);
    }
    await tester.tap(find.byTooltip('Stop recording'));
    await tester.pump();
    expect(
      await _waitFor(
        tester,
        find.byKey(const Key('last-video-thumbnail')),
        const Duration(seconds: 30),
      ),
      isTrue,
      reason: 'Last video tile did not appear within 30 s after stop',
    );

    // 5. MediaStore assertion via the probe: poll queryLatest() every
    // 1 s for up to 30 s and exit only when durationMs > 0 (a row with
    // durationMs == 0 means the scanner has not filled DURATION yet,
    // not a failure). Then assert row exists, durationMs > 0, size > 0,
    // dateAdded within 900 s of test start. The take-length check
    // (duration >= 25 s on the 30 s recording) is a separate
    // assertion, never the MediaStore assertion. The 25 s floor
    // (issue #146): the MediaStore/container duration excludes
    // encoder warm-up (first-keyframe latency) at start and the
    // stop-flush trim at stop, so the file reads ~2 s under the
    // wall-clock take on the CI emulator — gate run 48242760159
    // measured 27,899 ms for a nominal 30 s+ take whose MAPBURN
    // wall time was 32,604 ms with 61/61 frames captured. 25 s
    // still proves a real long recording (row exists, duration > 0,
    // size > 0, frames + feeds-diff asserted elsewhere), and a
    // broken recorder producing a few seconds still fails.
    Map<String, int>? row;
    final DateTime pollDeadline =
        DateTime.now().add(const Duration(seconds: 30));
    while (DateTime.now().isBefore(pollDeadline)) {
      row = await probe.queryLatest();
      if (row != null && row['durationMs']! > 0) {
        break;
      }
      await Future<void>.delayed(const Duration(seconds: 1));
      await tester.pump();
    }
    expect(row, isNotNull, reason: 'no video row in MediaStore');
    expect(row!['durationMs'], greaterThan(0),
        reason: 'MediaStore DURATION still 0 after the 30 s poll');
    expect(row['size'], greaterThan(0));
    final int dateAdded = row['dateAdded']!;
    expect(dateAdded, greaterThanOrEqualTo(testStartEpoch - 900));
    expect(dateAdded, lessThanOrEqualTo(testStartEpoch + 900));
    expect(row['durationMs'], greaterThanOrEqualTo(25000),
        reason: 'take-length check: 30 s recording is shorter than 25 s '
            '(file duration excludes encoder warm-up + stop trim, '
            'issue #146)');
  });
}

/// Polls [finder] once a second until it matches or [timeout] expires.
/// Returns true when the finder matched. Pumps frames while waiting so
/// the camera-init path keeps running.
Future<bool> _waitFor(
  WidgetTester tester,
  Finder finder,
  Duration timeout,
) async {
  final DateTime deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 100));
    if (finder.evaluate().isNotEmpty) {
      return true;
    }
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  await tester.pump();
  return finder.evaluate().isNotEmpty;
}

/// Real-time wait that keeps pumping frames (recording timer, map
/// ticks) instead of freezing the UI with pumpAndSettle.
Future<void> _waitWithPump(WidgetTester tester, Duration duration) async {
  final DateTime end = DateTime.now().add(duration);
  while (DateTime.now().isBefore(end)) {
    await tester.pump(const Duration(milliseconds: 500));
    await Future<void>.delayed(const Duration(seconds: 1));
  }
}

/// Reads the Switch behind the SwitchListTile titled [title] and taps
/// it only when OFF, then verifies it reads ON. Same
/// --ensure-switch-on rule as the screenshots workflow.
///
/// The Switch is the tile's `trailing` — a SIBLING of the title Text,
/// not an ancestor of it — so the finder goes through the
/// SwitchListTile ancestor first, then down to its Switch descendant.
/// (An ancestor-Switch finder matches nothing: run 43869786495.)
///
/// The title is scrollUntilVisible'd before the lookup: the settings
/// sheet is a ListView in a modal bottom sheet (main.dart _sheet),
/// which builds only the visible window + cache extent, so a
/// below-fold tile (Auto-captions) has no widget at all until
/// scrolled to — the bare ancestor lookup found 0 widgets in bgjob
/// proof run 48275656959. The scrollable is scoped to the
/// BottomSheet because the camera screen behind the sheet carries
/// its own Scrollables (the filter slider's ListView), which would
/// make the default find.byType(Scrollable) ambiguous.
Future<void> _ensureSwitchOn(WidgetTester tester, String title) async {
  // Bounded retry, same shape as background_job_test.dart: the tap
  // lands through the sheet's async path (onChanged ->
  // _updateSettings -> setState + _revision bump + unawaited
  // settings-file save in main.dart) and the new value only reads
  // back after the sheet rebuilds ([SHEET86] REBUILD), so a single
  // pump after the tap races the rebuild (bgjob proof run
  // 48296199207 failed exactly that readback). Each attempt
  // re-resolves the switch, taps only when OFF (a re-tap of a
  // controlled Switch re-sends ON, never OFF), then pumps in real
  // time for up to 5 s, re-reading after every pump. Up to 3
  // attempts; the final expect names the attempts used and the
  // last read value.
  const int maxAttempts = 3;
  bool? lastValue;
  int attemptsUsed = 0;
  for (int attempt = 1; attempt <= maxAttempts; attempt++) {
    attemptsUsed = attempt;
    final Finder switchFinder = await _switchFor(tester, title);
    lastValue = tester.widget<Switch>(switchFinder).value;
    if (lastValue == true) {
      break;
    }
    await tester.ensureVisible(switchFinder);
    await tester.pump();
    await tester.tap(switchFinder);
    final DateTime deadline = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(deadline)) {
      await tester.pump(const Duration(milliseconds: 500));
      await Future<void>.delayed(const Duration(seconds: 1));
      if (switchFinder.evaluate().length == 1) {
        lastValue = tester.widget<Switch>(switchFinder).value;
        if (lastValue == true) {
          break;
        }
      }
    }
    if (lastValue == true) {
      break;
    }
  }
  expect(
    lastValue,
    isTrue,
    reason: '$title switch did not read ON '
        'after $attemptsUsed attempt(s); last read value: $lastValue',
  );
}

/// The Switch of the SwitchListTile titled [title], scrolled into
/// view inside the settings sheet (see [_ensureSwitchOn]).
Future<Finder> _switchFor(WidgetTester tester, String title) async {
  await tester.scrollUntilVisible(
    find.text(title),
    100,
    scrollable: find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(Scrollable),
    ),
  );
  await tester.pump();
  final Finder tileFinder = find.ancestor(
    of: find.text(title),
    matching: find.byType(SwitchListTile),
  );
  expect(tileFinder, findsOneWidget, reason: 'no SwitchListTile for $title');
  final Finder switchFinder = find.descendant(
    of: tileFinder,
    matching: find.byType(Switch),
  );
  expect(switchFinder, findsOneWidget, reason: 'no Switch for $title');
  await tester.ensureVisible(switchFinder);
  await tester.pump();
  return switchFinder;
}

/// On-device front-vs-rear pixel diff on the mid-recording screenshot:
/// mean absolute per-channel diff between the two feed regions must be
/// >= 5.0, and each region's mean brightness must be >= 8.0 (below
/// which a region is not a video feed at all — the black guard).
void _expectFeedsDiffer(List<int> pngBytes) {
  final img.Image? image = img.decodePng(Uint8List.fromList(pngBytes));
  expect(image, isNotNull, reason: 'screenshot PNG did not decode');
  final ({double r, double g, double b}) front =
      _regionMean(image!, _frontBoxFrac);
  final ({double r, double g, double b}) rear =
      _regionMean(image, _rearBoxFrac);
  final double frontBrightness = (front.r + front.g + front.b) / 3;
  final double rearBrightness = (rear.r + rear.g + rear.b) / 3;
  expect(frontBrightness, greaterThanOrEqualTo(_minMeanBrightness),
      reason: 'front feed region is black (brightness $frontBrightness)');
  expect(rearBrightness, greaterThanOrEqualTo(_minMeanBrightness),
      reason: 'rear feed region is black (brightness $rearBrightness)');
  final double meanDiff = ((front.r - rear.r).abs() +
          (front.g - rear.g).abs() +
          (front.b - rear.b).abs()) /
      3;
  expect(meanDiff, greaterThanOrEqualTo(_minMeanDiff),
      reason: 'front/rear feed regions do not differ '
          '(mean diff $meanDiff < $_minMeanDiff)');
  // ignore: avoid_print
  print('FEEDS-DIFFER: PASS (mean diff ${meanDiff.toStringAsFixed(1)}, '
      'front brightness ${frontBrightness.toStringAsFixed(1)}, '
      'rear brightness ${rearBrightness.toStringAsFixed(1)})');
}

/// Mean per-channel colour of the fractional box [frac] =
/// (x0, y0, x1, y1) in [image].
({double r, double g, double b}) _regionMean(
    img.Image image, List<double> frac) {
  final int x0 = (image.width * frac[0]).floor();
  final int y0 = (image.height * frac[1]).floor();
  final int x1 = (image.width * frac[2]).ceil();
  final int y1 = (image.height * frac[3]).ceil();
  double r = 0;
  double g = 0;
  double b = 0;
  int count = 0;
  for (int y = y0; y < y1; y++) {
    for (int x = x0; x < x1; x++) {
      final img.Pixel pixel = image.getPixel(x, y);
      r += pixel.r.toDouble();
      g += pixel.g.toDouble();
      b += pixel.b.toDouble();
      count++;
    }
  }
  return (r: r / count, g: g / count, b: b / count);
}
