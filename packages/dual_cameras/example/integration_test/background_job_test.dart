import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:dual_cameras_example/captions/caption_jobs.dart';
import 'package:dual_cameras_example/captions/caption_pipeline.dart';
import 'package:dual_cameras_example/main.dart';
import 'package:dual_cameras_example/review_prompt.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

// No captionJobMain copy in this library (issue #139, proof run
// 48299303220, Defect D): the native worker now resolves the
// entrypoint library-qualified to package:dual_cameras_example/
// main.dart, so main.dart's captionJobMain is found even though
// this test file is the integration-test build's root library.
// The earlier root-library copy here was dead once the lookup
// stopped depending on the root library, and was removed.

// Issue #139 — emulator background-job proof gate (context pack comment
// 7545072559 on dzianisv/dual_cameras#139). Drives the background caption
// variant (DemoApp(backgroundCaptions: true) — the injected-flag test
// seam; the production default stays foreground) through one full job
// lifecycle on the CI emulator:
//
//   Leg A (no-speech): Auto-captions ON, record an 8 s take (the
//     emulator runs -noaudio, so the take is silent), stop → the NEW
//     job must settle succeeded + noSpeech=true with an output file,
//     and the in-app review prompt must NOT fire.
//   Leg B (burn): enqueue the committed speech fixture
//     (tools/emulator-feeds/bgjob-speech.mp4, staged by the workflow
//     into the app cacheDir) → the job must settle succeeded
//     + noSpeech=false with a burned output != the fixture, and the
//     review prompt must fire exactly once.
//   Leg C (stop): enqueue the fixture again, wait for running, assert
//     notifications are enabled, cancel → the job must settle
//     cancelled and the review count must stay 1.
//   Leg D (map): enqueue the fixture WITH a map manifest (test-written
//     PNG snapshots) → the job must settle succeeded + noSpeech=false
//     with a burned output whose bytes differ from Leg B's
//     captions-only burn (the map circle is in the frame), the
//     manifest frames dir must be deleted after completion, and the
//     review count reaches 2.
//
// Evidence: a JSON map {legs: {nospeech, burn, stop, map}, reviewRequests}
// holding each leg's raw native list() payload (id/state/stage/
// progress/output/error/noSpeech plus the native-only complete/status
// keys the Dart CaptionJob drops) is written to
// the app cacheDir (bgjob-proof.json, pulled by the workflow) and printed
// as BGJOBPROOF lines. Evidence is written even when a leg fails
// (partial evidence in a finally, then the failure rethrows).
//
// Polling pumps frames on every iteration so the app's 1 s _jobPoll
// timer runs — the review prompt fires from that poll's active→
// burn-succeeded diff, never from this test's own list() calls.
//
// Why its own test file + dispatch workflow instead of camera_flow:
// the proof needs fixture staging, a notification poller, and a
// ~35 min budget (first job downloads the ~160 MB model); folding it
// into camera_flow_test would tax every smoke run with that.

/// Speech fixture staged by .github/workflows/emulator-bgjob-proof.yml
/// into the app cacheDir (Directory.systemTemp — app-owned storage the
/// app process can always dart:io-access; the shell-created
/// /sdcard/Android/data/.../files dir denied the app process in proof
/// run 48273199568). The dart-define lets a manual run point elsewhere.
const String _fixtureOverride = String.fromEnvironment(
  'STORYCAM_SPEECH_FIXTURE',
);

/// Resolved app cacheDir (path_provider), set at test start. The
/// workflow stages the fixture into cacheDir and pulls the proof
/// JSON from cacheDir, so both paths must resolve to that exact
/// directory — proof run 48286205685 printed BGJOBPROOF lines yet
/// the pulled cache/bgjob-proof.json did not exist, and the write
/// was never verified (Defect B). Directory.systemTemp is only the
/// fallback if path_provider itself fails.
String? _tempDirPath;

String get _tempDir => _tempDirPath ?? Directory.systemTemp.path;

String get _fixturePath => _fixtureOverride.isNotEmpty
    ? _fixtureOverride
    : '$_tempDir/bgjob-speech.mp4';

String get _evidencePath => '$_tempDir/bgjob-proof.json';

const Set<String> _terminalStates = {'succeeded', 'failed', 'cancelled'};

/// Counting ReviewPrompt fake (same shape as FakeReviewPrompt in
/// test/widget_test.dart): availability true, requests counted, so the
/// legs can assert the prompt fires on burn success only.
class _CountingReviewPrompt implements ReviewPrompt {
  int requests = 0;

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<void> requestReview() async {
    requests++;
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'background caption job: no-speech, burn, stop, map (issue #139)',
    (WidgetTester tester) async {
      final CaptionJobs jobs = CaptionJobs();
      final _CountingReviewPrompt review = _CountingReviewPrompt();
      final Map<String, Object?> evidence = <String, Object?>{
        'legs': <String, Object?>{},
        'reviewRequests': 0,
      };

      Future<void> writeEvidence(String leg) async {
        evidence['reviewRequests'] = review.requests;
        final String json = jsonEncode(evidence);
        // ignore: avoid_print
        print('BGJOBPROOF leg=$leg $json');
        try {
          final File file = File(_evidencePath);
          await file.parent.create(recursive: true);
          await file.writeAsString(json, flush: true);
          // Verify the write landed at the exact path the workflow
          // pulls (Defect B, proof run 48286205685: BGJOBPROOF
          // printed, pulled file missing, failure invisible).
          final bool exists = file.existsSync();
          final int length = exists ? file.lengthSync() : -1;
          if (exists && length == json.length) {
            // ignore: avoid_print
            print(
              'BGJOBPROOF evidence written path=${file.path} '
              'bytes=$length',
            );
          } else {
            // ignore: avoid_print
            print(
              'BGJOBPROOF evidence VERIFY FAILED path=${file.path} '
              'exists=$exists bytes=$length expected=${json.length}',
            );
          }
        } catch (e) {
          // Evidence persistence is best-effort next to the BGJOBPROOF
          // print lines (the workflow greps logcat too); never mask the
          // leg's own result with a write failure.
          // ignore: avoid_print
          print('BGJOBPROOF evidence write failed: $e');
        }
      }

      Map<String, Object?> legs() => evidence['legs']! as Map<String, Object?>;

      try {
        // Resolve the cacheDir the workflow stages/pulls through
        // (path_provider), log it, and write the initial evidence
        // file immediately so the pulled path exists even if setup
        // dies before Leg A (Defect B).
        try {
          _tempDirPath = (await getTemporaryDirectory()).path;
        } catch (e) {
          // ignore: avoid_print
          print(
            'BGJOBPROOF getTemporaryDirectory failed, using '
            'systemTemp: $e',
          );
        }
        // ignore: avoid_print
        print(
          'BGJOBPROOF evidence path=$_evidencePath '
          'fixture path=$_fixturePath',
        );
        await writeEvidence('start');

        await tester.pumpWidget(
          DemoApp(backgroundCaptions: true, reviewPrompt: review),
        );
        await tester.pump();

        // Camera init (auto-init, issue #46) — same wait + one
        // 'Open camera' retry as camera_flow_test.dart.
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
            fail(
              'camera did not initialize: no Start recording after '
              '60 s + one Open camera retry + 30 s. Visible text: $status',
            );
          }
        }

        // Settings: Auto-captions ON (the background job only queues
        // when captions are on), Location circle OFF (no map manifest
        // may interfere with the caption-job legs), then close.
        await tester.tap(find.byKey(const Key('menu-settings')));
        await tester.pump();
        // Sheet-open proof is 'Location circle' (the sheet's first
        // tile, as in camera_flow_test): 'Auto-captions' sits below
        // the sheet fold and is not built until scrolled to —
        // waiting for it failed proof run 48273199568 before Leg A,
        // and looking its tile up without scrolling failed run
        // 48275656959 the same way (the ListView builds only the
        // visible window + cache extent, so the ancestor lookup
        // found 0 widgets; ensureVisible cannot help — it needs a
        // built widget). _switchFor now scrollUntilVisible's the
        // title first. Order: Location circle OFF first (top tile,
        // already built), then Auto-captions ON (scrolls down) —
        // no upward scroll back is ever needed.
        expect(
          await _waitFor(
            tester,
            find.text('Location circle'),
            const Duration(seconds: 10),
          ),
          isTrue,
          reason: 'Settings sheet did not open',
        );
        await _ensureSwitchOff(tester, 'Location circle');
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

        // ---- Leg A: no-speech -------------------------------------
        try {
          final Set<String> beforeIds =
              (await jobs.list()).map((CaptionJob j) => j.id).toSet();
          await tester.tap(find.byTooltip('Start recording'));
          await tester.pump();
          await _waitWithPump(tester, const Duration(seconds: 8));
          await tester.tap(find.byTooltip('Stop recording'));
          await tester.pump();

          final CaptionJob job = await _pollNewJobToTerminal(
            tester,
            jobs,
            beforeIds,
            const Duration(minutes: 12),
            leg: 'nospeech',
          );
          legs()['nospeech'] = await _payload(jobs, job, review.requests);
          final String dump = jsonEncode(legs()['nospeech']);
          expect(
            job.state,
            'succeeded',
            reason: 'no-speech leg: job did not succeed. Payload: $dump',
          );
          expect(
            job.noSpeech,
            isTrue,
            reason: 'no-speech leg: silent take must settle '
                'noSpeech=true. Payload: $dump',
          );
          expect(
            job.output,
            isNotNull,
            reason: 'no-speech leg: output is null. Payload: $dump',
          );
          expect(
            File(job.output!).existsSync(),
            isTrue,
            reason: 'no-speech leg: output file missing at '
                '${job.output}. Payload: $dump',
          );
          expect(
            review.requests,
            0,
            reason: 'no-speech leg: review prompt must not fire on a '
                'no-speech finish. Payload: $dump',
          );
          await writeEvidence('nospeech');
        } catch (_) {
          await writeEvidence('nospeech-failed');
          rethrow;
        }

        // ---- Leg B: burn ------------------------------------------
        List<int>? burnOutputBytes;
        try {
          final File fixture = File(_fixturePath);
          expect(
            fixture.existsSync(),
            isTrue,
            reason: 'burn leg: speech fixture missing at '
                '$_fixturePath — the workflow staging (adb push) '
                'did not land',
          );
          final String id = await jobs.enqueue(_fixturePath);
          final CaptionJob job = await _pollJobToTerminal(
            tester,
            jobs,
            id,
            const Duration(minutes: 15),
            leg: 'burn',
          );
          legs()['burn'] = await _payload(jobs, job, review.requests);
          final String dump = jsonEncode(legs()['burn']);
          expect(
            job.state,
            'succeeded',
            reason: 'burn leg: job did not succeed. Payload: $dump',
          );
          expect(
            job.noSpeech,
            isFalse,
            reason: 'burn leg: speech fixture must settle '
                'noSpeech=false. Payload: $dump',
          );
          expect(
            job.output,
            isNotNull,
            reason: 'burn leg: output is null. Payload: $dump',
          );
          expect(
            job.output,
            isNot(_fixturePath),
            reason: 'burn leg: output must be the burned file, not '
                'the fixture. Payload: $dump',
          );
          final File output = File(job.output!);
          expect(
            output.existsSync(),
            isTrue,
            reason: 'burn leg: burned output missing at '
                '${job.output}. Payload: $dump',
          );
          expect(
            output.lengthSync(),
            greaterThan(0),
            reason: 'burn leg: burned output is empty. Payload: $dump',
          );
          // Kept for Leg D: the captions+map burn of the same fixture
          // must differ byte-for-byte from this captions-only burn.
          burnOutputBytes = output.readAsBytesSync();
          // The review prompt fires from the app's 1 s _jobPoll diff;
          // give it up to 10 s after terminal, pumping frames.
          final DateTime reviewDeadline = DateTime.now().add(
            const Duration(seconds: 10),
          );
          while (
              review.requests < 1 && DateTime.now().isBefore(reviewDeadline)) {
            await tester.pump(const Duration(milliseconds: 100));
            await Future<void>.delayed(const Duration(seconds: 1));
          }
          legs()['burn'] = await _payload(jobs, job, review.requests);
          expect(
            review.requests,
            1,
            reason: 'burn leg: review prompt must fire exactly once '
                'on burn success. Payload: ${jsonEncode(legs()['burn'])}',
          );
          await writeEvidence('burn');
        } catch (_) {
          await writeEvidence('burn-failed');
          rethrow;
        }

        // ---- Leg C: stop ------------------------------------------
        try {
          final String id = await jobs.enqueue(_fixturePath);
          await _pollJobUntil(
            tester,
            jobs,
            id,
            (CaptionJob j) => j.state == 'running',
            const Duration(minutes: 3),
            leg: 'stop',
            waitingFor: "state == 'running'",
          );
          expect(
            await jobs.notificationsEnabled(),
            isTrue,
            reason: 'stop leg: notifications must be enabled while '
                'the job runs (the Stop action lives on the '
                'notification)',
          );
          await jobs.cancel(id);
          final CaptionJob job = await _pollJobToTerminal(
            tester,
            jobs,
            id,
            const Duration(minutes: 3),
            leg: 'stop',
          );
          legs()['stop'] = await _payload(jobs, job, review.requests);
          final String dump = jsonEncode(legs()['stop']);
          expect(
            job.state,
            'cancelled',
            reason: 'stop leg: cancelled job must settle cancelled. '
                'Payload: $dump',
          );
          expect(
            review.requests,
            1,
            reason: 'stop leg: review prompt must not fire on a '
                'cancelled job. Payload: $dump',
          );
          await writeEvidence('stop');
        } catch (_) {
          await writeEvidence('stop-failed');
          rethrow;
        }

        // ---- Leg D: map -------------------------------------------
        try {
          final File fixture = File(_fixturePath);
          expect(
            fixture.existsSync(),
            isTrue,
            reason: 'map leg: speech fixture missing at $_fixturePath',
          );
          // Test-written manifest: three solid-color snapshots across
          // the take. The native burner draws the snapshot into the
          // top-left circle, so any valid PNG proves the manifest
          // reached the burn; the byte difference vs Leg B is the
          // observable.
          final Directory framesDir =
              Directory('$_tempDir/map_frames_legd');
          if (framesDir.existsSync()) {
            await framesDir.delete(recursive: true);
          }
          await framesDir.create(recursive: true);
          final List<MapBurnFrame> frames = <MapBurnFrame>[];
          for (int i = 0; i < 3; i++) {
            final String name = 'map_legd_$i.png';
            await File('${framesDir.path}/$name')
                .writeAsBytes(await _solidPngBytes(), flush: true);
            frames.add(MapBurnFrame(
                file: name, tMs: i * 1000, mapVisible: true));
          }
          final MapBurnManifest manifest =
              MapBurnManifest(framesDir: framesDir.path, frames: frames);
          final String id = await jobs.enqueue(_fixturePath,
              captionsOn: true, mapManifest: manifest);
          final CaptionJob job = await _pollJobToTerminal(
            tester,
            jobs,
            id,
            const Duration(minutes: 15),
            leg: 'map',
          );
          legs()['map'] = await _payload(jobs, job, review.requests);
          final String dump = jsonEncode(legs()['map']);
          expect(
            job.state,
            'succeeded',
            reason: 'map leg: job did not succeed. Payload: $dump',
          );
          expect(
            job.noSpeech,
            isFalse,
            reason: 'map leg: speech fixture + manifest must settle '
                'noSpeech=false. Payload: $dump',
          );
          expect(
            job.output,
            isNotNull,
            reason: 'map leg: output is null. Payload: $dump',
          );
          expect(
            job.output,
            isNot(_fixturePath),
            reason: 'map leg: output must be the burned file, not '
                'the fixture. Payload: $dump',
          );
          final File output = File(job.output!);
          expect(
            output.existsSync(),
            isTrue,
            reason: 'map leg: burned output missing at '
                '${job.output}. Payload: $dump',
          );
          expect(
            output.lengthSync(),
            greaterThan(0),
            reason: 'map leg: burned output is empty. Payload: $dump',
          );
          // The map circle is in the frame: the captions+map burn
          // differs from Leg B's captions-only burn of the same
          // fixture.
          expect(
            burnOutputBytes,
            isNotNull,
            reason: 'map leg: Leg B output bytes were not captured',
          );
          expect(
            output.readAsBytesSync(),
            isNot(equals(burnOutputBytes)),
            reason: 'map leg: captions+map output is byte-identical '
                'to the captions-only burn — the manifest did not '
                'reach the burn. Payload: $dump',
          );
          // The runner deletes the frames dir after a successful
          // burn (foreground parity).
          expect(
            framesDir.existsSync(),
            isFalse,
            reason: 'map leg: frames dir must be deleted after the '
                'burn completes. Payload: $dump',
          );
          // A burn success prompts once more (Leg B was the first).
          final DateTime reviewDeadline = DateTime.now().add(
            const Duration(seconds: 10),
          );
          while (
              review.requests < 2 && DateTime.now().isBefore(reviewDeadline)) {
            await tester.pump(const Duration(milliseconds: 100));
            await Future<void>.delayed(const Duration(seconds: 1));
          }
          legs()['map'] = await _payload(jobs, job, review.requests);
          expect(
            review.requests,
            2,
            reason: 'map leg: review prompt must fire on the '
                'captions+map burn success. Payload: '
                '${jsonEncode(legs()['map'])}',
          );
          await writeEvidence('map');
        } catch (_) {
          await writeEvidence('map-failed');
          rethrow;
        }
      } finally {
        await writeEvidence('final');
      }
    },
    // Legs budget: 12 + 15 + 3 + 3 + 15 min of polling + camera init
    // and recording; the workflow job allows 90 min.
    timeout: const Timeout(Duration(minutes: 65)),
  );
}

/// A small solid-red PNG for Leg D's manifest snapshots: the native
/// burner scales it into the top-left map circle, so the content
/// only needs to be a valid, opaque image.
Future<List<int>> _solidPngBytes() async {
  final ui.PictureRecorder recorder = ui.PictureRecorder();
  final ui.Canvas canvas = ui.Canvas(recorder);
  canvas.drawRect(
    const ui.Rect.fromLTWH(0, 0, 96, 96),
    ui.Paint()..color = const ui.Color(0xFFFF0000),
  );
  final ui.Image image = await recorder.endRecording().toImage(96, 96);
  final ByteData? data =
      await image.toByteData(format: ui.ImageByteFormat.png);
  if (data == null) fail('map leg: could not encode the snapshot PNG');
  return data.buffer.asUint8List();
}

/// Evidence payload for one job: the typed CaptionJob fields plus the
/// raw native list() entry (which also carries the native-only
/// complete/status keys the Dart CaptionJob drops), output size, and
/// the review-request count at capture time.
Future<Map<String, Object?>> _payload(
  CaptionJobs jobs,
  CaptionJob job,
  int reviewRequests,
) async {
  Map<String, Object?>? raw;
  try {
    final List<dynamic>? entries =
        await CaptionJobs.channel.invokeListMethod<dynamic>('list');
    for (final dynamic entry in entries ?? const <dynamic>[]) {
      final Map<dynamic, dynamic> map = entry as Map<dynamic, dynamic>;
      if (map['id'] == job.id) {
        raw = map.map(
          (dynamic k, dynamic v) =>
              MapEntry<String, Object?>(k.toString(), v as Object?),
        );
        break;
      }
    }
  } catch (_) {
    // Raw dump is evidence enrichment; the typed fields below stand.
  }
  final String? output = job.output;
  return <String, Object?>{
    'id': job.id,
    'state': job.state,
    'stage': job.stage,
    'progress': job.progress,
    'output': output,
    'outputSize': (output != null && File(output).existsSync())
        ? File(output).lengthSync()
        : null,
    'error': job.error,
    'noSpeech': job.noSpeech,
    'reviewRequests': reviewRequests,
    'raw': raw,
  };
}

/// Polls every 2 s (pumping frames so the app's 1 s _jobPoll runs)
/// until job [id] reaches a terminal state. On timeout, fails with the
/// last payload + stage/progress/error in the message.
Future<CaptionJob> _pollJobToTerminal(
  WidgetTester tester,
  CaptionJobs jobs,
  String id,
  Duration timeout, {
  required String leg,
}) =>
    _pollJobUntil(
      tester,
      jobs,
      id,
      (CaptionJob j) => _terminalStates.contains(j.state),
      timeout,
      leg: leg,
      waitingFor: 'a terminal state',
    );

/// Polls every 2 s until job [id] satisfies [done]. Fails with the last
/// seen payload on timeout, or when the job never appears in list().
Future<CaptionJob> _pollJobUntil(
  WidgetTester tester,
  CaptionJobs jobs,
  String id,
  bool Function(CaptionJob) done,
  Duration timeout, {
  required String leg,
  required String waitingFor,
}) async {
  final DateTime deadline = DateTime.now().add(timeout);
  CaptionJob? last;
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 100));
    for (final CaptionJob job in await jobs.list()) {
      if (job.id == id) last = job;
    }
    if (last != null && done(last)) return last;
    await Future<void>.delayed(const Duration(seconds: 2));
  }
  await tester.pump();
  fail(
    '$leg leg: job $id did not reach $waitingFor within '
    '${timeout.inMinutes} min. Last payload: '
    '${last == null ? 'job never appeared in list()' : jsonEncode(await _payload(jobs, last, -1))}',
  );
}

/// Polls for a job id not in [beforeIds] (the recording's job), then
/// waits for it to reach a terminal state, within one [timeout]
/// budget covering both the enqueue and the run (the first job also
/// downloads the model).
Future<CaptionJob> _pollNewJobToTerminal(
  WidgetTester tester,
  CaptionJobs jobs,
  Set<String> beforeIds,
  Duration timeout, {
  required String leg,
}) async {
  final DateTime deadline = DateTime.now().add(timeout);
  String? newId;
  CaptionJob? last;
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 100));
    for (final CaptionJob job in await jobs.list()) {
      if (!beforeIds.contains(job.id)) {
        newId = job.id;
        last = job;
      }
    }
    if (last != null && _terminalStates.contains(last.state)) return last;
    await Future<void>.delayed(const Duration(seconds: 2));
  }
  await tester.pump();
  fail(
    '$leg leg: ${newId == null ? 'no new job appeared after stop' : 'job $newId did not reach a terminal state'} '
    'within ${timeout.inMinutes} min. Last payload: '
    '${last == null ? 'none' : jsonEncode(await _payload(jobs, last, -1))}',
  );
}

/// Polls [finder] once a second until it matches or [timeout] expires.
/// (Same helper as camera_flow_test.dart.)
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

/// Real-time wait that keeps pumping frames (recording timer, job
/// poll) instead of freezing the UI with pumpAndSettle.
Future<void> _waitWithPump(WidgetTester tester, Duration duration) async {
  final DateTime end = DateTime.now().add(duration);
  while (DateTime.now().isBefore(end)) {
    await tester.pump(const Duration(milliseconds: 500));
    await Future<void>.delayed(const Duration(seconds: 1));
  }
}

/// Reads the Switch behind the SwitchListTile titled [title] and
/// drives it ON. (Same helper as camera_flow_test.dart.)
Future<void> _ensureSwitchOn(WidgetTester tester, String title) =>
    _ensureSwitchState(tester, title, true);

/// Symmetric to [_ensureSwitchOn]: drives the switch OFF.
Future<void> _ensureSwitchOff(WidgetTester tester, String title) =>
    _ensureSwitchState(tester, title, false);

/// Drives the Switch titled [title] to [target] with a bounded
/// retry. The tap lands through the sheet's async path — the
/// switch's onChanged writes state via _updateSettings (setState +
/// _revision bump + unawaited settings-file save in main.dart) and
/// the new value only reads back after the sheet rebuilds
/// ([SHEET86] REBUILD) — so a single pump after the tap races the
/// rebuild: proof run 48296199207 read the old value and failed
/// "Location circle switch did not read OFF", while run
/// 48286205685 passed the same step on timing. Each attempt
/// re-resolves the switch, taps only when the read value differs
/// from [target] (a re-tap of a controlled Switch re-sends the same
/// target value, never the opposite), then pumps in real time for
/// up to 5 s, re-reading after every pump. Up to 3 attempts; the
/// final expect names the attempts used and the last read value.
Future<void> _ensureSwitchState(
  WidgetTester tester,
  String title,
  bool target,
) async {
  const int maxAttempts = 3;
  bool? lastValue;
  int attemptsUsed = 0;
  for (int attempt = 1; attempt <= maxAttempts; attempt++) {
    attemptsUsed = attempt;
    final Finder switchFinder = await _switchFor(tester, title);
    lastValue = tester.widget<Switch>(switchFinder).value;
    if (lastValue == target) {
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
        if (lastValue == target) {
          break;
        }
      }
    }
    if (lastValue == target) {
      break;
    }
  }
  expect(
    lastValue,
    target ? isTrue : isFalse,
    reason: '$title switch did not read ${target ? 'ON' : 'OFF'} '
        'after $attemptsUsed attempt(s); last read value: $lastValue',
  );
}

/// The Switch of the SwitchListTile titled [title]: the Switch is the
/// tile's trailing — a SIBLING of the title Text, not an ancestor — so
/// the finder goes through the SwitchListTile ancestor first.
///
/// The title is scrollUntilVisible'd before the lookup: the settings
/// sheet is a ListView in a modal bottom sheet (main.dart _sheet),
/// which builds only the visible window + cache extent, so a
/// below-fold tile (Auto-captions) has no widget at all until
/// scrolled to — the bare ancestor lookup found 0 widgets in proof
/// run 48275656959. The scrollable is scoped to the BottomSheet
/// because the camera screen behind the sheet carries its own
/// Scrollables (the filter slider's ListView), which would make the
/// default find.byType(Scrollable) ambiguous.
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
