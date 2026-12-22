import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'batch_cancellation.dart';
import 'failures.dart';
import 'http_transport.dart';
import 'manga_dex_node_scope.dart';
import 'manga_source.dart';
import 'random_id.dart';

/// Outcome of one page request to a MangaDex@Home node, as its report API wants it.
class MangaDexPageAttempt {
  const MangaDexPageAttempt({
    required this.url,
    required this.success,
    required this.bytes,
    required this.durationMillis,
    required this.cached,
  });

  final String url;
  final bool success;
  final int bytes;
  final int durationMillis;
  final bool cached;
}

typedef PageProgress = FutureOr<void> Function(int completedPages, int totalPages);
typedef UrlValidator = Uri Function(String);

/// Streams one chapter's pages to indexed app-private files; packaging remains a later step.
class PageTransfer {
  const PageTransfer({
    this._validateUrl = MangaUrlPolicy.validateAnyImage,
    this._openConnection = openIoConnection,
    this._workers,
  });

  static const _defaultWorkers = 6;
  static const _maxRedirects = 5;
  static const _connectTimeout = Duration(seconds: 15);
  static const _readTimeout = Duration(seconds: 20);
  static const _backoff = [Duration(milliseconds: 250), Duration(milliseconds: 500)];

  /// Pages fetched at once, read at the start of each chapter.
  final int Function()? _workers;
  final UrlValidator _validateUrl;
  final OpenConnection _openConnection;

  /// Downloads [imageUrls] in parallel and returns their files in source order.
  ///
  /// [urlValidator] marks a MangaDex@Home transfer: it replaces the static image
  /// policy, and node failures ask for a fresh manifest while [refreshNodeOnFailure].
  Future<List<File>> downloadChapter(
    List<String> imageUrls,
    Directory parentDirectory,
    BatchCancellation cancellation, {
    RetryAfterGate? retryAfterGate,
    PageProgress? onPageComplete,
    String? sourceUrl,
    UrlValidator? urlValidator,
    FutureOr<void> Function(MangaDexPageAttempt)? onAttempt,
    bool refreshNodeOnFailure = true,
  }) async {
    require(imageUrls.isNotEmpty, 'Chapter has no image URLs.');
    cancellation.throwIfCancelled();
    await parentDirectory.create(recursive: true);
    final directory = Directory(p.join(parentDirectory.path, 'chapter-${randomUuid()}'));
    await directory.create();

    // Stops the remaining pages when one fails, without cancelling the caller's signal.
    final abort = cancellation.child();
    final job = _TransferJob(
      transfer: this,
      directory: directory,
      abort: abort,
      gate: retryAfterGate ?? RetryAfterGate(),
      source: sourceUrl == null ? null : MangaUrlPolicy.sourceForStory(sourceUrl),
      urlValidator: urlValidator,
      onAttempt: onAttempt,
      refreshNodeOnFailure: refreshNodeOnFailure,
    );
    final files = List<File?>.filled(imageUrls.length, null);
    var nextIndex = 0;
    var completedPages = 0;
    (Object, StackTrace)? firstFailure;

    Future<void> work() async {
      while (!abort.cancelled && nextIndex < imageUrls.length) {
        final index = nextIndex++;
        try {
          files[index] = await job.transferWithRetry(imageUrls[index], index);
          await onPageComplete?.call(++completedPages, imageUrls.length);
        } catch (failure, stack) {
          firstFailure ??= (
            cancellation.cancelled && failure is! BatchCancelledException
                ? BatchCancelledException('Transfer cancelled', failure)
                : failure,
            stack,
          );
          abort.cancel(explicit: false);
        }
      }
    }

    try {
      await Future.wait([for (var i = 0; i < min(_workers?.call() ?? _defaultWorkers, imageUrls.length); i++) work()]);
      if (firstFailure case (final failure, final stack)) Error.throwWithStackTrace(failure, stack);
      cancellation.throwIfCancelled();
      return [for (final file in files) file ?? (throw const IoFailure('Page transfer stopped early'))];
    } catch (_) {
      if (await directory.exists()) await directory.delete(recursive: true);
      rethrow;
    } finally {
      abort.settle();
    }
  }
}

class _TransferJob {
  _TransferJob({
    required this.transfer,
    required this.directory,
    required this.abort,
    required this.gate,
    required this.source,
    required this.urlValidator,
    required this.onAttempt,
    required this.refreshNodeOnFailure,
  });

  final PageTransfer transfer;
  final Directory directory;
  final BatchCancellation abort;
  final RetryAfterGate gate;
  final MangaSource? source;
  final UrlValidator? urlValidator;
  final FutureOr<void> Function(MangaDexPageAttempt)? onAttempt;
  final bool refreshNodeOnFailure;

  Future<File> transferWithRetry(String url, int index) async {
    final name = 'page-${(index + 1).toString().padLeft(5, '0')}';
    for (var attempt = 0; ; attempt++) {
      abort.throwIfCancelled('Chapter transfer stopped');
      final temp = File(p.join(directory.path, '$name-${randomUuid()}.part'));
      try {
        final extension = await _requestImage(url, temp);
        abort.throwIfCancelled('Chapter transfer stopped');
        return await temp.rename(p.join(directory.path, '$name.$extension'));
      } catch (failure) {
        if (await temp.exists()) await temp.delete();
        if (failure is! _RetryableTransferException) rethrow;
        if (attempt == PageTransfer._backoff.length) {
          if (urlValidator != null && refreshNodeOnFailure && failure.refreshNode) {
            throw MangaDexManifestRefreshRequired('MangaDex node request failed after retries', failure);
          }
          throw IoFailure('Image request failed after bounded retries', failure);
        }
        await abort.delay(PageTransfer._backoff[attempt]);
      }
    }
  }

  /// Streams the image at [start] into [temp] and returns its file extension.
  Future<String> _requestImage(String start, File temp) async {
    var current = _validate(start);
    for (var redirects = 0; ; redirects++) {
      // Every request start passes this gate, so one 429 pauses the whole batch.
      await gate.awaitStart(abort);
      final connection = transfer._openConnection(current);
      final unregister = abort.onCancel(connection.disconnect);
      final attempt = _Attempt();
      var redirected = false;
      try {
        final status = await connection.send(
          headers: {if (source == MangaSource.godDoujin) 'Referer': 'https://god-doujin.com/'},
          connectTimeout: PageTransfer._connectTimeout,
          readTimeout: PageTransfer._readTimeout,
        );
        if (isRedirect(status)) {
          redirected = true;
          final location = connection.header('location');
          if (location == null) throw const IoFailure('Image redirect has no Location header');
          if (redirects == PageTransfer._maxRedirects) throw const IoFailure('Too many image redirects');
          current = _redirect(current, location);
          continue;
        }
        _checkStatus(status, connection);
        attempt.cached = connection.header('x-cache')?.toUpperCase() == 'HIT';
        final extension = await _saveImage(connection, temp, attempt);
        attempt.success = true;
        return extension;
      } on IoFailure catch (failure) {
        abort.throwIfCancelled('Transfer cancelled');
        // A plain IoFailure from the connection itself is transient; the typed ones already decided.
        if (failure.runtimeType == IoFailure && !redirected) {
          throw _RetryableTransferException('Image request failed', cause: failure);
        }
        rethrow;
      } finally {
        unregister();
        connection.disconnect();
        if (!redirected && !abort.cancelled) await _report(current, attempt);
      }
    }
  }

  void _checkStatus(int status, HttpConnection connection) {
    if (isSuccess(status)) return;
    final isNode = urlValidator != null;
    if (status == 403 && isNode) {
      throw MangaDexManifestRefreshRequired('MangaDex node rejected page request (HTTP $status).');
    }
    if (status == 401 || status == 403) {
      throw PermanentBatchFailure('Image host refused access (HTTP $status).');
    }
    if ((status == 404 || status == 410) && isNode) {
      throw MangaDexManifestRefreshRequired('MangaDex node page expired (HTTP $status).');
    }
    if (status == 429) {
      gate.extend(connection.header('retry-after'));
      throw const _RetryableTransferException('Image host rate limited the request', refreshNode: false);
    }
    if (status == 408) throw const _RetryableTransferException('Image request timed out (HTTP 408)');
    if (status >= 500 && status < 600) throw _RetryableTransferException('Image server error (HTTP $status)');
    throw PermanentBatchFailure('Image request failed (HTTP $status)');
  }

  Future<String> _saveImage(HttpConnection connection, File temp, _Attempt attempt) async {
    final mediaType = mediaTypeOf(connection) ?? '';
    if (!mediaType.startsWith('image/') || mediaType == 'image/') {
      throw const PermanentBatchFailure('Image response has a non-image media type');
    }
    final declared = connection.header('content-length')?.trim();
    final expectedLength = declared == null ? null : int.tryParse(declared);
    if (declared != null && (expectedLength == null || expectedLength < 0)) {
      throw const PermanentBatchFailure('Image response has an invalid Content-Length');
    }
    final output = await temp.open(mode: FileMode.write);
    try {
      final pending = BytesBuilder(copy: false);
      String? extension;
      while (true) {
        abort.throwIfCancelled('Chapter transfer stopped');
        final chunk = await connection.read();
        if (chunk != null) {
          attempt.bytes += chunk.length;
          pending.add(chunk);
        }
        if (extension == null && (chunk == null || pending.length >= 12)) {
          extension = rasterExtension(pending.toBytes());
          if (extension == null) throw const PermanentBatchFailure('Image response is not a supported raster image');
        }
        if (extension != null && pending.isNotEmpty) await output.writeFrom(pending.takeBytes());
        if (chunk == null) break;
      }
      await output.flush();
      if (expectedLength != null && attempt.bytes != expectedLength) {
        throw const PermanentBatchFailure('Image byte count does not match Content-Length');
      }
      return extension!;
    } finally {
      await output.close();
    }
  }

  Uri _validate(String value) {
    final validator = urlValidator;
    if (validator != null) return validator(value);
    final source = this.source;
    return source == null ? transfer._validateUrl(value) : MangaUrlPolicy.validateImage(source, value);
  }

  Uri _redirect(Uri current, String location) {
    final source = this.source;
    return urlValidator == null && source != null
        ? MangaUrlPolicy.resolveImage(source, current, location)
        : _validate(current.resolve(location).toString());
  }

  Future<void> _report(Uri url, _Attempt attempt) async {
    if (urlValidator == null || url.host.contains('mangadex.org')) return;
    try {
      await onAttempt?.call(
        MangaDexPageAttempt(
          url: url.toString(),
          success: attempt.success,
          bytes: attempt.bytes,
          durationMillis: attempt.stopwatch.elapsedMilliseconds,
          cached: attempt.cached,
        ),
      );
    } catch (_) {
      // Reporting is best effort and must not fail the image transfer.
    }
  }
}

class _Attempt {
  final stopwatch = Stopwatch()..start();
  var success = false;
  var bytes = 0;
  var cached = false;
}

class _RetryableTransferException extends IoFailure {
  const _RetryableTransferException(String message, {this.refreshNode = true, Object? cause}) : super(message, cause);

  final bool refreshNode;
}

/// Shared pause that a 429 response imposes on every transfer of one batch.
class RetryAfterGate {
  static const _maxSleepMillis = 60000;

  final _clock = Stopwatch()..start();
  var _reopenAtMillis = 0;

  Future<void> awaitStart(BatchCancellation cancellation) async {
    while (true) {
      cancellation.throwIfCancelled('Transfer cancelled');
      final wait = _reopenAtMillis - _clock.elapsedMilliseconds;
      if (wait <= 0) return;
      await cancellation.delay(Duration(milliseconds: min(wait, _maxSleepMillis)));
    }
  }

  void extend(String? retryAfter) {
    _reopenAtMillis = max(_reopenAtMillis, _clock.elapsedMilliseconds + parseRetryAfterMillis(retryAfter));
  }
}

/// File extension proven by the leading bytes, or null when they match no supported image.
String? rasterExtension(Uint8List bytes) {
  bool matches(List<int> signature, [int offset = 0]) {
    if (bytes.length < offset + signature.length) return false;
    for (var i = 0; i < signature.length; i++) {
      if (bytes[offset + i] != signature[i]) return false;
    }
    return true;
  }

  if (matches(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) return 'png';
  if (matches(const [0xFF, 0xD8, 0xFF])) return 'jpg';
  if (matches('GIF87a'.codeUnits) || matches('GIF89a'.codeUnits)) return 'gif';
  if (matches('RIFF'.codeUnits) && matches('WEBP'.codeUnits, 8)) return 'webp';
  if (matches('BM'.codeUnits)) return 'bmp';
  return null;
}
