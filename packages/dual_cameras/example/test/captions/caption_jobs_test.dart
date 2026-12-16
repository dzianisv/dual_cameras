import 'dart:convert';

import 'package:dual_cameras_example/captions/caption_jobs.dart';
import 'package:dual_cameras_example/captions/caption_pipeline.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('native job bridge restores durable state and sends targeted actions',
      () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CaptionJobs.channel, (call) async {
      calls.add(call);
      if (call.method == 'list') {
        return [
          {
            'id': 'persisted',
            'state': 'running',
            'stage': 'Transcribing',
            'progress': 55
          }
        ];
      }
      if (call.method == 'enqueue') return 'new';
      if (call.method == 'notificationsEnabled') return false;
      return null;
    });
    final jobs = CaptionJobs();
    final restored = await jobs.list();
    expect(restored.single.label, 'Transcribing · 55%');
    expect(restored.single.canStop, isTrue);
    expect(await jobs.enqueue('/source.mp4'), 'new');
    // The enqueue call carries the caption language ('' = Auto); a picked
    // language travels with the job so the runner can force it.
    expect(calls.firstWhere((call) => call.method == 'enqueue').arguments, {
      'mp4': '/source.mp4',
      'language': '',
      'captionsOn': true,
      'mapManifest': null,
    });
    expect(await jobs.enqueue('/source.mp4', language: 'ru'), 'new');
    expect(calls.where((call) => call.method == 'enqueue').last.arguments, {
      'mp4': '/source.mp4',
      'language': 'ru',
      'captionsOn': true,
      'mapManifest': null,
    });
    await jobs.cancel('persisted');
    await jobs.open('persisted');
    await jobs.share('persisted');
    expect(await jobs.notificationsEnabled(), isFalse);
    for (final call
        in calls.where((c) => ['cancel', 'open', 'share'].contains(c.method))) {
      expect(call.arguments, {'id': 'persisted'});
    }
  });

  test('fromMap parses the noSpeech flag, defaulting to false', () {
    // Issue #139: the native list payload must carry the runner's
    // complete noSpeech flag through; Dart defaults to false when
    // the key is absent.
    CaptionJob parse(Map<Object?, Object?> extra) => CaptionJob.fromMap(
        {'id': 'one', 'state': 'succeeded', 'progress': 100, ...extra});
    expect(parse({'noSpeech': true}).noSpeech, isTrue);
    expect(parse({'noSpeech': false}).noSpeech, isFalse);
    expect(parse({}).noSpeech, isFalse);
    // Issue #49 flip fix: the native list payload carries the
    // take's source mp4 so the UI can point the last-video twin
    // at the burned output; pre-flip payloads have no mp4 key.
    expect(parse({'mp4': '/source.mp4'}).mp4, '/source.mp4');
    expect(parse({}).mp4, '');
  });

  test('CaptionJob has value equality across fresh instances (SHEET86)',
      () {
    // The 1 s job poll receives fresh instances from the native
    // `list` payload every time; equal values must compare equal or
    // the poll publishes an unchanged list and rebuilds the open
    // Settings sheet once a second.
    CaptionJob parse(Map<Object?, Object?> extra) => CaptionJob.fromMap({
          'id': 'one',
          'state': 'running',
          'stage': 'Transcribing',
          'progress': 48,
          'mp4': '/source.mp4',
          ...extra,
        });
    final a = parse({});
    final b = parse({});
    expect(identical(a, b), isFalse);
    expect(a, b);
    expect(a.hashCode, b.hashCode);
    // Any field change is a real change the UI must publish.
    expect(a, isNot(parse({'progress': 49})));
    expect(a, isNot(parse({'stage': 'Adding map to video'})));
    expect(a, isNot(parse({'state': 'cancelling'})));
    expect(a, isNot(parse({'output': '/out.mp4'})));
    expect(a, isNot(parse({'noSpeech': true})));
    expect(a, isNot(parse({'mapOnly': true})));
    expect(a, isNot(parse({'captionsOn': false})));
    expect(a, isNot(parse({'error': 'boom'})));
    expect(a, isNot(parse({'mp4': '/other.mp4'})));
    expect(a, isNot(parse({'mapManifest': '{"dir":"/frames"}'})));
  });

  test('list forwards a completed no-speech job from the native payload',
      () async {
    // Issue #139 native scheduler: the worker writes the runner's
    // `complete` outcome into the job record and `list` forwards it
    // as state/complete/noSpeech/output. A no-speech finish must
    // parse as ready + noSpeech so _refreshJobs does not request a
    // review for it; a burn finish parses ready + !noSpeech.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CaptionJobs.channel, (call) async {
      if (call.method == 'list') {
        return [
          {
            'id': 'quiet',
            'state': 'succeeded',
            'status': 'succeeded',
            'stage': 'No speech detected',
            'progress': 100,
            'complete': true,
            'noSpeech': true,
            'output': '/source.mp4',
            'error': null,
          },
          {
            'id': 'burned',
            'state': 'succeeded',
            'status': 'succeeded',
            'stage': 'Captions ready',
            'progress': 100,
            'complete': true,
            'noSpeech': false,
            'output': '/captioned.mp4',
            'error': null,
          },
        ];
      }
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CaptionJobs.channel, null));

    final jobs = await CaptionJobs().list();
    final quiet = jobs.firstWhere((job) => job.id == 'quiet');
    expect(quiet.ready, isTrue);
    expect(quiet.noSpeech, isTrue);
    expect(quiet.label, 'No speech detected');
    final burned = jobs.firstWhere((job) => job.id == 'burned');
    expect(burned.ready, isTrue);
    expect(burned.noSpeech, isFalse);
    expect(burned.label, 'Captions ready');
  });

  test('cancelling jobs remain active but cannot be stopped twice', () {
    final job = CaptionJob.fromMap(
        {'id': 'one', 'state': 'cancelling', 'progress': 120});
    expect(job.active, isTrue);
    expect(job.canStop, isFalse);
    expect(job.ready, isFalse);
    expect(job.progress, 100);
  });

  test('enqueue carries captionsOn and the map manifest JSON', () async {
    // Issue #139 flip: a map-only take queues with captionsOn=false
    // and its manifest, so the native store can hand both to the
    // runner through `ready`.
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CaptionJobs.channel, (call) async {
      calls.add(call);
      if (call.method == 'enqueue') return 'map-job';
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CaptionJobs.channel, null));
    const manifest = MapBurnManifest(
      framesDir: '/tmp/map_frames_7',
      frames: [MapBurnFrame(file: 'map_0.png', tMs: 0, mapVisible: true)],
    );
    expect(
        await CaptionJobs()
            .enqueue('/source.mp4', captionsOn: false, mapManifest: manifest),
        'map-job');
    final args = calls.single.arguments as Map;
    expect(args['captionsOn'], isFalse);
    expect(args['mapManifest'], jsonEncode(manifest.toJson()));
  });

  test('fromMap parses mapFramesDir and captionsOn null-safely', () {
    CaptionJob parse(Map<Object?, Object?> extra) => CaptionJob.fromMap(
        {'id': 'one', 'state': 'running', 'progress': 10, ...extra});
    final withManifest = parse({
      'captionsOn': false,
      'mapManifest': jsonEncode({
        'dir': '/tmp/map_frames_7',
        'frames': [
          {'file': 'map_0.png', 'tMs': 0, 'mapVisible': true}
        ],
      }),
    });
    expect(withManifest.captionsOn, isFalse);
    expect(withManifest.mapFramesDir, '/tmp/map_frames_7');
    // Map-only labels name the map burn, never captions (N-G).
    expect(parse({'captionsOn': false, 'state': 'failed'}).label,
        'Map burn failed · original kept');
    // Pre-flip payloads: captions on, no dir to guard.
    expect(parse({}).captionsOn, isTrue);
    expect(parse({}).mapFramesDir, isNull);
    // Malformed manifest JSON must not throw.
    expect(parse({'mapManifest': '{bad'}).mapFramesDir, isNull);
    expect(parse({'mapManifest': ''}).mapFramesDir, isNull);
  });

  test('terminal labels key on the native stage decision (Finding 4)', () {
    // Native decides caption-vs-map failure from the work actually
    // in flight and writes it into the stage; the card must not
    // re-decide from captionsOn — a captions-on no-speech burn
    // failure reads "Map burn failed" in-app too.
    CaptionJob parse(Map<Object?, Object?> extra) =>
        CaptionJob.fromMap({'id': 'one', 'progress': 10, ...extra});
    expect(
        parse({
          'state': 'failed',
          'stage': 'Map burn failed',
          'captionsOn': true
        }).label,
        'Map burn failed · original kept');
    expect(
        parse({
          'state': 'failed',
          'stage': 'Captions failed',
          'captionsOn': true
        }).label,
        'Captions failed · original kept');
    expect(
        parse({
          'state': 'cancelled',
          'stage': 'Map burn stopped',
          'captionsOn': true
        }).label,
        'Map burn stopped · original kept');
    expect(
        parse({
          'state': 'cancelled',
          'stage': 'Captions stopped',
          'captionsOn': false
        }).label,
        'Captions stopped · original kept');
    expect(
        parse({
          'state': 'cancelling',
          'stage': 'Stopping map burn',
          'captionsOn': true
        }).label,
        'Stopping map burn…');
    // No decided stage: the runner's persisted mapOnly decision
    // decides (captions-on no-speech burn failure).
    expect(
        parse({
          'state': 'failed',
          'stage': 'Failed',
          'captionsOn': true,
          'mapOnly': true
        }).label,
        'Map burn failed · original kept');
    expect(
        parse({
          'state': 'cancelled',
          'stage': 'Stopped',
          'captionsOn': true,
          'mapOnly': true
        }).label,
        'Map burn stopped · original kept');
    // Pre-fix payloads (no decided stage, no mapOnly) keep the
    // captionsOn rule.
    expect(parse({'state': 'failed', 'stage': 'Failed'}).label,
        'Captions failed · original kept');
    expect(
        parse({'state': 'failed', 'stage': 'Failed', 'captionsOn': false})
            .label,
        'Map burn failed · original kept');
    expect(parse({'state': 'cancelled', 'stage': 'Stopped'}).label,
        'Captions stopped · original kept');
  });

  test('stop labels derive from the burn in flight (delta Finding 1)', () {
    // A captions-on no-speech take reports mapOnly only on
    // settle, so a stop landing in its map burn must derive the
    // map wording from the stage, exactly like failedStage does
    // natively — captionsOn alone read "Stopping captions…" and
    // settled on "Captions stopped" for a map-only burn.
    CaptionJob parse(Map<Object?, Object?> extra) =>
        CaptionJob.fromMap({'id': 'one', 'progress': 75, ...extra});
    // Stop during the captions-on no-speech map burn: the burn
    // stage is still on the record (mapOnly not yet reported).
    expect(
        parse({
          'state': 'cancelling',
          'stage': 'Adding map to video',
          'captionsOn': true
        }).label,
        'Stopping map burn…');
    // Stop during a captions burn keeps the captions wording.
    expect(
        parse({
          'state': 'cancelling',
          'stage': 'Adding captions to video',
          'captionsOn': true
        }).label,
        'Stopping captions…');
    // A stop before the burn (still transcribing) is not a map
    // burn either.
    expect(
        parse({
          'state': 'cancelling',
          'stage': 'Transcribing on device',
          'captionsOn': true
        }).label,
        'Stopping captions…');
    // No-ack settle after the cancel grace: stop() overwrote
    // the stage with "Stopping map burn", and the terminal label
    // derives from that stage — "Map burn stopped", never
    // "Captions stopped".
    expect(
        parse({
          'state': 'cancelled',
          'stage': 'Stopping map burn',
          'captionsOn': true
        }).label,
        'Map burn stopped · original kept');
    // A settle that still carries the burn stage derives the
    // same terminal string.
    expect(
        parse({
          'state': 'cancelled',
          'stage': 'Adding map to video',
          'captionsOn': true
        }).label,
        'Map burn stopped · original kept');
    // The captions-burn counterparts settle on captions wording.
    expect(
        parse({
          'state': 'cancelled',
          'stage': 'Stopping captions',
          'captionsOn': true
        }).label,
        'Captions stopped · original kept');
    expect(
        parse({
          'state': 'cancelled',
          'stage': 'Adding captions to video',
          'captionsOn': true
        }).label,
        'Captions stopped · original kept');
  });
}
