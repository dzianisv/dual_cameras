import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'caption_models.dart';

/// Why a model download failed, as a short analytics-safe code (issue
/// #153). The classes separate what the user or the network can fix
/// (`download`), a server-side problem (`server`), bytes that failed the
/// pinned size/hash gate (`verification`), exhausted device storage
/// (`storage` — ENOSPC/EDQUOT only, see [_isStorageExhausted]), and a
/// user stop (`stopped`) — so field telemetry can tell them apart
/// instead of collapsing everything into one bucket.
enum ModelDownloadFailure { download, server, verification, storage, stopped }

class ModelDownloadException implements Exception {
  const ModelDownloadException(
    this.message, {
    this.failure = ModelDownloadFailure.download,
    this.httpStatus,
  });
  final String message;
  final ModelDownloadFailure failure;

  /// HTTP status that caused a server-class failure, for telemetry
  /// (`model_download_failed.http_status`, issue #153); null otherwise.
  final int? httpStatus;

  /// Short reason code for analytics (`model_download_failed.reason`).
  String get reasonCode => failure.name;

  @override
  String toString() => message;
}

/// One model file to download, with its pinned size and content hash.
///
/// [size] and [sha256] are verified after download and on every cache hit.
/// A null [sha256] means the Hub API did not publish a content hash for the
/// file (only its size is pinned); the receipt still records the hash of the
/// bytes actually downloaded, so later corruption is detected and a pin can
/// be added without re-downloading. A null [size] skips the size check.
class ModelFileSpec {
  const ModelFileSpec({
    required this.key,
    required this.name,
    required this.url,
    this.mirrors = const [],
    this.size,
    this.sha256,
  });

  /// 'encoder' | 'decoder' | 'tokens' | 'vad'.
  final String key;
  final String name;

  /// Primary source URL.
  final String url;

  /// Alternate source URLs for the same pinned bytes, tried in rotation
  /// when the primary fails (issue #153: a single host meant one blocked
  /// path failed forever). Every source is held to the same size +
  /// SHA-256 gate, so a mirror cannot smuggle different bytes.
  final List<String> mirrors;

  final int? size;
  final String? sha256;

  /// All sources in preference order: primary first, then mirrors.
  List<String> get sources => [url, ...mirrors];
}

/// Downloads the model once. Interrupted transfers bank their progress
/// unconditionally and resume optimistically (issue #153): the pinned
/// size + SHA-256 gate at completion is what makes that safe — bytes
/// from different files can never combine into a cache hit, because a
/// combined file fails the hash and is discarded. Retries span real
/// mobile outages (8 attempts, exponential backoff capped at 30 s with
/// jitter) and rotate across mirror sources. Neither network exceptions
/// nor signed CDN URLs reach the UI.
///
/// The multilingual Whisper base model (not base.en) plus the Silero VAD
/// model are downloaded into a fresh directory, so an old base.en cache can
/// never be reused. Every file is verified by size and SHA-256 after download
/// and on cache hit; a mismatch is discarded and re-downloaded, never trusted.
class ModelManager {
  ModelManager({
    http.Client Function()? clientFactory,
    Future<Directory> Function()? documentsDirectory,
    this.baseUrl = _defaultWhisperBaseUrl,
    this.vadBaseUrl = _defaultVadBaseUrl,
    this.maxAttempts = 8,
    this.retryDelay = const Duration(seconds: 1),
    this.prepareDeadline = const Duration(minutes: 20),
    Random? random,
    List<ModelFileSpec>? files,
    Future<int?> Function(String path)? availableBytes,
  })  : _clientFactory = clientFactory ?? http.Client.new,
        _documentsDirectory =
            documentsDirectory ?? getApplicationDocumentsDirectory,
        _availableBytes = availableBytes ?? _platformAvailableBytes,
        _random = random ?? Random(),
        _files = files ?? _defaultFiles(baseUrl, vadBaseUrl);

  final http.Client Function() _clientFactory;
  final Future<Directory> Function() _documentsDirectory;

  /// Free bytes on the volume holding [path], for the storage
  /// preflight in [_prepare]; null when unknown (the preflight then
  /// fails open). Injectable for tests.
  final Future<int?> Function(String path) _availableBytes;
  final Random _random;

  /// Platform free-space probe (`dual_cameras_example/storage`,
  /// StorageChannel.kt / AppDelegate.swift). Any error — no handler
  /// (host tests, unregistered engine), a platform failure — returns
  /// null so the preflight fails open and the download proceeds; a
  /// broken probe must never block a download that would have worked.
  static Future<int?> _platformAvailableBytes(String path) async {
    try {
      return await const MethodChannel('dual_cameras_example/storage')
          .invokeMethod<int>('availableBytes', {'path': path});
    } catch (_) {
      return null;
    }
  }

  /// Override only for controlled download integration tests.
  final String baseUrl;

  /// Override only for controlled download integration tests.
  final String vadBaseUrl;
  final int maxAttempts;
  final Duration retryDelay;

  /// Wall-clock bound on one [ensureModel] preparation (issue #139,
  /// proof run 48286205685: preparation sat at progress 0 for
  /// 12 min with no error — per-attempt timeouts and retry budgets
  /// bound hard failures, but a trickling or stall-looping transfer
  /// could outlive every one of them). Past the deadline the
  /// preparation fails with a named timeout error; banked partial
  /// bytes are kept, so a retry resumes instead of restarting.
  final Duration prepareDeadline;
  final List<ModelFileSpec> _files;

  /// True when [e] means the device storage is exhausted (ENOSPC /
  /// EDQUOT). Only then is a filesystem failure a `storage` failure:
  /// retrying a full disk is pointless and "check free storage" is
  /// the right advice. Any other [FileSystemException] (a transient
  /// I/O error, a squatted path) is retryable like a network
  /// interruption — classifying it as storage both misleads the user
  /// and pollutes the `storage` telemetry class (issue #153: the
  /// Dec 9 `storage` events were CI-emulator FS errors that
  /// recovered minutes later, not full disks).
  static bool _isStorageExhausted(FileSystemException e) {
    final code = e.osError?.errorCode;
    // ENOSPC (28, POSIX/Android/iOS); EDQUOT (122 on Linux/Android,
    // 69 on Darwin).
    return code == 28 || code == 122 || code == 69;
  }

  Future<WhisperModelFiles>? _inFlight;
  final Set<void Function(double)> _listeners = {};
  double _progress = 0;
  bool _cancelled = false;
  http.Client? _activeClient;

  /// Completed by [cancel] so a backoff wait ends immediately instead
  /// of sleeping through the delay (Stage 4 review, #157: with the
  /// 30 s backoff cap, an uncancellable wait would make Stop
  /// unresponsive for up to 30 s). Reset with [_cancelled] when a
  /// fresh attempt starts.
  Completer<void> _cancelSignal = Completer<void>();

  static const _defaultWhisperBaseUrl =
      'https://huggingface.co/clairemcw/sherpa-onnx-whisper-base-attention/resolve/main';
  static const _defaultVadBaseUrl =
      'https://huggingface.co/csukuangfj/vad/resolve/main';

  /// Owner-controlled mirror of the 4 model files (GitHub release assets,
  /// issue #153). `hf-mirror.com` was rejected as the mirror: it
  /// 308-redirects to huggingface.co, so it is not an independent byte
  /// source. The release assets are the same pinned bytes (Whisper and
  /// Silero VAD are MIT-licensed); the SHA-256 gate makes the mirror
  /// integrity-safe.
  static const _mirrorBaseUrl =
      'https://github.com/dzianisv/dual_cameras/releases/download/models-v1';
  static const _dirName = 'sherpa-whisper-base';
  static const _timeout = Duration(seconds: 60);

  /// Bounds inside one attempt: range rounds (each must make progress or
  /// restart) and full restarts after discarding banked bytes. Progress
  /// persists across attempts, so a range-capping intermediary still
  /// converges over the retry budget.
  static const _maxRounds = 512;
  static const _maxRestarts = 4;
  static const _backoffCap = Duration(seconds: 30);

  /// Delay before retry [attempt] (0-based): exponential growth from
  /// [retryDelay], capped at 30 s, with jitter in [50%, 100%] of the
  /// capped value so simultaneous retries do not synchronize. The old
  /// fixed 1 s/2 s/4 s schedule burned the whole budget in ~7 s (issue
  /// #153); this one spans minutes of outage. Exposed for tests.
  Duration backoffForAttempt(int attempt) {
    if (retryDelay <= Duration.zero) return Duration.zero;
    var base = retryDelay * (1 << attempt);
    if (base > _backoffCap) base = _backoffCap;
    return base * (0.5 + 0.5 * _random.nextDouble());
  }

  /// Production file list with sizes and hashes pinned from the HuggingFace
  /// Hub tree API (2026-11-11). The int8 encoder/decoder hashes are the
  /// files' LFS oids, which are the SHA-256 of the file content — the CI host
  /// check cross-checks this claim by hashing the downloaded bytes.
  ///
  /// Whisper source is clairemcw/sherpa-onnx-whisper-base-attention, NOT
  /// csukuangfj/sherpa-onnx-whisper-base: the csukuangfj decoder has no
  /// cross-attention outputs, so sherpa-onnx warns "Timestamps will not be
  /// available" and returns no token timestamps (CI run 43002757885). The
  /// clairemcw export was built with sherpa-onnx's
  /// scripts/whisper/export-onnx-with-attention.py and carries the attention
  /// outputs; encoder and decoder are a matched pair (the encoder emits the
  /// cross-attention keys/values the decoder consumes), so both move
  /// together. The csukuangfj pins that were replaced here were verified
  /// against CI downloads first (encoder 0b8fb130…, decoder 9759d217… —
  /// LFS oid == SHA-256 confirmed); see NOTES.md.
  /// base-tokens.txt and silero_vad.onnx hashes are pinned from CI
  /// downloads (2026-11-11, runs 43002757885/43004840994): the tokens hash
  /// is identical for the csukuangfj and clairemcw copies of the file
  /// (same bytes), and the VAD hash matches the Hub tree API LFS oid.
  static List<ModelFileSpec> _defaultFiles(String whisperBase, String vadBase) {
    return [
      ModelFileSpec(
        key: 'encoder',
        name: 'base-encoder.int8.onnx',
        url: '$whisperBase/base-encoder.int8.onnx',
        mirrors: const ['$_mirrorBaseUrl/base-encoder.int8.onnx'],
        size: 29122009,
        sha256:
            '1eaf4df4dc40ec020926955b0f44eb817007fde8ea5702d8e5808df45e3cb895',
      ),
      ModelFileSpec(
        key: 'decoder',
        name: 'base-decoder.int8.onnx',
        url: '$whisperBase/base-decoder.int8.onnx',
        mirrors: const ['$_mirrorBaseUrl/base-decoder.int8.onnx'],
        size: 130804195,
        sha256:
            '331c3f61b61ae3480e5e636b78033f9db5e5c4766ac1dcf8404e91698d447bff',
      ),
      ModelFileSpec(
        key: 'tokens',
        name: 'base-tokens.txt',
        url: '$whisperBase/base-tokens.txt',
        mirrors: const ['$_mirrorBaseUrl/base-tokens.txt'],
        size: 816730,
        sha256:
            'b34b360dbb493e781e479794586d661700670d65564001f23024971d1f2fa126',
      ),
      ModelFileSpec(
        key: 'vad',
        name: 'silero_vad.onnx',
        url: '$vadBase/silero_vad.onnx',
        mirrors: const ['$_mirrorBaseUrl/silero_vad.onnx'],
        size: 1807522,
        sha256:
            'a35ebf52fd3ce5f1469b2a36158dba761bc47b973ea3382b3186ca15b1f5af28',
      ),
    ];
  }

  void cancel() {
    _cancelled = true;
    if (!_cancelSignal.isCompleted) _cancelSignal.complete();
    _activeClient?.close();
  }

  /// True when the in-flight download was cancelled by [cancel]. Cleared
  /// when a fresh attempt starts, so a stop never poisons a later retry.
  bool get isCancelled => _cancelled;

  void _checkCancelled() {
    if (_cancelled) {
      throw const ModelDownloadException(
        'Caption job stopped',
        failure: ModelDownloadFailure.stopped,
      );
    }
  }

  /// Stage telemetry (issue #139): logcat-visible preparation
  /// milestones — file key, attempt, banked bytes; never URLs
  /// (signed CDN URLs must not reach logs).
  void _log(String message) => debugPrint('StoryCamModel: $message');

  Stopwatch? _prepareWatch;

  void _checkDeadline() {
    final watch = _prepareWatch;
    if (watch != null && watch.elapsed > prepareDeadline) {
      throw const ModelDownloadException(
        'Speech model download timed out. Check your connection and retry. '
        'Saved download progress is kept.',
      );
    }
  }

  Future<WhisperModelFiles> ensureModel({
    required void Function(double progress) onProgress,
  }) async {
    if (_inFlight == null) {
      // A fresh attempt: a previous stop must not poison the retry. Only
      // reset when nothing is in flight — a joiner of a dying attempt must
      // still see the cancellation.
      _cancelled = false;
      _cancelSignal = Completer<void>();
      _progress = 0;
    }
    _checkCancelled();
    _listeners.add(onProgress);
    onProgress(_progress);
    final future = _inFlight ??= _prepare();
    try {
      return await future;
    } finally {
      _listeners.remove(onProgress);
      if (identical(_inFlight, future)) _inFlight = null;
    }
  }

  void _report(double value) {
    _progress = value.clamp(0.0, 1.0).toDouble();
    for (final listener in List<void Function(double)>.of(_listeners)) {
      listener(_progress);
    }
  }

  static Future<String> _sha256Hex(File file) async {
    final digest = await crypto.sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  /// A cached file is complete only if its receipt matches the pinned size
  /// and hash, and the bytes on disk still hash to the receipt's hash.
  /// Legacy plain-number receipts fail JSON parsing and are re-downloaded.
  Future<bool> _isComplete(File file, ModelFileSpec spec) async {
    if (!await file.exists()) return false;
    final receipt = File('${file.path}.size');
    if (!await receipt.exists()) return false;
    try {
      final data = jsonDecode(await receipt.readAsString()) as Map;
      final size = data['size'] as int?;
      final hash = data['sha256'] as String?;
      if (size == null || size <= 0) return false;
      if (await file.length() != size) return false;
      if (spec.size != null && size != spec.size) return false;
      if (spec.sha256 != null && hash != spec.sha256) return false;
      if (hash != null && await _sha256Hex(file) != hash) return false;
      return true;
    } on FormatException {
      return false;
    } on TypeError {
      return false;
    }
  }

  Future<WhisperModelFiles> _prepare() async {
    _prepareWatch = Stopwatch()..start();
    try {
      final docs = await _documentsDirectory();
      final dir = Directory('${docs.path}/$_dirName');
      await dir.create(recursive: true);
      final paths = <String, String>{};
      final missing = <ModelFileSpec>[];
      for (final spec in _files) {
        final file = File('${dir.path}/${spec.name}');
        paths[spec.key] = file.path;
        if (!await _isComplete(file, spec)) missing.add(spec);
      }
      _log('prepare start; missing=[${missing.map((s) => s.key).join(',')}]');
      await _preflightStorage(dir, missing);
      for (var i = 0; i < missing.length; i++) {
        _checkCancelled();
        _checkDeadline();
        final spec = missing[i];
        await _downloadWithRetry(
          spec,
          File('${dir.path}/${spec.name}'),
          (p) => _report((i + p) / missing.length),
        );
        _log('file ${spec.key} complete');
        _report((i + 1) / missing.length);
      }
      _checkCancelled();
      _report(1.0);
      _log('prepare complete in ${_prepareWatch!.elapsed.inSeconds}s');
      return WhisperModelFiles(
        encoder: paths['encoder']!,
        decoder: paths['decoder']!,
        tokens: paths['tokens']!,
        vad: paths['vad']!,
      );
    } on ModelDownloadException {
      rethrow;
    } on FileSystemException catch (e) {
      if (_isStorageExhausted(e)) {
        throw const ModelDownloadException(
          'Could not store the speech model. Check free storage and retry.',
          failure: ModelDownloadFailure.storage,
        );
      }
      // A filesystem failure that is not a full disk: "check free
      // storage" would be wrong advice, and the failure is not a
      // storage-class event.
      throw const ModelDownloadException(
        'Could not store the speech model. Restart the app and retry.',
      );
    } catch (_) {
      throw const ModelDownloadException(
        'Speech model unavailable. Check your connection and retry.',
      );
    }
  }

  /// Storage preflight (issue #153): fail before the first request
  /// when the volume clearly cannot hold the missing files, instead
  /// of downloading most of a ~162 MB model into an ENOSPC. Only
  /// bytes still to fetch count — banked `.part` progress is already
  /// on disk and is never touched here. Runs only when every missing
  /// file has a pinned size (an unpinned size makes the requirement
  /// unknowable) and something remains to fetch; an unknown free
  /// space (null probe) fails open.
  Future<void> _preflightStorage(
      Directory dir, List<ModelFileSpec> missing) async {
    if (missing.isEmpty) return;
    var requiredBytes = 0;
    for (final spec in missing) {
      final size = spec.size;
      if (size == null) return;
      final partial = File('${dir.path}/${spec.name}.part');
      final banked = await partial.exists() ? await partial.length() : 0;
      requiredBytes += max(0, size - banked);
    }
    if (requiredBytes <= 0) return;
    final available = await _availableBytes(dir.path);
    if (available == null || available >= requiredBytes) return;
    String mb(int bytes) => (bytes / 1048576).toStringAsFixed(1);
    _log('storage preflight failed: needs $requiredBytes bytes, '
        '$available free');
    throw ModelDownloadException(
      'Not enough free storage for the speech model: needs about '
      '${mb(requiredBytes)} MB, ${mb(available)} MB free. '
      'Free up space and retry. Saved download progress is kept.',
      failure: ModelDownloadFailure.storage,
    );
  }

  Future<void> _downloadWithRetry(
    ModelFileSpec spec,
    File dest,
    void Function(double) onProgress,
  ) async {
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      _checkCancelled();
      _checkDeadline();
      _log('file ${spec.key} attempt ${attempt + 1}/$maxAttempts');
      final client = _clientFactory();
      _activeClient = client;
      try {
        await _download(client, spec, dest, onProgress, attempt: attempt);
        return;
      } catch (error) {
        // A full disk fails fast: retrying cannot free space, and the
        // banked bytes resume once the user does. Any other
        // filesystem failure is transient until proven otherwise —
        // it retries with backoff like a network interruption
        // (issue #153).
        if (error is FileSystemException && _isStorageExhausted(error)) {
          rethrow;
        }
        _checkCancelled();
        // Surface a deadline failure now instead of spending a
        // backoff + another attempt log line on a dead budget.
        _checkDeadline();
        if (attempt + 1 >= maxAttempts) {
          // Preserve a specific failure cause (e.g. a hash mismatch) instead
          // of replacing it with the generic retry message.
          if (error is ModelDownloadException) rethrow;
          if (error is FileSystemException) {
            // Exhausted on a local filesystem failure: connection
            // advice would mislead; the class stays `download`
            // (only ENOSPC/EDQUOT is `storage`).
            throw const ModelDownloadException(
              'Could not store the speech model. Restart the app and '
              'retry. Saved download progress is kept.',
            );
          }
          throw const ModelDownloadException(
            'Speech model download interrupted after automatic retries. '
            'Check your connection and tap Retry. Saved download progress is kept.',
          );
        }
      } finally {
        client.close();
        _activeClient = null;
      }
      // Cancellable backoff: Stop must interrupt the wait, not sleep
      // through it.
      await Future.any([
        Future<void>.delayed(backoffForAttempt(attempt)),
        _cancelSignal.future,
      ]);
      _checkCancelled();
    }
    throw const ModelDownloadException(
      'Speech model download could not start.',
    );
  }

  /// Download one file, banking progress in `<dest>.part` as it goes.
  ///
  /// Issue #153 semantics:
  /// - Banked bytes are kept unconditionally (a validator only enables
  ///   `If-Range`; it is no longer required to keep progress). The pinned
  ///   size + SHA-256 gate in [tryFinalize] is what makes optimistic
  ///   resume safe.
  /// - Bounded 206 responses append and loop for the next range inside
  ///   the same attempt; a stream that closes early loops the same way
  ///   while progress is made.
  /// - 416, a changed validator, an invalid range, or a size mismatch
  ///   discards the banked bytes and restarts inside the attempt from
  ///   the next source — none of them consume retry budget.
  /// - Sources rotate: attempt N starts at source N, and each in-attempt
  ///   restart moves to the next source.
  Future<void> _download(
    http.Client client,
    ModelFileSpec spec,
    File dest,
    void Function(double) onProgress, {
    required int attempt,
  }) async {
    final partial = File('${dest.path}.part');
    final resumeFile = File('${dest.path}.part.json');
    final receipt = File('${dest.path}.size');
    final receiptPartial = File('${receipt.path}.part');
    final sources = spec.sources;
    var sourceIndex = attempt % sources.length;
    var received = 0;

    Future<void> discardPartial() async {
      if (await partial.exists()) await partial.delete();
      if (await resumeFile.exists()) await resumeFile.delete();
    }

    Future<void> bankState(String? validator, int? total) =>
        resumeFile.writeAsString(
          jsonEncode({'validator': validator, 'total': total}),
          flush: true,
        );

    /// Verify the banked bytes against the pins and promote them to a
    /// cache hit. Returns false when verification fails (bytes kept);
    /// the caller decides whether to discard and restart.
    Future<bool> tryFinalize(int bytes) async {
      if (bytes <= 0) return false;
      if (spec.size != null && bytes != spec.size) return false;
      final digest = await _sha256Hex(partial);
      if (spec.sha256 != null && digest != spec.sha256) return false;
      await partial.rename(dest.path);
      await receiptPartial.writeAsString(
        jsonEncode({'size': bytes, 'sha256': digest}),
        flush: true,
      );
      await receiptPartial.rename(receipt.path);
      if (await resumeFile.exists()) await resumeFile.delete();
      return true;
    }

    try {
      if (await receipt.exists()) await receipt.delete();

      // Load banked progress. The partial's length is authoritative; the
      // resume JSON only carries the validator/total learned earlier.
      String? validator;
      int? expectedTotal = spec.size;
      if (await partial.exists()) {
        received = await partial.length();
        try {
          if (await resumeFile.exists()) {
            final metadata = jsonDecode(await resumeFile.readAsString()) as Map;
            validator = metadata['validator'] as String?;
            final total = metadata['total'] as int?;
            if (total != null) {
              if (spec.size != null && total != spec.size) {
                // Banked bytes belong to a different upstream file.
                await discardPartial();
                received = 0;
                validator = null;
              } else {
                expectedTotal = total;
              }
            }
          }
        } on FormatException {
          validator = null; // keep the bytes; the hash gate decides
        } on TypeError {
          validator = null;
        }
        if (spec.size != null && received > spec.size!) {
          await discardPartial();
          received = 0;
          validator = null;
        }
        if (received > 0 && validator == null && spec.sha256 == null) {
          // No hash pin and no validator: banked bytes cannot be
          // resumed safely (see the rounds-loop guard).
          await discardPartial();
          received = 0;
        }
      }
      if (received > 0 && expectedTotal != null && received >= expectedTotal) {
        if (received == expectedTotal && await tryFinalize(received)) {
          // Full-size partial from an earlier session, verified in
          // place with zero network.
          onProgress(1.0);
          return;
        }
        await discardPartial();
        received = 0;
        validator = null;
      }

      var restarts = 0;
      var rounds = 0;

      /// Discard banked bytes and restart inside this attempt from the
      /// next source. Returns false when the restart budget is spent.
      Future<bool> restart() async {
        await discardPartial();
        received = 0;
        validator = null;
        expectedTotal = spec.size;
        sourceIndex = (sourceIndex + 1) % sources.length;
        return ++restarts <= _maxRestarts;
      }

      while (true) {
        _checkCancelled();
        _checkDeadline();
        if (++rounds > _maxRounds) {
          throw const ModelDownloadException(
            'Speech model download was incomplete.',
          );
        }
        if (received > 0 && validator == null && spec.sha256 == null) {
          // Optimistic (validator-less) resume is only safe when the
          // pinned SHA-256 gates the result. Without a hash pin, bytes
          // from two sources could combine undetected — restart instead
          // (Stage 4 review, #157). Production specs all pin the hash.
          if (!await restart()) {
            throw const ModelDownloadException(
              'Speech model download was incomplete.',
            );
          }
          continue;
        }
        final roundStart = received;
        var streamStart = received;
        final request = http.Request('GET', Uri.parse(sources[sourceIndex]));
        request.headers['Accept-Encoding'] = 'identity';
        if (received > 0) {
          request.headers['Range'] = 'bytes=$received-';
          final ifRange = validator;
          if (ifRange != null) request.headers['If-Range'] = ifRange;
        }
        final response = await client.send(request).timeout(_timeout);
        _checkCancelled();

        if (response.statusCode == 416) {
          // The banked offset is unsatisfiable on this source (its file
          // differs). A full-size partial was already verified above, so
          // this never discards a complete file.
          if (!await restart()) {
            throw const ModelDownloadException(
              'Speech model server unavailable.',
              failure: ModelDownloadFailure.server,
              httpStatus: 416,
            );
          }
          continue;
        }
        if (response.statusCode == 206) {
          final range = RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$')
              .firstMatch(response.headers['content-range'] ?? '');
          final start = range == null ? null : int.tryParse(range[1]!);
          final total = (range == null || range[3] == '*')
              ? null
              : int.tryParse(range[3]!);
          final returnedValidator = validator?.startsWith('"') == true
              ? response.headers['etag']
              : response.headers['last-modified'];
          final validatorChanged = validator != null &&
              returnedValidator != null &&
              returnedValidator != validator;
          final totalMismatch = total != null &&
              ((spec.size != null && total != spec.size) ||
                  (expectedTotal != null && total != expectedTotal));
          if (range == null ||
              start != received ||
              validatorChanged ||
              totalMismatch) {
            if (!await restart()) {
              throw const ModelDownloadException(
                'Speech model server unavailable.',
                failure: ModelDownloadFailure.server,
                httpStatus: 206,
              );
            }
            continue;
          }
          if (total != null) expectedTotal = total;
          await bankState(validator, expectedTotal);
          received = await _streamRound(
            response,
            partial,
            received,
            expectedTotal,
            onProgress,
            streamStart,
          );
        } else if (response.statusCode == 200) {
          // Full body: banked bytes are replaced, never appended to.
          final total = response.contentLength ?? spec.size;
          if (spec.size != null && total != null && total != spec.size) {
            if (!await restart()) {
              throw const ModelDownloadException(
                'Speech model changed on the server. Check for an app update.',
                failure: ModelDownloadFailure.server,
                httpStatus: 200,
              );
            }
            continue;
          }
          if (roundStart > 0 && ++restarts > _maxRestarts) {
            // The source keeps ignoring Range and truncating: each
            // replace discards banked bytes, so it spends restart
            // budget like any other restart.
            throw const ModelDownloadException(
              'Speech model download was incomplete.',
            );
          }
          received = 0;
          streamStart = 0;
          expectedTotal = total;
          final etag = response.headers['etag'];
          validator = etag != null && !etag.startsWith('W/')
              ? etag
              : response.headers['last-modified'];
          await bankState(validator, expectedTotal);
          received = await _streamRound(
            response,
            partial,
            received,
            expectedTotal,
            onProgress,
            streamStart,
          );
        } else {
          throw ModelDownloadException(
            'Speech model server unavailable.',
            failure: ModelDownloadFailure.server,
            httpStatus: response.statusCode,
          );
        }

        if (expectedTotal != null && received >= expectedTotal!) {
          if (received == expectedTotal && await tryFinalize(received)) {
            onProgress(1.0);
            return;
          }
          // Overshoot or hash mismatch: the bytes are wrong.
          if (!await restart()) {
            throw const ModelDownloadException(
              'Speech model failed verification. Check your connection and retry.',
              failure: ModelDownloadFailure.verification,
            );
          }
          continue;
        }
        if (expectedTotal == null) {
          // Clean end of a body with no declared length: the pins decide.
          if (await tryFinalize(received)) {
            onProgress(1.0);
            return;
          }
          if (!await restart()) {
            throw const ModelDownloadException(
              'Speech model failed verification. Check your connection and retry.',
              failure: ModelDownloadFailure.verification,
            );
          }
          continue;
        }
        if (received <= streamStart) {
          throw const ModelDownloadException(
            'Speech model download was incomplete.',
          );
        }
        _log(
          'file ${spec.key} banked $received/${expectedTotal ?? -1} '
          'bytes (round $rounds)',
        );
        // Progress was made: loop for the next range within this attempt.
      }
    } catch (_) {
      // A zero-byte partial is not progress; do not leave one behind.
      // The file's length is the ground truth (a failed round may have
      // streamed bytes the local counter never saw assigned).
      try {
        if (!await partial.exists() || await partial.length() == 0) {
          await discardPartial();
        }
      } catch (_) {}
      rethrow;
    } finally {
      if (await receiptPartial.exists()) await receiptPartial.delete();
    }
  }

  /// Stream one response body into [partial], continuing at [received]
  /// bytes. Returns the byte count actually on disk. A stream error
  /// after progress was made returns normally (the caller loops for the
  /// next range); an error with no progress rethrows so the attempt
  /// fails and backs off. A [FileSystemException] always rethrows —
  /// never folded into the resumable-progress return, because the
  /// in-memory counter may overstate flushed bytes. The retry loop
  /// classifies it by errno: ENOSPC/EDQUOT fails fast as `storage`,
  /// anything else retries with backoff (issue #153). Banked bytes
  /// stay on disk either way.
  Future<int> _streamRound(
    http.StreamedResponse response,
    File partial,
    int received,
    int? expectedTotal,
    void Function(double) onProgress,
    int streamStart,
  ) async {
    final sink = partial.openWrite(
      mode: received > 0 ? FileMode.append : FileMode.write,
    );
    var count = received;
    try {
      await sink.addStream(
        response.stream.timeout(_timeout).map((chunk) {
          _checkCancelled();
          // A trickling stream (a chunk inside every inter-chunk
          // timeout) must still hit the preparation deadline: the
          // round-boundary checks alone would never fire while one
          // round streams forever.
          _checkDeadline();
          count += chunk.length;
          if (expectedTotal != null && expectedTotal > 0) {
            onProgress((count / expectedTotal).clamp(0.0, 1.0).toDouble());
          }
          return chunk;
        }),
      );
      await sink.close();
    } on FileSystemException {
      // Filesystem failure from the stream/write path (including a
      // failed flush on the success-path close above): rethrow for
      // errno classification in the retry loop, never as a resumable
      // network interruption. The in-memory counter may overstate
      // flushed bytes, so nothing here may resume from it.
      try {
        await sink.close();
      } catch (_) {}
      rethrow;
    } catch (_) {
      // Best-effort close: addStream's error path already closes the
      // sink, and a second close throws a spurious "File closed"
      // FileSystemException that is not a storage failure. Genuine
      // write failures surface through addStream above; progress is
      // judged by the file's length below, not by close().
      try {
        await sink.close();
      } catch (_) {}
      _checkCancelled();
      // The file's length is the truth: bytes the counter saw but the
      // sink never flushed must not be skipped by the next Range.
      final onDisk = await partial.exists() ? await partial.length() : 0;
      if (onDisk > streamStart) return onDisk;
      rethrow;
    }
    _checkCancelled();
    return partial.length();
  }
}
