import 'dart:convert';
import 'dart:io';

import 'package:dual_cameras_example/captions/caption_jobs.dart';
import 'package:dual_cameras_example/main.dart';
import 'package:dual_cameras_example/review_prompt.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

// Issue #155 — FGS demo-video driver (Play Console foreground-service
// declaration). Drives the background caption variant
// (DemoApp(backgroundCaptions: true) — the injected-flag seam from
// issue #139; the production default stays foreground until the #139
// proof gate flips it) through the exact user story the declaration
// describes, while tools/fgs_demo_record.py screen-records the
// emulator and works the notification shade from the host:
//
//   1. Camera screen -> Auto-captions ON -> record an 8 s take -> stop.
//      The recording's background caption job starts. The workflow
//      pre-stages the pinned speech-model files into the app's
//      documents dir (a returning user: model already downloaded),
//      because the CI emulator's network cannot carry the 162 MB
//      first-run download (run 48282735559: job stuck at
//      "Preparing speech model" progress 0 for 15 min). The FGS
//      story being filmed is job execution — extract, transcribe,
//      burn — which still runs for minutes on the emulator. If the
//      staged files fail ModelManager's size/SHA-256 receipt gate,
//      the job falls back to the real download.
//   2. Enqueue the committed speech fixture
//      (tools/emulator-feeds/bgjob-speech.mp4, staged by the workflow
//      into the app cacheDir) so a real caption burn completes on
//      camera: progress notification -> "Captions ready" -> burned
//      output file.
//   3. Dwell on the finished state so the recording ends on the
//      completed job, then write fgs-demo-proof.json (both legs' raw
//      native payloads) to the app cacheDir for the workflow to pull.
//
// The host recorder owns everything the test cannot do to itself:
// expanding the notification shade, pressing HOME mid-job (the FGS
// proof), and relaunching the app. This test only keeps the job
// lifecycle moving and asserts both jobs settle succeeded — a demo
// of a failed job would misrepresent the feature.
//
// Polling pumps frames on every iteration so the app's 1 s _jobPoll
// timer runs. While the host backgrounds the app (HOME, ~10 s),
// pump() simply waits for the next frame after relaunch.

const String _fixtureOverride =
    String.fromEnvironment('STORYCAM_SPEECH_FIXTURE');

// Resolved at test start from path_provider's getTemporaryDirectory()
// (the app cacheDir the workflow stages into and pulls from).
// Directory.systemTemp is NOT the cacheDir in this harness — run
// 48282735559 wrote the proof file without error yet the workflow's
// `run-as cp cache/fgs-demo-proof.json` found nothing, and the
// fixture staged into cache/ would have missed the same way.
late String _tempDirPath;

String get _fixturePath => _fixtureOverride.isNotEmpty
    ? _fixtureOverride
    : '$_tempDirPath/bgjob-speech.mp4';

String get _evidencePath => '$_tempDirPath/fgs-demo-proof.json';

const Set<String> _terminalStates = {'succeeded', 'failed', 'cancelled'};

/// Counting ReviewPrompt fake (same shape as background_job_test.dart):
/// keeps the real in-app review prompt out of the demo recording.
class _CountingReviewPrompt implements ReviewPrompt {
  int requests = 0;

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<void> requestReview() async {
    requests++;
  }

  @override
  Future<void> openStoreListing() async {}
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'FGS demo: record, background caption jobs, completion (issue #155)',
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
        print('FGSDEMO leg=$leg $json');
        try {
          final File file = File(_evidencePath);
          await file.parent.create(recursive: true);
          await file.writeAsString(json, flush: true);
        } catch (e) {
          // ignore: avoid_print
          print('FGSDEMO evidence write failed: $e');
        }
      }

      Map<String, Object?> legs() => evidence['legs']! as Map<String, Object?>;

      _tempDirPath = (await getTemporaryDirectory()).path;
      final String docsDirPath =
          (await getApplicationDocumentsDirectory()).path;
      // ignore: avoid_print
      print('FGSDEMO paths tempDir=$_tempDirPath '
          'systemTemp=${Directory.systemTemp.path} '
          'docsDir=$docsDirPath '
          'evidence=$_evidencePath fixture=$_fixturePath');

      // Model-staging guard (run 48288359929: the workflow staged
      // into files/app_flutter/ while the real documents dir is
      // app_flutter/ itself, so ModelManager saw no model and the
      // job stalled on the download the emulator cannot carry).
      // Prove staging from inside the app before any leg starts:
      // each pinned file present at its exact size with its
      // receipt, under <docsDir>/sherpa-whisper-base — the exact
      // dir ModelManager reads.
      const Map<String, int> pinnedModelSizes = <String, int>{
        'base-encoder.int8.onnx': 29122009,
        'base-decoder.int8.onnx': 130804195,
        'base-tokens.txt': 816730,
        'silero_vad.onnx': 1807522,
      };
      final Map<String, Object?> modelStagedFiles = <String, Object?>{};
      bool modelStaged = true;
      for (final MapEntry<String, int> pin in pinnedModelSizes.entries) {
        final File modelFile =
            File('$docsDirPath/sherpa-whisper-base/${pin.key}');
        final File receiptFile =
            File('$docsDirPath/sherpa-whisper-base/${pin.key}.size');
        final int size =
            await modelFile.exists() ? await modelFile.length() : -1;
        final bool receipt = await receiptFile.exists();
        modelStagedFiles[pin.key] = <String, Object?>{
          'size': size,
          'want': pin.value,
          'receipt': receipt,
        };
        if (size != pin.value || !receipt) modelStaged = false;
      }
      evidence['modelStaged'] = modelStaged;
      evidence['modelStagedFiles'] = modelStagedFiles;
      // ignore: avoid_print
      print('FGSDEMO model-staged=$modelStaged '
          'dir=$docsDirPath/sherpa-whisper-base '
          'files=${jsonEncode(modelStagedFiles)}');

      // Guarantee the proof file exists from the start: a failure in
      // camera/settings setup (before either leg runs) must still
      // leave fgs-demo-proof.json for the workflow to pull (run
      // 48279282260 died in Settings setup and produced no file).
      await writeEvidence('init');

      try {
        await tester.pumpWidget(
            DemoApp(backgroundCaptions: true, reviewPrompt: review));
        await tester.pump();

        // Camera init (auto-init, issue #46) — same wait + one
        // 'Open camera' retry as background_job_test.dart.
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
            fail('camera did not initialize: no Start recording after '
                '60 s + one Open camera retry + 30 s. Visible text: $status');
          }
        }

        // Settings: Auto-captions ON (the background job only queues
        // when captions are on), Place & map on videos OFF, then close.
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
        await _ensureSwitchOn(tester, 'Auto-captions');
        await _ensureSwitchOff(tester, 'Place & map on videos');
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

        // ---- Demo leg 1: record a take, stop, job runs ------------
        try {
          final Set<String> beforeIds =
              (await jobs.list()).map((CaptionJob j) => j.id).toSet();
          await tester.tap(find.byTooltip('Start recording'));
          await tester.pump();
          await _waitWithPump(tester, const Duration(seconds: 8));
          await tester.tap(find.byTooltip('Stop recording'));
          await tester.pump();

          // Wait for the recording's job to be running, then dwell so
          // the host recorder can film the progress notification and
          // the HOME/backgrounded beat while the job is mid-flight.
          final String recordJobId = await _waitNewJobRunning(
            tester,
            jobs,
            beforeIds,
            const Duration(minutes: 5),
          );
          await _waitWithPump(tester, const Duration(seconds: 20));

          final CaptionJob job = await _pollJobToTerminal(
            tester,
            jobs,
            recordJobId,
            const Duration(minutes: 25),
            leg: 'record',
          );
          legs()['record'] = await _payload(jobs, job, review.requests);
          final String dump = jsonEncode(legs()['record']);
          expect(job.state, 'succeeded',
              reason: 'record leg: job did not succeed. Payload: $dump');
          expect(job.output, isNotNull,
              reason: 'record leg: output is null. Payload: $dump');
          expect(File(job.output!).existsSync(), isTrue,
              reason: 'record leg: output file missing at '
                  '${job.output}. Payload: $dump');
          await writeEvidence('record');
        } catch (_) {
          await writeEvidence('record-failed');
          rethrow;
        }

        // ---- Demo leg 2: speech fixture burns real captions -------
        try {
          final File fixture = File(_fixturePath);
          expect(fixture.existsSync(), isTrue,
              reason: 'burn leg: speech fixture missing at '
                  '$_fixturePath — the workflow staging (adb push) '
                  'did not land');
          final String id = await jobs.enqueue(_fixturePath);
          await _pollJobUntil(
            tester,
            jobs,
            id,
            (CaptionJob j) => j.state == 'running',
            const Duration(minutes: 3),
            leg: 'burn',
            waitingFor: "state == 'running'",
          );
          expect(await jobs.notificationsEnabled(), isTrue,
              reason: 'burn leg: notifications must be enabled while '
                  'the job runs (the demo films the notification)');
          // Dwell mid-burn for the shade shots, then wait it out.
          await _waitWithPump(tester, const Duration(seconds: 20));
          final CaptionJob job = await _pollJobToTerminal(
            tester,
            jobs,
            id,
            const Duration(minutes: 25),
            leg: 'burn',
          );
          legs()['burn'] = await _payload(jobs, job, review.requests);
          final String dump = jsonEncode(legs()['burn']);
          expect(job.state, 'succeeded',
              reason: 'burn leg: job did not succeed. Payload: $dump');
          expect(job.noSpeech, isFalse,
              reason: 'burn leg: speech fixture must settle '
                  'noSpeech=false. Payload: $dump');
          expect(job.output, isNotNull,
              reason: 'burn leg: output is null. Payload: $dump');
          expect(job.output, isNot(_fixturePath),
              reason: 'burn leg: output must be the burned file, not '
                  'the fixture. Payload: $dump');
          final File output = File(job.output!);
          expect(output.existsSync(), isTrue,
              reason: 'burn leg: burned output missing at '
                  '${job.output}. Payload: $dump');
          expect(output.lengthSync(), greaterThan(0),
              reason: 'burn leg: burned output is empty. Payload: $dump');
          await writeEvidence('burn');
        } catch (_) {
          await writeEvidence('burn-failed');
          rethrow;
        }

        // Final dwell: end the recording on the completed-job state.
        await _waitWithPump(tester, const Duration(seconds: 15));

        // Let the host recorder's accessibility client release before
        // teardown. The recorder runs `uiautomator dump` to film the
        // notification shade; UiAutomator binds an accessibility
        // service, Android enables Flutter semantics, and the
        // framework holds a SemanticsHandle until the platform
        // disables semantics again. flutter_test's end-of-test
        // verification counts that handle as leaked if it is still
        // active (run 51311582843: both legs succeeded, then
        // "A SemanticsHandle was active at the end of the test" —
        // the recorder's last dump landed inside the final dwell
        // because the jobs now finish fast with the model staged).
        // The external client is legitimate; wait bounded for it to
        // release instead of racing it. If it never releases, the
        // teardown assertion still fires and the evidence says why.
        // Wait on the PLATFORM flag, not SemanticsBinding's:
        // testWidgets holds its own ensureSemantics() handle for the
        // whole body (semanticsEnabled defaults true), so
        // SemanticsBinding.semanticsEnabled can never read false
        // here. platformDispatcher.semanticsEnabled is exactly the
        // external client's state. Require it false sustained for
        // 15 s: the recorder dumps once per shade beat, and a
        // between-beats toggle-off must not exit the wait before
        // the terminal-beat dump re-enables semantics inside the
        // teardown window.
        final DateTime semanticsWaitStart = DateTime.now();
        DateTime? platformSemanticsOffSince;
        while (DateTime.now().difference(semanticsWaitStart) <
            const Duration(seconds: 180)) {
          if (SemanticsBinding
              .instance.platformDispatcher.semanticsEnabled) {
            platformSemanticsOffSince = null;
          } else {
            platformSemanticsOffSince ??= DateTime.now();
            if (DateTime.now().difference(platformSemanticsOffSince) >=
                const Duration(seconds: 15)) {
              break;
            }
          }
          await tester.pump(const Duration(milliseconds: 100));
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
        evidence['semanticsWaitSeconds'] =
            DateTime.now().difference(semanticsWaitStart).inSeconds;
        evidence['platformSemanticsEnabledAtEnd'] = SemanticsBinding
            .instance.platformDispatcher.semanticsEnabled;
      } catch (e) {
        // Any failure — camera/settings setup included, not just the
        // legs — writes the proof file (with whatever legs completed
        // and the error) before the failure propagates.
        evidence['error'] = '$e';
        await writeEvidence('final-failed');
        rethrow;
      } finally {
        await writeEvidence('final');
      }
    },
    // Budget: camera init + 8 s take + two job lifecycles (model
    // pre-staged by the workflow; download fallback would need the
    // full budget) + dwells; the workflow allows 105.
    timeout: const Timeout(Duration(minutes: 75)),
  );
}

/// Evidence payload for one job: typed fields + raw native list()
/// entry + output size (same shape as background_job_test.dart).
Future<Map<String, Object?>> _payload(
    CaptionJobs jobs, CaptionJob job, int reviewRequests) async {
  Map<String, Object?>? raw;
  try {
    final List<dynamic>? entries =
        await CaptionJobs.channel.invokeListMethod<dynamic>('list');
    for (final dynamic entry in entries ?? const <dynamic>[]) {
      final Map<dynamic, dynamic> map = entry as Map<dynamic, dynamic>;
      if (map['id'] == job.id) {
        raw = map.map((dynamic k, dynamic v) =>
            MapEntry<String, Object?>(k.toString(), v as Object?));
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

/// Polls every 2 s (pumping frames) until a job id not in [beforeIds]
/// is running; returns its id.
Future<String> _waitNewJobRunning(
  WidgetTester tester,
  CaptionJobs jobs,
  Set<String> beforeIds,
  Duration timeout,
) async {
  final DateTime deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 100));
    for (final CaptionJob job in await jobs.list()) {
      if (!beforeIds.contains(job.id) && job.state == 'running') {
        return job.id;
      }
    }
    await Future<void>.delayed(const Duration(seconds: 2));
  }
  fail('record leg: no new running job appeared within '
      '${timeout.inMinutes} min after stopping the recording');
}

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
  DateTime lastReport = DateTime.now();
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 100));
    for (final CaptionJob job in await jobs.list()) {
      if (job.id == id) last = job;
    }
    if (last != null && done(last)) return last;
    // Periodic progress line: a stalled job must be diagnosable
    // from the run log (moving vs stuck), not only from the final
    // timeout payload (run 48282735559).
    if (DateTime.now().difference(lastReport) >=
        const Duration(seconds: 30)) {
      lastReport = DateTime.now();
      // ignore: avoid_print
      print('FGSDEMO poll leg=$leg job=$id '
          'state=${last?.state} stage=${last?.stage} '
          'progress=${last?.progress}');
    }
    await Future<void>.delayed(const Duration(seconds: 2));
  }
  await tester.pump();
  fail('$leg leg: job $id did not reach $waitingFor within '
      '${timeout.inMinutes} min. Last payload: '
      '${last == null ? 'job never appeared in list()' : jsonEncode(await _payload(jobs, last, -1))}');
}

/// Waits [duration] while pumping frames so timers/UI keep moving.
Future<void> _waitWithPump(WidgetTester tester, Duration duration) async {
  final DateTime deadline = DateTime.now().add(duration);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 100));
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
}

/// Waits until [finder] matches, pumping frames; false on timeout.
Future<bool> _waitFor(
  WidgetTester tester,
  Finder finder,
  Duration timeout,
) async {
  final DateTime deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 100));
    if (finder.evaluate().isNotEmpty) return true;
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  return finder.evaluate().isNotEmpty;
}

/// Reads the Switch behind the SwitchListTile titled [title] and taps
/// it only when OFF, then verifies it reads ON. (Same helper as
/// background_job_test.dart.)
Future<void> _ensureSwitchOn(WidgetTester tester, String title) async {
  final Finder switchFinder = await _switchFor(tester, title);
  if (tester.widget<Switch>(switchFinder).value == false) {
    await tester.tap(switchFinder);
    await tester.pump();
  }
  expect(tester.widget<Switch>(switchFinder).value, isTrue,
      reason: '$title switch did not read ON');
}

/// Symmetric to [_ensureSwitchOn]: taps only when ON, verifies OFF.
Future<void> _ensureSwitchOff(WidgetTester tester, String title) async {
  final Finder switchFinder = await _switchFor(tester, title);
  if (tester.widget<Switch>(switchFinder).value == true) {
    await tester.tap(switchFinder);
    await tester.pump();
  }
  expect(tester.widget<Switch>(switchFinder).value, isFalse,
      reason: '$title switch did not read OFF');
}

/// The Switch of the SwitchListTile titled [title]: the Switch is the
/// tile's trailing — a SIBLING of the title Text, not an ancestor — so
/// the finder goes through the SwitchListTile ancestor first.
///
/// The settings sheet is a ListView (main.dart _sheet): its
/// SliverChildListDelegate builds only the viewport + cache extent,
/// so a below-fold tile ('Auto-captions' sits under the Map, Front
/// and Rear sections) does not exist in the tree until scrolled to.
/// Expecting it before scrolling fails with "Found 0 widgets"
/// (run 48279282260) and ensureVisible after the expect never runs —
/// so scroll the tile into existence FIRST, then expect. Scrolling
/// down to 'Auto-captions' unbuilds 'Place & map on videos' above, so the
/// scroll runs in whichever direction finds the tile.
Future<Finder> _switchFor(WidgetTester tester, String title) async {
  await _scrollTileIntoExistence(tester, title);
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

/// Scrolls the settings sheet's ListView until the tile titled
/// [title] is built (present in the tree), trying down first, then
/// up. No-op when the tile is already built.
Future<void> _scrollTileIntoExistence(
    WidgetTester tester, String title) async {
  if (find.text(title).evaluate().isNotEmpty) return;
  // The modal sheet is the last ListView in the tree (it sits above
  // the camera screen); its Scrollable is the sheet's.
  final Finder scrollable = find.descendant(
    of: find.byType(ListView).last,
    matching: find.byType(Scrollable),
  );
  try {
    await tester.scrollUntilVisible(
      find.text(title),
      200,
      scrollable: scrollable,
      maxScrolls: 30,
    );
    return;
  } catch (_) {
    // Not below (or scroll exhausted): try the other direction.
  }
  await tester.scrollUntilVisible(
    find.text(title),
    -200,
    scrollable: scrollable,
    maxScrolls: 30,
  );
}
