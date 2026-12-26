import 'dart:convert';
import 'dart:io';

import 'batch_cancellation.dart';
import 'failures.dart';
import 'http_transport.dart';
import 'manga_dex_catalog.dart';
import 'manga_dex_node_scope.dart';
import 'manga_dex_rate_limits.dart';
import 'page_transfer.dart';

class MangaDexImageManifest {
  MangaDexImageManifest({
    required this.chapterId,
    required this.scope,
    required this.baseUrl,
    required this.filenames,
    required this.fetchedAt,
  });

  static const _timeToLive = Duration(minutes: 15);

  final String chapterId;
  final MangaDexNodeScope scope;
  final String baseUrl;
  final List<String> filenames;
  final DateTime fetchedAt;

  List<String> get imageUrls => filenames.map(scope.pageUrl).toList();

  bool get isExpired => !DateTime.now().isBefore(fetchedAt.add(_timeToLive));
}

/// Resolves one chapter's ordered MangaDex@Home `data` list.
class MangaDexAtHomeClient {
  MangaDexAtHomeClient({this._openConnection = openIoConnection, MangaDexRateLimits? rateLimits})
    : _rateLimits = rateLimits ?? mangaDexSharedRateLimits;

  static const _maxResponseBytes = 512 * 1024;

  final OpenConnection _openConnection;
  final MangaDexRateLimits _rateLimits;

  Future<MangaDexImageManifest> fetch(String chapterId, BatchCancellation cancellation) async {
    void checkActive() => cancellation.throwIfCancelled('MangaDex request cancelled');
    if (!uuidPattern.hasMatch(chapterId)) throw const PermanentBatchFailure('MangaDex chapter ID is invalid.');
    await _rateLimits.awaitAtHome(checkActive);
    final connection = _openConnection(
      Uri.parse('https://api.mangadex.org/at-home/server/$chapterId?forcePort443=true'),
    );
    final unregister = cancellation.onCancel(connection.disconnect);
    try {
      final status = await connection.send(
        headers: const {'Accept': 'application/json', 'User-Agent': mangaDexUserAgent},
      );
      if (status == 429) {
        _rateLimits.extendFromRateLimitHeader(connection.header('x-ratelimit-retry-after'));
        throw const IoFailure('MangaDex@Home rate limited the request.');
      }
      if (status >= 400 && status < 500) {
        throw PermanentBatchFailure('MangaDex@Home rejected chapter (HTTP $status).');
      }
      if (!isSuccess(status)) throw IoFailure('MangaDex@Home failed (HTTP $status).');
      final bytes = await readBounded(
        connection,
        limit: _maxResponseBytes,
        checkActive: checkActive,
        tooLarge: () => const PermanentBatchFailure('MangaDex@Home response exceeded size limit.'),
      );
      return _parse(chapterId, decodeJsonObject(bytes));
    } on IoFailure {
      checkActive();
      rethrow;
    } finally {
      unregister();
      connection.disconnect();
    }
  }

  static MangaDexImageManifest _parse(String chapterId, Map<String, Object?>? json) {
    if (json == null) throw const PermanentBatchFailure('MangaDex@Home returned malformed JSON.');
    final baseUrl = json['baseUrl'];
    if (baseUrl is! String || baseUrl.trim().isEmpty) {
      throw const PermanentBatchFailure('MangaDex@Home response has no image base URL.');
    }
    final chapter = json['chapter'];
    if (chapter is! Map) throw const PermanentBatchFailure('MangaDex@Home response has no chapter metadata.');
    final hash = chapter['hash'];
    if (hash is! String || hash.trim().isEmpty) {
      throw const PermanentBatchFailure('MangaDex@Home response has no page hash.');
    }
    final pages = chapter['data'];
    if (pages is! List) throw const PermanentBatchFailure('MangaDex@Home response has no original-quality pages.');
    final filenames = [for (final page in pages) page is String ? page.trim() : ''];
    if (filenames.contains('')) throw const PermanentBatchFailure('MangaDex@Home page list is malformed.');
    if (filenames.isEmpty) throw const PermanentBatchFailure('MangaDex chapter has no readable pages.');
    final manifest = MangaDexImageManifest(
      chapterId: chapterId,
      scope: MangaDexNodeScope.fromApi(baseUrl, hash),
      baseUrl: baseUrl,
      filenames: filenames,
      fetchedAt: DateTime.now(),
    );
    manifest.imageUrls; // Rejects unsafe filenames before any transfer starts.
    return manifest;
  }
}

/// Tells MangaDex how its volunteer nodes perform, as its API terms ask.
class MangaDexImageReporter {
  const MangaDexImageReporter([this._openConnection = openIoConnection]);

  static const _timeout = Duration(seconds: 2);

  final OpenConnection _openConnection;

  Future<void> report(String baseUrl, MangaDexPageAttempt attempt, BatchCancellation cancellation) async {
    if (baseUrl.toLowerCase().contains('mangadex.org') || cancellation.cancelled) return;
    final connection = _openConnection(Uri.parse('https://api.mangadex.network/report'));
    final unregister = cancellation.onCancel(connection.disconnect);
    try {
      await connection.send(
        method: 'POST',
        headers: const {
          HttpHeaders.contentTypeHeader: 'application/json',
          HttpHeaders.acceptHeader: 'application/json',
          HttpHeaders.userAgentHeader: mangaDexUserAgent,
        },
        body: utf8.encode(
          jsonEncode({
            'url': attempt.url,
            'success': attempt.success,
            'bytes': attempt.bytes,
            'duration': attempt.durationMillis,
            'cached': attempt.cached,
          }),
        ),
        connectTimeout: _timeout,
        readTimeout: _timeout,
      );
    } on IoFailure {
      // Best-effort reporting cannot change the downloaded page.
    } finally {
      unregister();
      connection.disconnect();
    }
  }
}
