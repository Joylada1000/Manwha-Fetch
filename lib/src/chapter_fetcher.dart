import 'batch_cancellation.dart';
import 'failures.dart';
import 'http_transport.dart';
import 'manga_source.dart';
import 'story_page_fetcher.dart';

/// Fetches one bounded chapter document; parsing and downstream batch state stay outside this class.
class ChapterFetcher {
  const ChapterFetcher({
    this._validateUrl = MangaUrlPolicy.validateAnyDocument,
    this._openConnection = openIoConnection,
  });

  static const _retryDelays = [Duration(milliseconds: 250), Duration(milliseconds: 500)];
  static const _maxRetryAfterMillis = 60000;

  final Uri Function(String) _validateUrl;
  final OpenConnection _openConnection;

  Future<FetchedPage> fetch(String chapterUrl, BatchCancellation cancellation) async {
    for (var attempt = 0; ; attempt++) {
      cancellation.throwIfCancelled('Chapter fetch cancelled');
      final isLast = attempt == _retryDelays.length;
      try {
        return await _fetchOnce(chapterUrl, cancellation);
      } on FatalFetchException {
        rethrow;
      } on PermanentBatchFailure {
        rethrow;
      } on IoFailure catch (failure) {
        cancellation.throwIfCancelled('Chapter fetch cancelled');
        if (isLast) {
          if (failure is! _RetryableFetchException) rethrow;
          throw IoFailure('Chapter request failed after bounded retries', failure);
        }
        final retryAfter = failure is _RetryableFetchException ? failure.retryAfterMillis : null;
        await cancellation.delay(retryAfter == null ? _retryDelays[attempt] : Duration(milliseconds: retryAfter));
      }
    }
  }

  Future<FetchedPage> _fetchOnce(String start, BatchCancellation cancellation) async {
    final source = MangaUrlPolicy.sourceForDocumentOrNull(start);
    Uri validate(String value) => source == null ? _validateUrl(value) : MangaUrlPolicy.validateDocument(source, value);
    void checkActive() => cancellation.throwIfCancelled('Chapter fetch cancelled');

    var current = validate(start);
    for (var redirects = 0; ; redirects++) {
      checkActive();
      final connection = _openConnection(current);
      final unregister = cancellation.onCancel(connection.disconnect);
      try {
        final status = await connection.send(headers: const {'Accept': 'text/html,application/xhtml+xml'});
        checkActive();
        if (isRedirect(status)) {
          if (redirects == maxRedirects) throw const IoFailure('Too many chapter redirects');
          final location = connection.header('location');
          if (location == null) throw const IoFailure('Chapter redirect has no destination');
          current = source != null
              ? MangaUrlPolicy.resolveDocument(source, current, location)
              : validate(current.resolve(location).toString());
          continue;
        }
        if (status == 401 || status == 403) {
          throw FatalFetchException('${source?.displayName ?? 'Manga source'} refused access (HTTP $status)');
        }
        if (status == 429) {
          final retryAfter = parseRetryAfterMillis(connection.header('retry-after'));
          if (retryAfter > _maxRetryAfterMillis) {
            throw const FatalFetchException('Chapter server requested Retry-After beyond the 60-second retry limit');
          }
          throw _RetryableFetchException('Chapter request rate limited (HTTP $status)', retryAfter);
        }
        if (status == 408) throw _RetryableFetchException('Chapter request timed out (HTTP $status)');
        if (status >= 500 && status < 600) throw _RetryableFetchException('Chapter server failed (HTTP $status)');
        if (!isSuccess(status)) throw FatalFetchException('Chapter request failed (HTTP $status)');

        final mediaType = mediaTypeOf(connection);
        if (!htmlMediaTypes.contains(mediaType)) {
          throw FatalFetchException('Unexpected chapter content type: ${mediaType ?? 'unknown'}');
        }
        final bytes = await readBounded(
          connection,
          limit: maxHtmlBytes,
          checkActive: checkActive,
          tooLarge: () => const FatalFetchException('Chapter document exceeds size limit'),
        );
        return (html: decodeBody(connection, bytes), finalUrl: current.toString());
      } finally {
        unregister();
        connection.disconnect();
      }
    }
  }
}

class _RetryableFetchException extends IoFailure {
  const _RetryableFetchException(super.message, [this.retryAfterMillis]);

  final int? retryAfterMillis;
}
