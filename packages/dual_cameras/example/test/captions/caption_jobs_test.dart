import 'package:dual_cameras_example/captions/caption_jobs.dart';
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
    expect(
        calls.firstWhere((call) => call.method == 'enqueue').arguments,
        // captionsOn/mapManifest ride along since the #139 flip;
        // their map-leg coverage lives in the integration proof.
        {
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
}
