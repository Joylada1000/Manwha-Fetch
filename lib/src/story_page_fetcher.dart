import 'failures.dart';
import 'http_transport.dart';
import 'manga_source.dart';

typedef FetchedPage = ({String html, String finalUrl});

const maxHtmlBytes = 4 * 1024 * 1024;
const maxRedirects = 5;

/// Bounded, cancellable story-page and catalog transport. Source identity remains fixed through redirects.
class StoryPageFetcher {
  const StoryPageFetcher([this._openConnection = openIoConnection]);

  static const _userAgent = 'Panelist/0.2.2 (Android)';

  final OpenConnection _openConnection;

  Future<FetchedPage> fetch(
    Uri start, {
    required void Function() checkActive,
    void Function(HttpConnection?)? onConnection,
    String context = 'story',
  }) async {
    final isCatalog = context == 'catalog';
    final source = MangaUrlPolicy.sourceForStory(start.toString());
    var current = MangaUrlPolicy.validateDocument(source, start.toString());
    for (var redirects = 0; ; redirects++) {
      checkActive();
      final connection = _openConnection(current);
      onConnection?.call(connection);
      try {
        final status = await connection.send(
          headers: const {
            'Accept': 'text/html,application/xhtml+xml',
            'User-Agent': _userAgent,
          },
        );
        checkActive();
        if (isRedirect(status)) {
          if (redirects == maxRedirects) {
            throw const FatalFetchException('Too many story redirects');
          }
          final location = connection.header('location');
          if (location == null) {
            throw const FatalFetchException('Story redirect has no destination');
          }
          current = MangaUrlPolicy.resolveDocument(source, current, location);
          continue;
        }
        if (status == 401 || status == 403) {
          throw FatalFetchException(
            '${source.displayName} refused access (HTTP $status); '
            '${isCatalog ? 'catalog unavailable' : 'complete story data unavailable'}',
          );
        }
        if (!isSuccess(status)) {
          throw FatalFetchException(
            '${source.displayName} ${isCatalog ? 'catalog' : 'story'} request failed (HTTP $status)',
          );
        }
        final mediaType = mediaTypeOf(connection);
        if (!htmlMediaTypes.contains(mediaType)) {
          throw FatalFetchException(
            '${source.displayName} returned unexpected page type: ${mediaType ?? 'unknown'}',
          );
        }
        final bytes = await readBounded(
          connection,
          limit: maxHtmlBytes,
          checkActive: checkActive,
          tooLarge: () => FatalFetchException(
            '${isCatalog ? 'Catalog' : 'Story'} document exceeds 4 MiB limit',
          ),
        );
        return (
          html: decodeBody(connection, bytes),
          finalUrl: current.toString(),
        );
      } finally {
        onConnection?.call(null);
        connection.disconnect();
      }
    }
  }
}
