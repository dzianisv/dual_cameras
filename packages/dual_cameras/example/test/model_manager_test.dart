import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:dual_cameras_example/captions/model_manager.dart';

/// SHA-256 of the three bytes [1, 2, 3] every mock download serves.
const _testSha256 =
    '039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81';

/// Test specs with the production file names and cache layout, served by the
/// mocks with [size] bytes hashing to [sha256].
List<ModelFileSpec> _testFiles({int size = 3, String? sha256 = _testSha256}) =>
    [
      ModelFileSpec(
          key: 'encoder',
          name: 'base-encoder.int8.onnx',
          url: 'https://example.test/base-encoder.int8.onnx',
          size: size,
          sha256: sha256),
      ModelFileSpec(
          key: 'decoder',
          name: 'base-decoder.int8.onnx',
          url: 'https://example.test/base-decoder.int8.onnx',
          size: size,
          sha256: sha256),
      ModelFileSpec(
          key: 'tokens',
          name: 'base-tokens.txt',
          url: 'https://example.test/base-tokens.txt',
          size: size,
          sha256: sha256),
      ModelFileSpec(
          key: 'vad',
          name: 'silero_vad.onnx',
          url: 'https://example.test/silero_vad.onnx',
          size: size,
          sha256: sha256),
    ];

void main() {
  late Directory temp;
  setUp(
      () async => temp = await Directory.systemTemp.createTemp('model-test-'));
  tearDown(() async => temp.delete(recursive: true));

  http.StreamedResponse ok() =>
      http.StreamedResponse(Stream.value([1, 2, 3]), 200, contentLength: 3);

  test('complete files are cached and offline reuse reports ready', () async {
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async {
        requests++;
        return ok();
      }),
    );
    final first = await manager.ensureModel(onProgress: (_) {});
    expect(requests, 4);
    expect(await File(first.encoder).readAsBytes(), [1, 2, 3]);
    final progress = <double>[];
    await manager.ensureModel(onProgress: progress.add);
    expect(requests, 4);
    expect(progress.last, 1.0);
  });

  test('interrupted stream is not cached and a later call retries', () async {
    var fail = true;
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async {
        requests++;
        if (fail) {
          return http.StreamedResponse(
            Stream<List<int>>.fromIterable([
              [1]
            ]).asyncExpand((chunk) async* {
              yield chunk;
              throw const SocketException('interrupted');
            }),
            200,
            contentLength: 3,
          );
        }
        return ok();
      }),
    );
    await expectLater(manager.ensureModel(onProgress: (_) {}),
        throwsA(isA<ModelDownloadException>()));
    // Issue #153 banking semantics: the interrupted byte is banked for
    // resume, but nothing becomes a cache hit (no dest file, no receipt).
    final files =
        (await temp.list(recursive: true).toList()).whereType<File>().toList();
    expect(files.where((f) => !f.path.contains('.part')), isEmpty);
    expect(
        await File(
                '${temp.path}/sherpa-whisper-base/base-encoder.int8.onnx.part')
            .readAsBytes(),
        [1]);
    fail = false;
    await manager.ensureModel(onProgress: (_) {});
    // The failed call loops in-attempt (each Range round is answered
    // with a truncating 200, spending restart budget: 6 requests), then
    // the retry completes every file in 4.
    expect(requests, 10);
  });

  test('empty and truncated responses do not become cache hits', () async {
    // Empty body: zero progress, nothing is left behind.
    final empty = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async =>
          http.StreamedResponse(Stream.value(<int>[]), 200, contentLength: 3)),
    );
    await expectLater(empty.ensureModel(onProgress: (_) {}),
        throwsA(isA<ModelDownloadException>()));
    expect(await temp.list(recursive: true).where((f) => f is File).toList(),
        isEmpty);

    // Truncated body: the received bytes are banked for resume (issue
    // #153), but no dest file or receipt makes them a cache hit.
    final truncated = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async =>
          http.StreamedResponse(Stream.value([1, 2]), 200, contentLength: 3)),
    );
    await expectLater(truncated.ensureModel(onProgress: (_) {}),
        throwsA(isA<ModelDownloadException>()));
    final files =
        (await temp.list(recursive: true).toList()).whereType<File>().toList();
    expect(files.where((f) => !f.path.contains('.part')), isEmpty);
    expect(
        await File(
                '${temp.path}/sherpa-whisper-base/base-encoder.int8.onnx.part')
            .readAsBytes(),
        [1, 2]);
  });

  test('legacy files without completion receipts are downloaded again',
      () async {
    final dir = await Directory('${temp.path}/sherpa-whisper-base').create();
    await File('${dir.path}/base-encoder.int8.onnx').writeAsBytes([9]);
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async {
        requests++;
        return ok();
      }),
    );
    final files = await manager.ensureModel(onProgress: (_) {});
    expect(requests, 4);
    expect(await File(files.encoder).readAsBytes(), [1, 2, 3]);
  });

  test('startup and captions share an in-flight download and progress',
      () async {
    final gate = Completer<void>();
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async {
        requests++;
        await gate.future;
        return ok();
      }),
    );
    final firstProgress = <double>[];
    final secondProgress = <double>[];
    final a = manager.ensureModel(onProgress: firstProgress.add);
    final b = manager.ensureModel(onProgress: secondProgress.add);
    gate.complete();
    final files = await Future.wait([a, b]);
    expect(requests, 4);
    expect(files.first.encoder, files.last.encoder);
    expect(firstProgress.last, 1.0);
    expect(secondProgress.last, 1.0);
  });

  test('modified cached length invalidates only the affected file', () async {
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async {
        requests++;
        return ok();
      }),
    );
    final files = await manager.ensureModel(onProgress: (_) {});
    await File(files.encoder).writeAsBytes([]);
    await manager.ensureModel(onProgress: (_) {});
    expect(requests, 5);
  });
  test('connection closed resumes the banked partial in the same attempt',
      () async {
    var requests = 0;
    final manager = ModelManager(
      documentsDirectory: () async => temp,
      retryDelay: Duration.zero,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((request, _) async {
        requests++;
        if (requests == 1) {
          return http.StreamedResponse(() async* {
            yield [1];
            throw http.ClientException('Connection closed',
                Uri.parse('https://cdn.example/model?Signature=private'));
          }(), 200, contentLength: 3, headers: {'etag': '"version1"'});
        }
        if (requests == 2) {
          expect(request.headers['range'], 'bytes=1-');
          expect(request.headers['if-range'], '"version1"');
          return http.StreamedResponse(Stream.value([2, 3]), 206,
              contentLength: 2,
              headers: {'content-range': 'bytes 1-2/3', 'etag': '"version1"'});
        }
        return ok();
      }),
    );
    final model = await manager.ensureModel(onProgress: (_) {});
    expect(await File(model.encoder).readAsBytes(), [1, 2, 3]);
    expect(requests, 5);
    expect(await File('${model.encoder}.part').exists(), isFalse);
  });

  test('a server ignoring Range replaces partial data instead of appending',
      () async {
    var requests = 0;
    final manager = ModelManager(
      documentsDirectory: () async => temp,
      retryDelay: Duration.zero,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((request, _) async {
        requests++;
        if (requests == 1) {
          return http.StreamedResponse(() async* {
            yield [9];
            throw const SocketException('Connection closed');
          }(), 200, contentLength: 3, headers: {'etag': '"old"'});
        }
        return ok();
      }),
    );
    final model = await manager.ensureModel(onProgress: (_) {});
    expect(await File(model.encoder).readAsBytes(), [1, 2, 3]);
    expect(requests, 5);
  });

  test('partial survives a new manager and invalid Content-Range restarts',
      () async {
    final first = ModelManager(
        maxAttempts: 1,
        documentsDirectory: () async => temp,
        files: _testFiles(),
        clientFactory: () => MockClient.streaming((_, __) async =>
            http.StreamedResponse(Stream.value([1]), 200,
                contentLength: 3, headers: {'etag': '"v1"'})));
    await expectLater(first.ensureModel(onProgress: (_) {}),
        throwsA(isA<ModelDownloadException>()));
    var requests = 0;
    final next = ModelManager(
        documentsDirectory: () async => temp,
        retryDelay: Duration.zero,
        files: _testFiles(),
        clientFactory: () => MockClient.streaming((request, _) async {
              requests++;
              if (requests == 1) {
                expect(request.headers['range'], 'bytes=1-');
                return http.StreamedResponse(Stream.value([8, 9]), 206,
                    contentLength: 2,
                    headers: {'content-range': 'bytes 0-1/3'});
              }
              expect(request.headers['range'], isNull);
              return ok();
            }));
    final model = await next.ensureModel(onProgress: (_) {});
    expect(await File(model.encoder).readAsBytes(), [1, 2, 3]);
    expect(requests, 5);
  });

  for (final header in ['etag', 'last-modified']) {
    test('changed $header on resumed response discards partial bytes',
        () async {
      final original =
          header == 'etag' ? '"v1"' : 'Mon, 01 Jun 2026 00:00:00 GMT';
      final changed =
          header == 'etag' ? '"v2"' : 'Tue, 02 Jun 2026 00:00:00 GMT';
      var requests = 0;
      final manager = ModelManager(
        documentsDirectory: () async => temp,
        retryDelay: Duration.zero,
        files: _testFiles(),
        clientFactory: () => MockClient.streaming((request, _) async {
          requests++;
          if (requests == 1) {
            return http.StreamedResponse(Stream.value([9]), 200,
                contentLength: 3, headers: {header: original});
          }
          if (requests == 2) {
            expect(request.headers['range'], 'bytes=1-');
            expect(request.headers['if-range'], original);
            return http.StreamedResponse(Stream.value([8, 7]), 206,
                contentLength: 2,
                headers: {'content-range': 'bytes 1-2/3', header: changed});
          }
          expect(request.headers['range'], isNull);
          return ok();
        }),
      );
      final model = await manager.ensureModel(onProgress: (_) {});
      expect(await File(model.encoder).readAsBytes(), [1, 2, 3]);
      expect(requests, 6);
    });
  }

  test('network errors never expose signed URLs or raw exceptions', () async {
    final manager = ModelManager(
        maxAttempts: 1,
        documentsDirectory: () async => temp,
        files: _testFiles(),
        clientFactory: () => MockClient.streaming((_, __) async {
              throw http.ClientException('connection closed',
                  Uri.parse('https://cdn.example/?Signature=secret'));
            }));
    try {
      await manager.ensureModel(onProgress: (_) {});
      fail('must fail');
    } catch (error) {
      expect('$error', contains('automatic retries'));
      expect('$error', isNot(contains('Signature')));
      expect('$error', isNot(contains('https://')));
      expect('$error', isNot(contains('ClientException')));
    }
  });

  test('Stop prevents receipts and subsequent download requests', () async {
    var requests = 0;
    late ModelManager manager;
    manager = ModelManager(
        documentsDirectory: () async => temp,
        retryDelay: Duration.zero,
        files: _testFiles(),
        clientFactory: () => MockClient.streaming((_, __) async {
              requests++;
              return http.StreamedResponse(() async* {
                yield [1];
                manager.cancel();
                yield [2, 3];
              }(), 200, contentLength: 3, headers: {'etag': '"v1"'});
            }));
    await expectLater(manager.ensureModel(onProgress: (_) {}),
        throwsA(isA<ModelDownloadException>()));
    expect(requests, 1);
    expect(
        await temp
            .list(recursive: true)
            .where((f) => f.path.endsWith('.size'))
            .toList(),
        isEmpty);
  });

  test('multilingual files land in the new cache dir, never the base.en one',
      () async {
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async => ok()),
    );
    final files = await manager.ensureModel(onProgress: (_) {});
    expect(
        files.encoder, contains('sherpa-whisper-base/base-encoder.int8.onnx'));
    expect(
        files.decoder, contains('sherpa-whisper-base/base-decoder.int8.onnx'));
    expect(files.tokens, contains('sherpa-whisper-base/base-tokens.txt'));
    expect(files.vad, contains('sherpa-whisper-base/silero_vad.onnx'));
    expect(await Directory('${temp.path}/sherpa-whisper-base.en').exists(),
        isFalse);
  });

  test('hash mismatch on download is rejected and leaves no receipt', () async {
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      // Same 3-byte length the pin expects, different bytes: the size check
      // passes, so only the hash check can reject this.
      clientFactory: () => MockClient.streaming((_, __) async =>
          http.StreamedResponse(Stream.value([4, 5, 6]), 200,
              contentLength: 3)),
    );
    await expectLater(manager.ensureModel(onProgress: (_) {}),
        throwsA(isA<ModelDownloadException>()));
    expect(await temp.list(recursive: true).where((f) => f is File).toList(),
        isEmpty);
  });

  test('hash mismatch on cache hit re-downloads the affected file', () async {
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async {
        requests++;
        return ok();
      }),
    );
    final files = await manager.ensureModel(onProgress: (_) {});
    expect(requests, 4);
    // Corrupt the cached bytes without touching the receipt: the receipt
    // still claims the pinned hash, so the cache hit must fail verification.
    await File(files.encoder).writeAsBytes([4, 5, 6]);
    await manager.ensureModel(onProgress: (_) {});
    expect(requests, 5);
    expect(await File(files.encoder).readAsBytes(), [1, 2, 3]);
  });

  test('a stopped download can be retried', () async {
    // The latch reset in ensureModel: a stop must abort the in-flight
    // attempt (the stop exception) without poisoning the next one.
    var requests = 0;
    final gate = Completer<void>();
    final sendCalled = Completer<void>();
    late ModelManager manager;
    manager = ModelManager(
        documentsDirectory: () async => temp,
        retryDelay: Duration.zero,
        files: _testFiles(),
        clientFactory: () => MockClient.streaming((_, __) async {
              requests++;
              if (requests == 1) {
                if (!sendCalled.isCompleted) sendCalled.complete();
                // Hang in the stream until the test releases it.
                return http.StreamedResponse(
                    Stream<List<int>>.fromFuture(
                        gate.future.then((_) => [1, 2, 3])),
                    200,
                    contentLength: 3);
              }
              return ok();
            }));
    final first = manager.ensureModel(onProgress: (_) {});
    await sendCalled.future;
    manager.cancel();
    expect(manager.isCancelled, isTrue);
    // The chunk arrives after the stop: the stream's per-chunk check
    // throws the stop exception instead of completing the file.
    gate.complete();
    await expectLater(
        first,
        throwsA(isA<ModelDownloadException>()
            .having((e) => e.message, 'message', 'Caption job stopped')));
    expect(requests, 1);
    // Retry: the stop must not poison the fresh attempt.
    final files = await manager.ensureModel(onProgress: (_) {});
    expect(manager.isCancelled, isFalse);
    expect(await File(files.encoder).readAsBytes(), [1, 2, 3]);
    expect(requests, 5);
  });

  test('legacy plain-number receipt is re-downloaded', () async {
    final dir = await Directory('${temp.path}/sherpa-whisper-base').create();
    await File('${dir.path}/base-encoder.int8.onnx').writeAsBytes([1, 2, 3]);
    await File('${dir.path}/base-encoder.int8.onnx.size').writeAsString('3');
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async {
        requests++;
        return ok();
      }),
    );
    final files = await manager.ensureModel(onProgress: (_) {});
    expect(requests, 4);
    expect(await File(files.encoder).readAsBytes(), [1, 2, 3]);
    final receipt = await File('${files.encoder}.size').readAsString();
    expect(receipt, contains('sha256'));
  });

  // Issue #153: real users' downloads fail repeatedly. The cases below are
  // the reproduction — each one fails against the pre-fix downloader
  // (bounded 206 restarts and consumes the attempt, no-validator partials
  // are deleted, 416 consumes the attempt, full-size partials are
  // discarded instead of verified in place).

  Future<void> seedPartial(String name, List<int> bytes,
      {String? validator, int? total}) async {
    final dir = await Directory('${temp.path}/sherpa-whisper-base').create();
    await File('${dir.path}/$name.part').writeAsBytes(bytes);
    await File('${dir.path}/$name.part.json').writeAsString(
        '{"validator":${validator == null ? 'null' : '"$validator"'},"total":$total}');
  }

  test('bounded 206 ranges loop within one attempt (#153)', () async {
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((request, _) async {
        requests++;
        if (requests == 1) {
          return http.StreamedResponse(() async* {
            yield [1];
            throw const SocketException('Connection closed');
          }(), 200, contentLength: 3, headers: {'etag': '"v1"'});
        }
        if (requests == 2) {
          expect(request.headers['range'], 'bytes=1-');
          // Bounded range: the intermediary caps the response at one byte
          // instead of serving to the end of the file.
          return http.StreamedResponse(Stream.value([2]), 206,
              contentLength: 1,
              headers: {'content-range': 'bytes 1-1/3', 'etag': '"v1"'});
        }
        if (requests == 3) {
          expect(request.headers['range'], 'bytes=2-');
          return http.StreamedResponse(Stream.value([3]), 206,
              contentLength: 1,
              headers: {'content-range': 'bytes 2-2/3', 'etag': '"v1"'});
        }
        return ok();
      }),
    );
    final model = await manager.ensureModel(onProgress: (_) {});
    expect(await File(model.encoder).readAsBytes(), [1, 2, 3]);
    expect(requests, 6);
  });

  test('partial without a validator is banked and resumed (#153)', () async {
    var firstRequests = 0;
    final first = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async {
        firstRequests++;
        if (firstRequests == 1) {
          // No ETag / Last-Modified: the server offers no validator.
          return http.StreamedResponse(() async* {
            yield [1];
            throw const SocketException('Connection closed');
          }(), 200, contentLength: 3);
        }
        throw const SocketException('still offline');
      }),
    );
    await expectLater(first.ensureModel(onProgress: (_) {}),
        throwsA(isA<ModelDownloadException>()));
    final partial =
        File('${temp.path}/sherpa-whisper-base/base-encoder.int8.onnx.part');
    expect(await partial.readAsBytes(), [1],
        reason: 'banked progress survives a validator-less failure');

    var requests = 0;
    final next = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((request, _) async {
        requests++;
        if (requests == 1) {
          expect(request.headers['range'], 'bytes=1-');
          expect(request.headers['if-range'], isNull);
          return http.StreamedResponse(Stream.value([2, 3]), 206,
              contentLength: 2, headers: {'content-range': 'bytes 1-2/3'});
        }
        return ok();
      }),
    );
    final model = await next.ensureModel(onProgress: (_) {});
    expect(await File(model.encoder).readAsBytes(), [1, 2, 3]);
    expect(requests, 4);
  });

  test('416 restarts inside the attempt instead of consuming it (#153)',
      () async {
    await seedPartial('base-encoder.int8.onnx', [1],
        validator: '"v1"', total: 3);
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((request, _) async {
        requests++;
        if (requests == 1) {
          expect(request.headers['range'], 'bytes=1-');
          return http.StreamedResponse(Stream.value(<int>[]), 416);
        }
        expect(request.headers['range'], isNull);
        return ok();
      }),
    );
    final model = await manager.ensureModel(onProgress: (_) {});
    expect(await File(model.encoder).readAsBytes(), [1, 2, 3]);
    expect(requests, 5);
  });

  test('full-size partial is verified in place with no request (#153)',
      () async {
    await seedPartial('base-encoder.int8.onnx', [1, 2, 3],
        validator: '"v1"', total: 3);
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async {
        requests++;
        return ok();
      }),
    );
    final model = await manager.ensureModel(onProgress: (_) {});
    expect(await File(model.encoder).readAsBytes(), [1, 2, 3]);
    expect(requests, 3, reason: 'encoder needed no network request');
    expect(await File('${model.encoder}.part').exists(), isFalse);
    expect(await File('${model.encoder}.size').exists(), isTrue);
  });

  test('full-size partial with wrong bytes is discarded and re-downloaded',
      () async {
    await seedPartial('base-encoder.int8.onnx', [4, 5, 6],
        validator: '"v1"', total: 3);
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((request, _) async {
        requests++;
        expect(request.headers['range'], isNull);
        return ok();
      }),
    );
    final model = await manager.ensureModel(onProgress: (_) {});
    expect(await File(model.encoder).readAsBytes(), [1, 2, 3]);
    expect(requests, 4);
  });

  test('mirror source rotates in after the primary fails (#153)', () async {
    final urls = <String>[];
    final files = [
      const ModelFileSpec(
          key: 'encoder',
          name: 'base-encoder.int8.onnx',
          url: 'https://primary.test/base-encoder.int8.onnx',
          mirrors: ['https://mirror.test/base-encoder.int8.onnx'],
          size: 3,
          sha256: _testSha256),
      ..._testFiles().skip(1),
    ];
    final manager = ModelManager(
      maxAttempts: 2,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: files,
      clientFactory: () => MockClient.streaming((request, _) async {
        urls.add(request.url.toString());
        if (request.url.host == 'primary.test') {
          return http.StreamedResponse(Stream.value(<int>[]), 500);
        }
        return ok();
      }),
    );
    final model = await manager.ensureModel(onProgress: (_) {});
    expect(await File(model.encoder).readAsBytes(), [1, 2, 3]);
    expect(urls.first, contains('primary.test'));
    expect(urls[1], contains('mirror.test'),
        reason: 'attempt 2 starts at the mirror');
  });

  test('failure codes classify server, verification, storage, download',
      () async {
    Future<ModelDownloadFailure> failureOf(ModelManager manager) async {
      try {
        await manager.ensureModel(onProgress: (_) {});
        fail('must fail');
      } on ModelDownloadException catch (e) {
        return e.failure;
      }
    }

    // Server: every source answers 500.
    expect(
        await failureOf(ModelManager(
          maxAttempts: 1,
          retryDelay: Duration.zero,
          documentsDirectory: () async => temp,
          files: _testFiles(),
          clientFactory: () => MockClient.streaming((_, __) async =>
              http.StreamedResponse(Stream.value(<int>[]), 503)),
        )),
        ModelDownloadFailure.server);

    // Verification: right length, wrong bytes.
    expect(
        await failureOf(ModelManager(
          maxAttempts: 1,
          retryDelay: Duration.zero,
          documentsDirectory: () async => temp,
          files: _testFiles(),
          clientFactory: () => MockClient.streaming((_, __) async =>
              http.StreamedResponse(Stream.value([4, 5, 6]), 200,
                  contentLength: 3)),
        )),
        ModelDownloadFailure.verification);

    // Storage: the documents directory reports ENOSPC.
    expect(
        await failureOf(ModelManager(
          maxAttempts: 1,
          retryDelay: Duration.zero,
          documentsDirectory: () async => throw const FileSystemException(
              'no space', null, OSError('No space left on device', 28)),
          files: _testFiles(),
          clientFactory: () => MockClient.streaming((_, __) async => ok()),
        )),
        ModelDownloadFailure.storage);

    // A filesystem failure that is not a full disk is not storage.
    expect(
        await failureOf(ModelManager(
          maxAttempts: 1,
          retryDelay: Duration.zero,
          documentsDirectory: () async => throw const FileSystemException(
              'denied', null, OSError('Permission denied', 13)),
          files: _testFiles(),
          clientFactory: () => MockClient.streaming((_, __) async => ok()),
        )),
        ModelDownloadFailure.download);

    // Download: the connection never opens.
    expect(
        await failureOf(ModelManager(
          maxAttempts: 1,
          retryDelay: Duration.zero,
          documentsDirectory: () async => temp,
          files: _testFiles(),
          clientFactory: () => MockClient.streaming(
              (_, __) async => throw const SocketException('offline')),
        )),
        ModelDownloadFailure.download);
  });

  test('backoff grows exponentially, caps at 30 s, and jitters (#153)',
      () async {
    final manager = ModelManager(
      retryDelay: const Duration(seconds: 1),
      random: Random(7),
      documentsDirectory: () async => temp,
      files: _testFiles(),
    );
    expect(manager.maxAttempts, 8);
    expect(manager.backoffForAttempt(0),
        greaterThanOrEqualTo(const Duration(milliseconds: 500)));
    expect(manager.backoffForAttempt(0),
        lessThanOrEqualTo(const Duration(seconds: 1)));
    expect(manager.backoffForAttempt(4),
        greaterThanOrEqualTo(const Duration(seconds: 8)));
    expect(manager.backoffForAttempt(4),
        lessThanOrEqualTo(const Duration(seconds: 16)));
    for (final attempt in [5, 6, 7]) {
      expect(manager.backoffForAttempt(attempt),
          greaterThanOrEqualTo(const Duration(seconds: 15)),
          reason: 'attempt $attempt is capped, jitter floor 50%');
      expect(manager.backoffForAttempt(attempt),
          lessThanOrEqualTo(const Duration(seconds: 30)),
          reason: 'attempt $attempt never exceeds the 30 s cap');
    }
    final zero = ModelManager(
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
    );
    expect(zero.backoffForAttempt(3), Duration.zero);
  });

  test('Stop interrupts the backoff wait promptly (#157 review)', () async {
    final firstRequest = Completer<void>();
    late ModelManager manager;
    manager = ModelManager(
      // Backoff after attempt 1 is 15-30 s: without a cancellable wait,
      // Stop would sleep through it.
      retryDelay: const Duration(seconds: 30),
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async {
        if (!firstRequest.isCompleted) firstRequest.complete();
        throw const SocketException('offline');
      }),
    );
    final stopwatch = Stopwatch()..start();
    final future = manager.ensureModel(onProgress: (_) {});
    await firstRequest.future;
    // Let the attempt fail and the backoff wait begin.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    manager.cancel();
    await expectLater(
        future,
        throwsA(isA<ModelDownloadException>().having(
            (e) => e.failure, 'failure', ModelDownloadFailure.stopped)));
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('ENOSPC mid-stream surfaces as storage and fails fast (#153)',
      () async {
    // The stream dies with ENOSPC: a full disk cannot be retried
    // away, so the failure surfaces as storage after one attempt
    // even with attempts to spare.
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 3,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async {
        requests++;
        return http.StreamedResponse(
            Stream.error(const FileSystemException(
                'no space', null, OSError('No space left on device', 28))),
            200,
            contentLength: 3);
      }),
    );
    await expectLater(
        manager.ensureModel(onProgress: (_) {}),
        throwsA(isA<ModelDownloadException>().having(
            (e) => e.failure, 'failure', ModelDownloadFailure.storage)));
    expect(requests, 1, reason: 'ENOSPC must not burn retry attempts');
  });

  test('a non-ENOSPC filesystem failure mid-stream retries (#153)',
      () async {
    // A directory where the .part file must go: opening the sink
    // fails with EISDIR — a filesystem failure, but not a full
    // disk. It retries like a network interruption; once the
    // squatting directory is gone the download succeeds. (Before
    // #153 this surfaced as storage with zero retries.)
    final dir = await Directory('${temp.path}/sherpa-whisper-base').create();
    final squat = await Directory('${dir.path}/base-encoder.int8.onnx.part')
        .create();
    var factoryCalls = 0;
    final manager = ModelManager(
      maxAttempts: 3,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () {
        factoryCalls++;
        if (factoryCalls == 2) {
          // The transient cause clears before attempt 2.
          squat.deleteSync();
        }
        return MockClient.streaming((_, __) async => ok());
      },
    );
    final model = await manager.ensureModel(onProgress: (_) {});
    expect(await File(model.encoder).readAsBytes(), [1, 2, 3]);
    expect(factoryCalls, greaterThan(1),
        reason: 'attempt 1 failed on the filesystem, attempt 2 retried');
  });

  test('a non-ENOSPC filesystem failure exhausting retries is download',
      () async {
    // EIO on every attempt: retried, then surfaces as download —
    // never as storage, so "check free storage" advice and the
    // storage telemetry class stay truthful.
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 2,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async {
        requests++;
        return http.StreamedResponse(
            Stream.error(const FileSystemException(
                'io error', null, OSError('Input/output error', 5))),
            200,
            contentLength: 3);
      }),
    );
    await expectLater(
        manager.ensureModel(onProgress: (_) {}),
        throwsA(isA<ModelDownloadException>().having(
            (e) => e.failure, 'failure', ModelDownloadFailure.download)));
    expect(requests, 2, reason: 'both attempts were spent');
  });

  test('without a hash pin, validator-less partials are not resumed', () async {
    await seedPartial('base-encoder.int8.onnx', [1], total: 3);
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(sha256: null),
      clientFactory: () => MockClient.streaming((request, _) async {
        requests++;
        expect(request.headers['range'], isNull,
            reason: 'no optimistic resume without a SHA-256 gate');
        return ok();
      }),
    );
    final model = await manager.ensureModel(onProgress: (_) {});
    expect(await File(model.encoder).readAsBytes(), [1, 2, 3]);
    expect(requests, 4);
  });

  test('preparation past the deadline fails with the named timeout (#139)',
      () async {
    // Proof run 48286205685: preparation sat at progress 0 for 12 min
    // with no error. The 20 min prepareDeadline bounds the whole
    // preparation; here a 100 ms deadline against a 300 ms-slow
    // response must settle with the named timeout error, spend no
    // retry attempts on a dead budget, and leave no cache hit.
    var requests = 0;
    final manager = ModelManager(
      retryDelay: Duration.zero,
      prepareDeadline: const Duration(milliseconds: 100),
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming((_, __) async {
        requests++;
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return ok();
      }),
    );
    final stopwatch = Stopwatch()..start();
    await expectLater(
        manager.ensureModel(onProgress: (_) {}),
        throwsA(isA<ModelDownloadException>().having((e) => e.message,
            'message', contains('Speech model download timed out'))));
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
    expect(requests, 1, reason: 'no retry attempts past the deadline');
    expect(
        await temp
            .list(recursive: true)
            .where((f) => f.path.endsWith('.size'))
            .toList(),
        isEmpty);
  });

  // Issue #153 (telemetry + preflight): server failures carry the HTTP
  // status, and a clearly-too-small volume fails before any request.

  test('server failure carries the HTTP status (#153)', () async {
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      clientFactory: () => MockClient.streaming(
          (_, __) async => http.StreamedResponse(Stream.value(<int>[]), 503)),
    );
    await expectLater(
        manager.ensureModel(onProgress: (_) {}),
        throwsA(isA<ModelDownloadException>()
            .having((e) => e.failure, 'failure', ModelDownloadFailure.server)
            .having((e) => e.httpStatus, 'httpStatus', 503)));
  });

  test('storage preflight fails before any request, keeps banked bytes',
      () async {
    await seedPartial('base-encoder.int8.onnx', [1],
        validator: '"v1"', total: 3);
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      // Remaining to fetch: (3 - 1 banked) + 3 + 3 + 3 = 11 bytes.
      availableBytes: (_) async => 5,
      clientFactory: () => MockClient.streaming((_, __) async {
        requests++;
        return ok();
      }),
    );
    await expectLater(
        manager.ensureModel(onProgress: (_) {}),
        throwsA(isA<ModelDownloadException>()
            .having((e) => e.failure, 'failure', ModelDownloadFailure.storage)
            .having((e) => e.message, 'message',
                contains('Not enough free storage'))
            .having((e) => e.httpStatus, 'httpStatus', isNull)));
    expect(requests, 0, reason: 'preflight must precede the first request');
    expect(
        await File(
                '${temp.path}/sherpa-whisper-base/base-encoder.int8.onnx.part')
            .readAsBytes(),
        [1],
        reason: 'banked progress is preserved byte-for-byte');
  });

  test('storage preflight credits banked bytes against the requirement',
      () async {
    await seedPartial('base-encoder.int8.onnx', [1],
        validator: '"v1"', total: 3);
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      // 11 free: less than the 12 pinned bytes, exactly the 11 still
      // to fetch — the banked byte must be credited or this fails.
      availableBytes: (_) async => 11,
      clientFactory: () => MockClient.streaming((request, _) async {
        requests++;
        if (requests == 1) {
          expect(request.headers['range'], 'bytes=1-');
          return http.StreamedResponse(Stream.value([2, 3]), 206,
              contentLength: 2,
              headers: {'content-range': 'bytes 1-2/3', 'etag': '"v1"'});
        }
        return ok();
      }),
    );
    final model = await manager.ensureModel(onProgress: (_) {});
    expect(await File(model.encoder).readAsBytes(), [1, 2, 3]);
    expect(requests, 4);
  });

  test('unknown free space fails open and the download proceeds', () async {
    var requests = 0;
    final manager = ModelManager(
      maxAttempts: 1,
      retryDelay: Duration.zero,
      documentsDirectory: () async => temp,
      files: _testFiles(),
      availableBytes: (_) async => null,
      clientFactory: () => MockClient.streaming((_, __) async {
        requests++;
        return ok();
      }),
    );
    final model = await manager.ensureModel(onProgress: (_) {});
    expect(await File(model.encoder).readAsBytes(), [1, 2, 3]);
    expect(requests, 4);
  });
}
