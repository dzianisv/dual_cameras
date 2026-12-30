import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dual_cameras_example/captions/caption_jobs.dart';
import 'package:dual_cameras_example/captions/caption_pipeline.dart';
import 'package:dual_cameras_example/main.dart';
import 'package:dual_cameras_example/review_prompt.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

import 'gallery_probe.dart';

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
//     review prompt must fire exactly once. The burned output must
//     also land in the gallery (a new MediaStore video row after
//     the job settles — issue #49 flip fix).
//   Leg C (stop): enqueue the fixture again, wait for running, assert
//     notifications are enabled, cancel → the job must settle
//     cancelled and the review count must stay 1.
//   Leg D (map): enqueue the fixture WITH a map manifest (test-written
//     solid-red PNG snapshots) → the job must settle succeeded
//     + noSpeech=false, and a decoded frame of the burned output
//     must show the snapshot red inside the map-circle region
//     (Stage 4 Finding 3: byte-difference cannot prove compositing
//     — re-encodes differ anyway and the fallback disc also changes
//     bytes; the pale fallback disc cannot satisfy red dominance).
//     Leg B's captions-only output is the negative control (its
//     circle region must NOT be red-dominant). The manifest frames
//     dir must be deleted after completion, and the review count
//     reaches 2. The burned output must also land in the gallery
//     (new MediaStore row — issue #49 flip fix).
//   Leg E (map-only): enqueue the fixture captionsOn=false + manifest
//     → succeeded + noSpeech=false with the "Map ready" stage,
//     snapshot-red pixels in the circle region, frames dir deleted,
//     review +1, and the burned output in the gallery (new MediaStore
//     row — issue #49 flip fix). (Fix-round Finding 3: this coverage
//     moved here from mock unit cases.)
//   Leg F (no-speech + manifest): enqueue Leg A's silent take
//     captionsOn=true + manifest → the runner burns map-only:
//     succeeded + noSpeech=false, output != the silent take, frames
//     dir deleted, review +1.
//   Leg G (malformed manifest): enqueue the fixture with an
//     unreadable manifest JSON (raw channel call — the typed API
//     cannot carry one) → degrades to a captions-only burn:
//     succeeded + noSpeech=false, review +1.
//   Leg H (default seam): re-pump DemoApp with NO injected
//     backgroundCaptions flag — the production Platform.isAndroid
//     default must select background jobs on the emulator: a silent
//     take queues a job settling noSpeech=true, review unchanged.
//   Leg I (retry keeps frames, Finding 1): enqueue fixture +
//     manifest, cancel mid-run → cancelled with frames intact;
//     record a take (the stale sweep runs at its start) → the
//     cancelled job's frames dir must SURVIVE; Retry → succeeded
//     with the real map burn (output differs from Leg B), frames
//     dir deleted after success, review +1.
//   Leg J (retry with frames gone, Finding 1): same cancel setup,
//     then delete the frames dir by hand → Retry must settle
//     FAILED with a "Map frames missing" error (never a fallback-
//     disc success), review unchanged.
//   Leg K (map-failure label, Finding 2): enqueue a silent take
//     whose video sample-entry type is renamed (the burn then
//     throws "no video track" after transcription finds no speech)
//     captionsOn=true + manifest → FAILED with stage and in-app
//     label "Map burn failed", review unchanged.
//   Leg L (stop during map burn, delta Finding 1): enqueue the
//     silent take captionsOn=true + manifest, wait for the "Adding
//     map to video" stage, stop → the cancelling stage (when
//     observed) reads "Stopping map burn" and the job settles
//     cancelled with stage/label "Map burn stopped", frames
//     surviving, review unchanged.
//
//   Leg M (concurrent enqueue, issue #182): enqueue three map-only
//     jobs back-to-back (the repeated-short-takes field shape) →
//     never more than one job running at a time, all three settle
//     succeeded with burned outputs, gallery save observed.
// Evidence: a JSON map {legs: {nospeech, burn, stop, map, maponly,
// nospeechmap, malformed, defaultseam, retrykeeps, retrymissing,
// mapfail, mapstop}, reviewRequests}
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

  @override
  Future<void> openStoreListing() async {}
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'background caption job: no-speech, burn, stop, map, map legs, '
    'retry, labels (issue #139)',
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
        // when captions are on), Place & map on videos OFF (no map manifest
        // may interfere with the caption-job legs), then close.
        await tester.tap(find.byKey(const Key('menu-settings')));
        await tester.pump();
        // Sheet-open proof is 'Place & map on videos' (the sheet's first
        // tile, as in camera_flow_test): 'Auto-captions' sits below
        // the sheet fold and is not built until scrolled to —
        // waiting for it failed proof run 48273199568 before Leg A,
        // and looking its tile up without scrolling failed run
        // 48275656959 the same way (the ListView builds only the
        // visible window + cache extent, so the ancestor lookup
        // found 0 widgets; ensureVisible cannot help — it needs a
        // built widget). _switchFor now scrollUntilVisible's the
        // title first. Order: Place & map on videos OFF first (top tile,
        // already built), then Auto-captions ON (scrolls down) —
        // no upward scroll back is ever needed.
        expect(
          await _waitFor(
            tester,
            find.text('Place & map on videos'),
            const Duration(seconds: 10),
          ),
          isTrue,
          reason: 'Settings sheet did not open',
        );
        await _ensureSwitchOff(tester, 'Place & map on videos');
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
        // Leg A's silent take output (the original mp4) is Leg F/K's
        // no-speech input.
        String? silentMp4;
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
          silentMp4 = job.output;
          await writeEvidence('nospeech');
        } catch (_) {
          await writeEvidence('nospeech-failed');
          rethrow;
        }

        // ---- Leg B: burn ------------------------------------------
        List<int>? burnOutputBytes;
        String? burnOutputPath;
        try {
          final File fixture = File(_fixturePath);
          expect(
            fixture.existsSync(),
            isTrue,
            reason: 'burn leg: speech fixture missing at '
                '$_fixturePath — the workflow staging (adb push) '
                'did not land',
          );
          // Gallery baseline for the flip fix: the newest MediaStore
          // video row before this leg's burn, so the gate below can
          // prove the burned output landed in the gallery.
          final Map<String, int>? galleryBaseline =
              await GalleryProbe().queryLatest();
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
          // Negative control for the pixel proof (Stage 4 Finding
          // 3): this captions-only burn's map-circle region must
          // NOT be red-dominant, so Leg D/E/I's red assertions
          // discriminate compositing from the fixture's own pixels.
          burnOutputPath = job.output;
          final ({double r, double g, double b}) control =
              await _mapCircleMeanRgb(burnOutputPath!);
          (legs()['burn']! as Map<String, Object?>)['mapCircle'] =
              <String, Object?>{
            'r': control.r,
            'g': control.g,
            'b': control.b,
          };
          expect(
            control.r - control.g,
            lessThan(110),
            reason: 'burn leg: captions-only output is already '
                'red-dominant in the map-circle region '
                '(r=${control.r} g=${control.g} b=${control.b}) — '
                'the pixel proof could not discriminate. '
                'Payload: $dump',
          );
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
          (legs()['burn']! as Map<String, Object?>)['mapCircle'] =
              <String, Object?>{
            'r': control.r,
            'g': control.g,
            'b': control.b,
          };
          // Issue #49 flip fix: the burn must reach the gallery, not
          // just the app cache — the bug was a successful burn nobody
          // could see.
          await _expectGallerySave(
            baseline: galleryBaseline,
            leg: 'burn',
            evidence: legs()['burn']! as Map<String, Object?>,
            dump: jsonEncode(legs()['burn']),
          );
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
          // Test-written manifest: three solid-red snapshots across
          // the take. The native burner draws the snapshot into the
          // top-left circle; the proof decodes a frame of the
          // burned output and asserts the snapshot red inside the
          // circle region (Stage 4 Finding 3) — the pale fallback
          // disc (#E8F0E4) and a captions-only re-encode both fail
          // that assertion.
          final Directory framesDir = Directory('$_tempDir/map_frames_legd');
          if (framesDir.existsSync()) {
            await framesDir.delete(recursive: true);
          }
          await framesDir.create(recursive: true);
          final List<MapBurnFrame> frames = <MapBurnFrame>[];
          for (int i = 0; i < 3; i++) {
            final String name = 'map_legd_$i.png';
            await File('${framesDir.path}/$name')
                .writeAsBytes(await _solidPngBytes(), flush: true);
            frames
                .add(MapBurnFrame(file: name, tMs: i * 1000, mapVisible: true));
          }
          final MapBurnManifest manifest =
              MapBurnManifest(framesDir: framesDir.path, frames: frames);
          // Gallery baseline for the flip fix (see Leg B).
          final Map<String, int>? galleryBaseline =
              await GalleryProbe().queryLatest();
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
          // The snapshot pixels are in the frame (Stage 4 Finding
          // 3): byte-difference alone cannot prove compositing, so
          // decode the output and assert red dominance in the
          // map-circle region. Leg B's output is the negative
          // control (asserted not red-dominant there).
          expect(
            burnOutputPath,
            isNotNull,
            reason: 'map leg: Leg B output path was not captured',
          );
          final ({double r, double g, double b}) mapCircle =
              await _expectMapCircleRed(
            job.output!,
            leg: 'map',
            evidence: legs()['map']! as Map<String, Object?>,
            dump: dump,
          );
          // The worker deletes the frames dir after the complete
          // write persists (Stage 4 Finding 1).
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
          (legs()['map']! as Map<String, Object?>)['mapCircle'] =
              <String, Object?>{
            'r': mapCircle.r,
            'g': mapCircle.g,
            'b': mapCircle.b,
          };
          // Issue #49 flip fix: the map burn must reach the gallery —
          // the reported bug was a burned video with the map that
          // only ever existed in the app cache.
          await _expectGallerySave(
            baseline: galleryBaseline,
            leg: 'map',
            evidence: legs()['map']! as Map<String, Object?>,
            dump: jsonEncode(legs()['map']),
          );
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

        // ---- Leg E: map-only --------------------------------------
        try {
          final int reviewBefore = review.requests;
          final (Directory framesDir, MapBurnManifest manifest) =
              await _writeManifest('map_frames_lege');
          // Gallery baseline for the flip fix (see Leg B).
          final Map<String, int>? galleryBaseline =
              await GalleryProbe().queryLatest();
          final String id = await jobs.enqueue(_fixturePath,
              captionsOn: false, mapManifest: manifest);
          final CaptionJob job = await _pollJobToTerminal(
            tester,
            jobs,
            id,
            const Duration(minutes: 10),
            leg: 'maponly',
          );
          legs()['maponly'] = await _payload(jobs, job, review.requests);
          final String dump = jsonEncode(legs()['maponly']);
          expect(
            job.state,
            'succeeded',
            reason: 'map-only leg: job did not succeed. Payload: $dump',
          );
          expect(
            job.noSpeech,
            isFalse,
            reason: 'map-only leg: a map burn is a burn success, '
                'not noSpeech. Payload: $dump',
          );
          expect(
            job.stage,
            'Map ready',
            reason: 'map-only leg: terminal stage must name the '
                'map, never captions. Payload: $dump',
          );
          expect(
            job.captionsOn,
            isFalse,
            reason: 'map-only leg: payload must carry '
                'captionsOn=false. Payload: $dump',
          );
          expect(
            job.output,
            isNot(_fixturePath),
            reason: 'map-only leg: output must be the burned file. '
                'Payload: $dump',
          );
          final File output = File(job.output!);
          expect(
            output.existsSync() && output.lengthSync() > 0,
            isTrue,
            reason: 'map-only leg: burned output missing/empty. '
                'Payload: $dump',
          );
          expect(
            output.readAsBytesSync(),
            isNot(equals(burnOutputBytes)),
            reason: 'map-only leg: output is byte-identical to the '
                'captions-only burn — the map did not reach the '
                'burn (or captions leaked in). Payload: $dump',
          );
          // Pixel proof (Stage 4 Finding 3): the snapshot red must
          // be inside the map-circle region of the decoded output
          // — the native map-only path composited the snapshots,
          // not a fallback disc or a captions-only re-encode.
          final ({double r, double g, double b}) mapCircle =
              await _expectMapCircleRed(
            job.output!,
            leg: 'maponly',
            evidence: legs()['maponly']! as Map<String, Object?>,
            dump: dump,
          );
          expect(
            framesDir.existsSync(),
            isFalse,
            reason: 'map-only leg: frames dir must be deleted '
                'after the burn completes. Payload: $dump',
          );
          await _expectReview(tester, review, reviewBefore + 1, 'maponly');
          legs()['maponly'] = await _payload(jobs, job, review.requests);
          (legs()['maponly']! as Map<String, Object?>)['mapCircle'] =
              <String, Object?>{
            'r': mapCircle.r,
            'g': mapCircle.g,
            'b': mapCircle.b,
          };
          // Issue #49 flip fix: the map-only burn must reach the
          // gallery too.
          await _expectGallerySave(
            baseline: galleryBaseline,
            leg: 'maponly',
            evidence: legs()['maponly']! as Map<String, Object?>,
            dump: jsonEncode(legs()['maponly']),
          );
          await writeEvidence('maponly');
        } catch (_) {
          await writeEvidence('maponly-failed');
          rethrow;
        }

        // ---- Leg F: no-speech + manifest --------------------------
        try {
          final int reviewBefore = review.requests;
          expect(
            silentMp4,
            isNotNull,
            reason: 'no-speech+map leg: Leg A silent take missing',
          );
          final (Directory framesDir, MapBurnManifest manifest) =
              await _writeManifest('map_frames_legf');
          final String id = await jobs.enqueue(silentMp4!,
              captionsOn: true, mapManifest: manifest);
          final CaptionJob job = await _pollJobToTerminal(
            tester,
            jobs,
            id,
            const Duration(minutes: 10),
            leg: 'nospeechmap',
          );
          legs()['nospeechmap'] = await _payload(jobs, job, review.requests);
          final String dump = jsonEncode(legs()['nospeechmap']);
          expect(
            job.state,
            'succeeded',
            reason: 'no-speech+map leg: job did not succeed. '
                'Payload: $dump',
          );
          expect(
            job.noSpeech,
            isFalse,
            reason: 'no-speech+map leg: no speech + manifest must '
                'burn map-only (noSpeech=false), not settle as '
                'no-speech. Payload: $dump',
          );
          expect(
            job.output,
            isNot(silentMp4),
            reason: 'no-speech+map leg: output must be the burned '
                'file, not the silent original. Payload: $dump',
          );
          final File output = File(job.output!);
          expect(
            output.existsSync() && output.lengthSync() > 0,
            isTrue,
            reason: 'no-speech+map leg: burned output '
                'missing/empty. Payload: $dump',
          );
          expect(
            framesDir.existsSync(),
            isFalse,
            reason: 'no-speech+map leg: frames dir must be '
                'deleted after the burn completes. Payload: $dump',
          );
          await _expectReview(tester, review, reviewBefore + 1, 'nospeechmap');
          legs()['nospeechmap'] = await _payload(jobs, job, review.requests);
          await writeEvidence('nospeechmap');
        } catch (_) {
          await writeEvidence('nospeechmap-failed');
          rethrow;
        }

        // ---- Leg G: malformed manifest ----------------------------
        try {
          final int reviewBefore = review.requests;
          // The typed enqueue cannot carry a malformed manifest;
          // the raw channel call is the same one CaptionJobs makes.
          final String? id =
              await CaptionJobs.channel.invokeMethod<String>('enqueue', {
            'mp4': _fixturePath,
            'language': '',
            'captionsOn': true,
            'mapManifest': '{not json',
          });
          expect(id, isNotNull,
              reason: 'malformed leg: raw enqueue returned no id');
          final CaptionJob job = await _pollJobToTerminal(
            tester,
            jobs,
            id!,
            const Duration(minutes: 15),
            leg: 'malformed',
          );
          legs()['malformed'] = await _payload(jobs, job, review.requests);
          final String dump = jsonEncode(legs()['malformed']);
          expect(
            job.state,
            'succeeded',
            reason: 'malformed leg: an unreadable manifest must '
                'degrade to a captions-only burn, not fail the '
                'job. Payload: $dump',
          );
          expect(
            job.noSpeech,
            isFalse,
            reason: 'malformed leg: speech fixture must settle '
                'noSpeech=false. Payload: $dump',
          );
          expect(
            job.output,
            isNot(_fixturePath),
            reason: 'malformed leg: output must be the burned '
                'file. Payload: $dump',
          );
          await _expectReview(tester, review, reviewBefore + 1, 'malformed');
          legs()['malformed'] = await _payload(jobs, job, review.requests);
          await writeEvidence('malformed');
        } catch (_) {
          await writeEvidence('malformed-failed');
          rethrow;
        }

        // ---- Leg H: default seam (no injected flag) ---------------
        try {
          final int reviewBefore = review.requests;
          // NO backgroundCaptions argument: the production default
          // (Platform.isAndroid) must select background jobs on
          // the emulator end-to-end (Finding 3b).
          await tester.pumpWidget(DemoApp(reviewPrompt: review));
          await tester.pump();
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
            expect(
              await _waitFor(
                tester,
                find.byTooltip('Start recording'),
                const Duration(seconds: 30),
              ),
              isTrue,
              reason: 'default-seam leg: camera did not '
                  're-initialize after the flagless re-pump',
            );
          }
          // Settings persist across the re-pump; re-assert them so
          // the leg does not depend on that persistence.
          await tester.tap(find.byKey(const Key('menu-settings')));
          await tester.pump();
          expect(
            await _waitFor(
              tester,
              find.text('Place & map on videos'),
              const Duration(seconds: 10),
            ),
            isTrue,
            reason: 'default-seam leg: Settings sheet did not open',
          );
          await _ensureSwitchOff(tester, 'Place & map on videos');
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
            reason: 'default-seam leg: camera screen did not '
                'come back after closing Settings',
          );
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
            leg: 'defaultseam',
          );
          legs()['defaultseam'] = await _payload(jobs, job, review.requests);
          final String dump = jsonEncode(legs()['defaultseam']);
          expect(
            job.state,
            'succeeded',
            reason: 'default-seam leg: the flagless launch must '
                'queue a background job that succeeds (a '
                'foreground launch queues none and this poll '
                'times out). Payload: $dump',
          );
          expect(
            job.noSpeech,
            isTrue,
            reason: 'default-seam leg: silent take must settle '
                'noSpeech=true. Payload: $dump',
          );
          expect(
            review.requests,
            reviewBefore,
            reason: 'default-seam leg: review prompt must not '
                'fire on a no-speech finish. Payload: $dump',
          );
          await writeEvidence('defaultseam');
        } catch (_) {
          await writeEvidence('defaultseam-failed');
          rethrow;
        }

        // ---- Leg I: retry keeps frames (Finding 1) ----------------
        try {
          final (Directory framesDir, MapBurnManifest manifest) =
              await _writeManifest('map_frames_legi');
          final String id = await jobs.enqueue(_fixturePath,
              captionsOn: true, mapManifest: manifest);
          await _pollJobUntil(
            tester,
            jobs,
            id,
            (CaptionJob j) => j.state == 'running',
            const Duration(minutes: 3),
            leg: 'retrykeeps',
            waitingFor: "state == 'running'",
          );
          await jobs.cancel(id);
          final CaptionJob cancelled = await _pollJobToTerminal(
            tester,
            jobs,
            id,
            const Duration(minutes: 3),
            leg: 'retrykeeps',
          );
          expect(
            cancelled.state,
            'cancelled',
            reason: 'retry-keeps leg: setup job must settle '
                'cancelled. Payload: '
                '${jsonEncode(await _payload(jobs, cancelled, review.requests))}',
          );
          expect(
            framesDir.existsSync(),
            isTrue,
            reason: 'retry-keeps leg: frames dir must survive '
                'the cancel (only a recorded success deletes it)',
          );
          // The next take runs the stale sweep at its start: the
          // cancelled (retryable) job's frames must survive it.
          final Set<String> beforeIds =
              (await jobs.list()).map((CaptionJob j) => j.id).toSet();
          await tester.tap(find.byTooltip('Start recording'));
          await tester.pump();
          await _waitWithPump(tester, const Duration(seconds: 3));
          await tester.tap(find.byTooltip('Stop recording'));
          await tester.pump();
          final CaptionJob takeJob = await _pollNewJobToTerminal(
            tester,
            jobs,
            beforeIds,
            const Duration(minutes: 12),
            leg: 'retrykeeps',
          );
          expect(
            takeJob.state,
            'succeeded',
            reason: 'retry-keeps leg: the sweep take job must '
                'settle. Payload: '
                '${jsonEncode(await _payload(jobs, takeJob, review.requests))}',
          );
          expect(
            framesDir.existsSync(),
            isTrue,
            reason: 'retry-keeps leg: the next take\'s stale '
                'sweep deleted a cancelled job\'s frames — a '
                'retry would burn fallback discs (Finding 1a)',
          );
          final int reviewBefore = review.requests;
          final String? retryId = await jobs.retry(id);
          expect(retryId, id,
              reason: 'retry-keeps leg: retry must requeue the '
                  'same job');
          final CaptionJob job = await _pollJobToTerminal(
            tester,
            jobs,
            id,
            const Duration(minutes: 15),
            leg: 'retrykeeps',
          );
          legs()['retrykeeps'] = <String, Object?>{
            ...await _payload(jobs, job, review.requests),
            'sweepSurvived': true,
          };
          final String dump = jsonEncode(legs()['retrykeeps']);
          expect(
            job.state,
            'succeeded',
            reason: 'retry-keeps leg: retry must succeed. '
                'Payload: $dump',
          );
          expect(
            job.noSpeech,
            isFalse,
            reason: 'retry-keeps leg: speech fixture + manifest '
                'must settle noSpeech=false. Payload: $dump',
          );
          expect(
            job.output,
            isNot(_fixturePath),
            reason: 'retry-keeps leg: output must be the burned '
                'file. Payload: $dump',
          );
          final File output = File(job.output!);
          expect(
            output.existsSync() && output.lengthSync() > 0,
            isTrue,
            reason: 'retry-keeps leg: burned output '
                'missing/empty. Payload: $dump',
          );
          expect(
            output.readAsBytesSync(),
            isNot(equals(burnOutputBytes)),
            reason: 'retry-keeps leg: retry output matches the '
                'captions-only burn — the real map did not burn. '
                'Payload: $dump',
          );
          // Pixel proof (Stage 4 Finding 3): the retry burned the
          // real snapshots — red dominance in the circle region,
          // which a fallback-disc burn cannot satisfy.
          final ({double r, double g, double b}) mapCircle =
              await _expectMapCircleRed(
            job.output!,
            leg: 'retrykeeps',
            evidence: legs()['retrykeeps']! as Map<String, Object?>,
            dump: dump,
          );
          expect(
            framesDir.existsSync(),
            isFalse,
            reason: 'retry-keeps leg: frames dir must be '
                'deleted once the retry success is recorded. '
                'Payload: $dump',
          );
          await _expectReview(tester, review, reviewBefore + 1, 'retrykeeps');
          legs()['retrykeeps'] = <String, Object?>{
            ...await _payload(jobs, job, review.requests),
            'sweepSurvived': true,
            'mapCircle': <String, Object?>{
              'r': mapCircle.r,
              'g': mapCircle.g,
              'b': mapCircle.b,
            },
          };
          await writeEvidence('retrykeeps');
        } catch (_) {
          await writeEvidence('retrykeeps-failed');
          rethrow;
        }

        // ---- Leg J: retry with frames gone (Finding 1) ------------
        try {
          final int reviewBefore = review.requests;
          final (Directory framesDir, MapBurnManifest manifest) =
              await _writeManifest('map_frames_legj');
          final String id = await jobs.enqueue(_fixturePath,
              captionsOn: true, mapManifest: manifest);
          await _pollJobUntil(
            tester,
            jobs,
            id,
            (CaptionJob j) => j.state == 'running',
            const Duration(minutes: 3),
            leg: 'retrymissing',
            waitingFor: "state == 'running'",
          );
          await jobs.cancel(id);
          final CaptionJob cancelled = await _pollJobToTerminal(
            tester,
            jobs,
            id,
            const Duration(minutes: 3),
            leg: 'retrymissing',
          );
          expect(
            cancelled.state,
            'cancelled',
            reason: 'retry-missing leg: setup job must settle '
                'cancelled. Payload: '
                '${jsonEncode(await _payload(jobs, cancelled, review.requests))}',
          );
          await framesDir.delete(recursive: true);
          expect(framesDir.existsSync(), isFalse,
              reason: 'retry-missing leg: manual frames deletion '
                  'did not land');
          await jobs.retry(id);
          final CaptionJob job = await _pollJobToTerminal(
            tester,
            jobs,
            id,
            const Duration(minutes: 5),
            leg: 'retrymissing',
          );
          legs()['retrymissing'] = await _payload(jobs, job, review.requests);
          final String dump = jsonEncode(legs()['retrymissing']);
          expect(
            job.state,
            'failed',
            reason: 'retry-missing leg: retry into missing '
                'frames must fail honestly, never burn fallback '
                'discs and report success. Payload: $dump',
          );
          expect(
            (job.error ?? '').toLowerCase(),
            contains('frames'),
            reason: 'retry-missing leg: the failure must name '
                'the missing frames. Payload: $dump',
          );
          expect(
            job.ready,
            isFalse,
            reason: 'retry-missing leg: a frames-missing failure '
                'must not present a ready output. Payload: $dump',
          );
          expect(
            review.requests,
            reviewBefore,
            reason: 'retry-missing leg: review prompt must not '
                'fire on the honest failure. Payload: $dump',
          );
          await writeEvidence('retrymissing');
        } catch (_) {
          await writeEvidence('retrymissing-failed');
          rethrow;
        }

        // ---- Leg K: map-failure label (Finding 2) -----------------
        try {
          final int reviewBefore = review.requests;
          expect(
            silentMp4,
            isNotNull,
            reason: 'map-fail leg: Leg A silent take missing',
          );
          // Force the burn-phase throw: rename the silent take's
          // video sample-entry type (avc1 -> zzzz inside stsd), so
          // audio extraction + transcription still succeed (no
          // speech) but the burner finds no video track and
          // throws. That is exactly captions-on + no-speech + map
          // burn failure.
          final File patched = File('$_tempDir/legk_silent.mp4');
          await patched.writeAsBytes(
            _renameVideoSampleEntry(File(silentMp4).readAsBytesSync()),
            flush: true,
          );
          final (Directory framesDir, MapBurnManifest manifest) =
              await _writeManifest('map_frames_legk');
          final String id = await jobs.enqueue(patched.path,
              captionsOn: true, mapManifest: manifest);
          final CaptionJob job = await _pollJobToTerminal(
            tester,
            jobs,
            id,
            const Duration(minutes: 10),
            leg: 'mapfail',
          );
          legs()['mapfail'] = await _payload(jobs, job, review.requests);
          final String dump = jsonEncode(legs()['mapfail']);
          expect(
            job.state,
            'failed',
            reason: 'map-fail leg: the forced burn failure must '
                'settle failed. Payload: $dump',
          );
          expect(
            job.stage,
            contains('Map burn failed'),
            reason: 'map-fail leg: worker stage must name the '
                'map burn failure (Finding 2). Payload: $dump',
          );
          expect(
            job.label,
            contains('Map burn failed'),
            reason: 'map-fail leg: in-app label must read "Map '
                'burn failed", not "Captions failed" '
                '(Finding 2). Payload: $dump',
          );
          expect(
            framesDir.existsSync(),
            isTrue,
            reason: 'map-fail leg: frames must survive the '
                'failed burn for a retry. Payload: $dump',
          );
          expect(
            review.requests,
            reviewBefore,
            reason: 'map-fail leg: review prompt must not fire '
                'on a failed burn. Payload: $dump',
          );
          await writeEvidence('mapfail');
        } catch (_) {
          await writeEvidence('mapfail-failed');
          rethrow;
        }

        // ---- Leg L: stop during map burn (delta Finding 1) -------
        try {
          final int reviewBefore = review.requests;
          expect(
            silentMp4,
            isNotNull,
            reason: 'map-stop leg: Leg A silent take missing',
          );
          final (Directory framesDir, MapBurnManifest manifest) =
              await _writeManifest('map_frames_legl');
          final String id = await jobs.enqueue(silentMp4,
              captionsOn: true, mapManifest: manifest);
          // Wait for the map burn itself: captions-on + no speech
          // reaches "Adding map to video" with the record's
          // mapOnly still false (the runner reports it only on
          // settle) — the exact state the delta finding names.
          await _pollJobUntil(
            tester,
            jobs,
            id,
            (CaptionJob j) => j.stage == 'Adding map to video',
            const Duration(minutes: 5),
            leg: 'mapstop',
            waitingFor: "stage == 'Adding map to video'",
          );
          await jobs.cancel(id);
          // Poll fast through the cancelling window: whenever the
          // cancelling state is observed, its stage must name the
          // map burn ("Stopping map burn"), never captions.
          String? cancellingStage;
          CaptionJob? settled;
          final DateTime deadline = DateTime.now().add(
            const Duration(minutes: 5),
          );
          while (DateTime.now().isBefore(deadline)) {
            await tester.pump(const Duration(milliseconds: 100));
            for (final CaptionJob j in await jobs.list()) {
              if (j.id != id) continue;
              if (j.state == 'cancelling') cancellingStage = j.stage;
              if (_terminalStates.contains(j.state)) settled = j;
            }
            if (settled != null) break;
            await Future<void>.delayed(const Duration(milliseconds: 500));
          }
          expect(
            settled,
            isNotNull,
            reason: 'map-stop leg: job did not settle within '
                '5 min of the stop',
          );
          final CaptionJob job = settled!;
          legs()['mapstop'] = <String, Object?>{
            ...await _payload(jobs, job, review.requests),
            'cancellingStage': cancellingStage,
          };
          final String dump = jsonEncode(legs()['mapstop']);
          if (cancellingStage != null) {
            expect(
              cancellingStage,
              'Stopping map burn',
              reason: 'map-stop leg: the cancelling stage must '
                  'name the burn in flight, not captions '
                  '(delta Finding 1). Payload: $dump',
            );
          }
          expect(
            job.state,
            'cancelled',
            reason: 'map-stop leg: stopped map burn must settle '
                'cancelled. Payload: $dump',
          );
          expect(
            job.stage,
            'Map burn stopped',
            reason: 'map-stop leg: worker stage must read "Map '
                'burn stopped", not "Captions stopped" '
                '(delta Finding 1). Payload: $dump',
          );
          expect(
            job.label,
            contains('Map burn stopped'),
            reason: 'map-stop leg: in-app label must read "Map '
                'burn stopped" (delta Finding 1). Payload: $dump',
          );
          expect(
            framesDir.existsSync(),
            isTrue,
            reason: 'map-stop leg: frames must survive the '
                'stopped burn for a retry. Payload: $dump',
          );
          expect(
            review.requests,
            reviewBefore,
            reason: 'map-stop leg: review prompt must not fire '
                'on a stopped burn. Payload: $dump',
          );
          await writeEvidence('mapstop');
        } catch (_) {
          await writeEvidence('mapstop-failed');
          rethrow;
        }

        // ---- Leg M: concurrent enqueue (issue #182) ---------------
        // STORYCAM-2 field shape: several short takes stopped in
        // quick succession each enqueue a job. Jobs must run one at
        // a time (CaptionJobWorker jobMutex) — parallel workers
        // raced MapRenderer's singleton bitmap cache and stacked
        // MediaCodec pairs. Enqueue three map-only jobs back-to-back
        // (no transcription wait), poll every state, and assert the
        // running count never exceeds one while all three succeed.
        try {
          final Map<String, int>? galleryBaseline =
              await GalleryProbe().queryLatest();
          final List<String> ids = <String>[];
          for (int i = 0; i < 3; i++) {
            final (Directory _, MapBurnManifest manifest) =
                await _writeManifest('map_frames_legm$i');
            ids.add(await jobs.enqueue(_fixturePath,
                captionsOn: false, mapManifest: manifest));
          }
          int maxRunning = 0;
          bool sawQueuedWhileRunning = false;
          final Map<String, CaptionJob> settled = <String, CaptionJob>{};
          final DateTime deadline = DateTime.now().add(
            const Duration(minutes: 15),
          );
          while (DateTime.now().isBefore(deadline) &&
              settled.length < ids.length) {
            await tester.pump(const Duration(milliseconds: 100));
            final List<CaptionJob> mine = (await jobs.list())
                .where((CaptionJob j) => ids.contains(j.id))
                .toList();
            final int running =
                mine.where((CaptionJob j) => j.state == 'running').length;
            if (running > maxRunning) maxRunning = running;
            if (running >= 1 &&
                mine.any((CaptionJob j) => j.state == 'queued')) {
              sawQueuedWhileRunning = true;
            }
            for (final CaptionJob j in mine) {
              if (_terminalStates.contains(j.state)) settled[j.id] = j;
            }
            if (settled.length < ids.length) {
              await Future<void>.delayed(
                  const Duration(milliseconds: 500));
            }
          }
          legs()['concurrent'] = <String, Object?>{
            'state': settled.length == ids.length &&
                    settled.values
                        .every((CaptionJob j) => j.state == 'succeeded')
                ? 'succeeded'
                : 'incomplete',
            'maxRunning': maxRunning,
            'sawQueuedWhileRunning': sawQueuedWhileRunning,
            'jobs': <Object?>[
              for (final String id in ids)
                if (settled[id] != null)
                  await _payload(jobs, settled[id]!, review.requests),
            ],
          };
          final String dump = jsonEncode(legs()['concurrent']);
          expect(
            settled.length,
            ids.length,
            reason: 'concurrent leg: not all jobs settled within '
                '15 min. Payload: $dump',
          );
          expect(
            maxRunning,
            lessThanOrEqualTo(1),
            reason: 'concurrent leg: more than one caption job ran '
                'at a time (issue #182 serialization broken). '
                'Payload: $dump',
          );
          expect(
            sawQueuedWhileRunning,
            isTrue,
            reason: 'concurrent leg: never observed a queued job '
                'waiting behind a running one — the leg did not '
                'exercise the queue. Payload: $dump',
          );
          for (final CaptionJob job in settled.values) {
            expect(
              job.state,
              'succeeded',
              reason: 'concurrent leg: job ${job.id} did not '
                  'succeed. Payload: $dump',
            );
            expect(
              job.output != null &&
                  File(job.output!).existsSync() &&
                  File(job.output!).lengthSync() > 0,
              isTrue,
              reason: 'concurrent leg: job ${job.id} burned output '
                  'missing/empty. Payload: $dump',
            );
          }
          await _expectGallerySave(
            baseline: galleryBaseline,
            leg: 'concurrent',
            evidence: legs()['concurrent']! as Map<String, Object?>,
            dump: dump,
          );
          await writeEvidence('concurrent');
        } catch (_) {
          await writeEvidence('concurrent-failed');
          rethrow;
        }
      } finally {
        await writeEvidence('final');
      }
    },
    // Legs budget: A–D 12 + 15 + 3 + 3 + 15, E–K ~45 min of
    // polling worst case + camera inits and recordings; the
    // workflow job allows 120 min. Typical runs are far under:
    // the model is warm after Leg A and most legs settle in
    // 1–3 min.
    timeout: const Timeout(Duration(minutes: 100)),
  );
}

/// Decode one frame of [videoPath] through the app's thumbnail
/// channel (native MediaMetadataRetriever, frame at 1500 ms — the
/// tMs=1000 snapshot is in effect) and return the mean RGB inside
/// the map-circle region. Geometry mirrors MapRenderer (design
/// §4): diameter = w*120/412, padding = w*16/412 on both axes,
/// circle at (padding, padding). The sampled square is the
/// circle's inner ±20%-of-diameter box around its center — safely
/// inside the circle, away from edge anti-aliasing and from the
/// fallback disc's N badge at the top. The frame is decoded at
/// maxWidth 640 (the fixture's native width), so the region math
/// runs on real pixels.
Future<({double r, double g, double b})> _mapCircleMeanRgb(
    String videoPath) async {
  const MethodChannel thumbnailChannel =
      MethodChannel('dual_cameras_example/thumbnail');
  final Uint8List? jpeg = await thumbnailChannel.invokeMethod<Uint8List>(
    'videoThumbnail',
    <String, Object?>{
      'path': videoPath,
      'maxWidth': 640,
      'quality': 100,
      'timeMs': 1500,
    },
  );
  if (jpeg == null) {
    fail('map pixel proof: thumbnail channel returned no frame for '
        '$videoPath');
  }
  final ui.Codec codec = await ui.instantiateImageCodec(jpeg);
  final ui.FrameInfo frame = await codec.getNextFrame();
  final ui.Image image = frame.image;
  final ByteData? data =
      await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  if (data == null) {
    fail('map pixel proof: could not read decoded frame pixels for '
        '$videoPath');
  }
  final int w = image.width;
  final int h = image.height;
  final double d = w * 120 / 412;
  final double padding = w * 16 / 412;
  final double cx = padding + d / 2;
  final double cy = padding + d / 2;
  final int x0 = (cx - d * 0.2).floor().clamp(0, w - 1);
  final int x1 = (cx + d * 0.2).ceil().clamp(0, w - 1);
  final int y0 = (cy - d * 0.2).floor().clamp(0, h - 1);
  final int y1 = (cy + d * 0.2).ceil().clamp(0, h - 1);
  double sumR = 0, sumG = 0, sumB = 0;
  int count = 0;
  for (int y = y0; y <= y1; y += 2) {
    for (int x = x0; x <= x1; x += 2) {
      final int offset = (y * w + x) * 4;
      sumR += data.getUint8(offset);
      sumG += data.getUint8(offset + 1);
      sumB += data.getUint8(offset + 2);
      count++;
    }
  }
  image.dispose();
  codec.dispose();
  return (r: sumR / count, g: sumG / count, b: sumB / count);
}

/// Assert the solid-red snapshot composited into [videoPath]'s
/// map-circle region (Stage 4 Finding 3): red dominance the pale
/// fallback disc (#E8F0E4: r-g = -8) and a captions-only re-encode
/// cannot satisfy. Records the sampled means into [evidence] and
/// returns them so the caller can re-record after a payload
/// refresh.
Future<({double r, double g, double b})> _expectMapCircleRed(
  String videoPath, {
  required String leg,
  required Map<String, Object?> evidence,
  required String dump,
}) async {
  final ({double r, double g, double b}) mean =
      await _mapCircleMeanRgb(videoPath);
  evidence['mapCircle'] = <String, Object?>{
    'r': mean.r,
    'g': mean.g,
    'b': mean.b,
  };
  expect(
    mean.r,
    greaterThan(190),
    reason: '$leg leg: map-circle region is not snapshot-red '
        '(r=${mean.r} g=${mean.g} b=${mean.b}) — the snapshots did '
        'not composite into the output. Payload: $dump',
  );
  expect(
    mean.r - mean.g,
    greaterThan(110),
    reason: '$leg leg: map-circle region lacks red dominance '
        '(r-g=${mean.r - mean.g}) — fallback disc or missing map. '
        'Payload: $dump',
  );
  expect(
    mean.r - mean.b,
    greaterThan(110),
    reason: '$leg leg: map-circle region lacks red dominance '
        '(r-b=${mean.r - mean.b}) — fallback disc or missing map. '
        'Payload: $dump',
  );
  return mean;
}

/// Assert the leg's burn reached the gallery (issue #49 flip fix):
/// the background runner saves the burned output with Gal, so a new
/// MediaStore video row must appear after the job settles. [baseline]
/// is the newest row observed before the leg's enqueue (null when the
/// gallery was empty); the gate polls until a row with a later
/// DATE_ADDED appears, then records it into [evidence] as
/// `gallerySaved: true` with the row's size/dateAdded/durationMs.
/// The duration column is recorded but not asserted: the MediaStore
/// scanner fills DURATION asynchronously and a row can sit at 0 for
/// a while after the insert.
Future<void> _expectGallerySave({
  required Map<String, int>? baseline,
  required String leg,
  required Map<String, Object?> evidence,
  required String dump,
}) async {
  final GalleryProbe probe = GalleryProbe();
  final DateTime deadline = DateTime.now().add(const Duration(seconds: 60));
  Map<String, int>? latest;
  while (DateTime.now().isBefore(deadline)) {
    latest = await probe.queryLatest();
    final int? added = latest?['dateAdded'];
    final int? baselineAdded = baseline?['dateAdded'];
    if (latest != null &&
        added != null &&
        (baselineAdded == null || added > baselineAdded)) {
      break;
    }
    await Future<void>.delayed(const Duration(seconds: 2));
  }
  final int? added = latest?['dateAdded'];
  final int? baselineAdded = baseline?['dateAdded'];
  expect(
    latest != null &&
        added != null &&
        (baselineAdded == null || added > baselineAdded),
    isTrue,
    reason: '$leg leg: no new gallery video row after the burn '
        'succeeded — the burned output never reached the gallery. '
        'Baseline: $baseline, latest: $latest. Payload: $dump',
  );
  evidence['gallerySaved'] = true;
  final Map<String, int> row = latest!;
  evidence['galleryRow'] = <String, Object?>{
    'size': row['size'],
    'dateAdded': row['dateAdded'],
    'durationMs': row['durationMs'],
  };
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
  final ByteData? data = await image.toByteData(format: ui.ImageByteFormat.png);
  if (data == null) fail('map leg: could not encode the snapshot PNG');
  return data.buffer.asUint8List();
}

/// Test-written manifest in a fresh `map_frames_*` dir under the
/// app cacheDir (the name matters: the stale sweep only considers
/// `map_frames_` dirs, which Leg I relies on). Three solid-color
/// snapshots across the take, like Leg D's.
Future<(Directory, MapBurnManifest)> _writeManifest(String dirName) async {
  final Directory framesDir = Directory('$_tempDir/$dirName');
  if (framesDir.existsSync()) {
    await framesDir.delete(recursive: true);
  }
  await framesDir.create(recursive: true);
  final List<MapBurnFrame> frames = <MapBurnFrame>[];
  for (int i = 0; i < 3; i++) {
    final String name = 'map_$i.png';
    await File('${framesDir.path}/$name')
        .writeAsBytes(await _solidPngBytes(), flush: true);
    frames.add(MapBurnFrame(file: name, tMs: i * 1000, mapVisible: true));
  }
  return (
    framesDir,
    MapBurnManifest(framesDir: framesDir.path, frames: frames)
  );
}

/// Pump until the review-request count reaches [target] (the
/// prompt fires from the app's 1 s _jobPoll diff, up to ~10 s
/// after the job settles), then assert it landed exactly there.
Future<void> _expectReview(
  WidgetTester tester,
  _CountingReviewPrompt review,
  int target,
  String leg,
) async {
  final DateTime deadline = DateTime.now().add(
    const Duration(seconds: 10),
  );
  while (review.requests < target && DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 100));
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  expect(
    review.requests,
    target,
    reason: '$leg leg: review prompt count must be $target',
  );
}

/// Rename the video sample-entry type (`avc1` -> `zzzz`) inside
/// moov/trak/mdia/minf/stbl/stsd so the native burner finds no
/// video track and throws, while the audio track stays intact for
/// extraction + transcription (Leg K's burn-phase failure force).
/// Walks real MP4 boxes — a raw byte search would also hit the
/// `avc1` brand string in ftyp. Fails the leg loudly when the
/// structure is not found.
List<int> _renameVideoSampleEntry(List<int> bytes) {
  final List<int> out = List<int>.of(bytes);
  int u32(int o) =>
      (out[o] << 24) | (out[o + 1] << 16) | (out[o + 2] << 8) | out[o + 3];
  String typeAt(int o) => String.fromCharCodes(out.sublist(o, o + 4));

  // (contentStart, boxEnd) of every child box of type [want] in
  // [start, end). Handles 32-bit sizes and the size==1 64-bit
  // largesize form. A malformed size ends the walk.
  List<(int, int)> children(int start, int end, String want) {
    final List<(int, int)> found = <(int, int)>[];
    int o = start;
    while (o + 8 <= end) {
      int size = u32(o);
      int header = 8;
      if (size == 1) {
        size = (u32(o + 8) << 32) | u32(o + 12);
        header = 16;
      } else if (size == 0) {
        size = end - o;
      }
      if (size < header || o + size > end) break;
      if (typeAt(o + 4) == want) found.add((o + header, o + size));
      o += size;
    }
    return found;
  }

  (int, int)? child(int start, int end, String want) {
    final List<(int, int)> found = children(start, end, want);
    return found.isEmpty ? null : found.first;
  }

  (int, int)? descendFrom((int, int) range, List<String> path) {
    (int, int)? current = range;
    for (final String want in path) {
      if (current == null) return null;
      current = child(current.$1, current.$2, want);
    }
    return current;
  }

  // Walk EVERY trak: the recorded take's first trak is the audio
  // track (mp4a), so descending into the first trak only finds
  // the audio sample entry. The video trak is the one whose stsd
  // first entry is avc1.
  // stsd content: version/flags (4) + entry_count (4), then the
  // sample entries as boxes; the first entry's type sits at
  // content+8 (size) +4.
  final (int, int)? moov = child(0, out.length, 'moov');
  if (moov == null) {
    fail('map-fail leg: no moov in the silent take — cannot force '
        'the burn failure');
  }
  final List<String> foundEntries = <String>[];
  for (final (int, int) trak in children(moov.$1, moov.$2, 'trak')) {
    final (int, int)? stsd =
        descendFrom(trak, <String>['mdia', 'minf', 'stbl', 'stsd']);
    if (stsd == null) continue;
    final int entryTypeAt = stsd.$1 + 8 + 4;
    if (entryTypeAt + 4 > stsd.$2) continue;
    final String entryType = typeAt(entryTypeAt);
    foundEntries.add(entryType);
    if (entryType == 'avc1') {
      out[entryTypeAt] = 0x7A; // z
      out[entryTypeAt + 1] = 0x7A;
      out[entryTypeAt + 2] = 0x7A;
      out[entryTypeAt + 3] = 0x7A;
      return out;
    }
  }
  fail('map-fail leg: no avc1 sample entry in any trak (found '
      '$foundEntries) — cannot force the burn failure');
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
    // The in-app label is Finding 2's observable (Leg K); the
    // proof-check legs gate reads it from here.
    'label': job.label,
    'progress': job.progress,
    'output': output,
    'outputSize': (output != null && File(output).existsSync())
        ? File(output).lengthSync()
        : null,
    'error': job.error,
    'noSpeech': job.noSpeech,
    'captionsOn': job.captionsOn,
    'mapOnly': job.mapOnly,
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
/// "Place & map on videos switch did not read OFF", while run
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
