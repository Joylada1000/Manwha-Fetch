import 'dart:convert';

import 'chapter_number.dart';
import 'failures.dart';
import 'http_transport.dart';
import 'manga_dex_rate_limits.dart';
import 'uris.dart';

const mangaDexUserAgent = 'Panelist/0.2.2 (Android)';
final uuidPattern = RegExp(r'^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$');

typedef _FeedPage = ({List<String> ids, List<MangaDexRelease> releases, int count, int? total});

typedef MangaDexRelease = ({
  String id,
  String title,
  ChapterNumber? chapter,
  List<String> groups,
  String language,
  String? readableAt,
  String? updatedAt,
});

typedef MangaDexCatalogResult = ({String title, String? coverUrl, String description, List<MangaDexRelease> releases});

/// One search or popularity hit.
typedef MangaDexSummary = ({String id, String title, String? coverUrl, String description});

/// One page of search or popularity results.
typedef MangaDexSearchPage = ({
  List<MangaDexSummary> results,
  int offset,
  int limit,
  int? total,
  int nextOffset,
  bool hasMore,
});

class MangaDexCatalogException extends IoFailure {
  const MangaDexCatalogException(super.message, [super.cause]) : retryable = false;
  const MangaDexCatalogException.retryable(super.message, [super.cause]) : retryable = true;

  /// Whether retrying the same request later may succeed.
  final bool retryable;
}

/// Public MangaDex catalog. Transport is pinned to api.mangadex.org and never follows redirects.
class MangaDexCatalog {
  MangaDexCatalog({
    this._openConnection = openIoConnection,
    DateTime Function()? now,
    MangaDexRateLimits? rateLimits,
    this.retryDelay = _defaultRetryDelay,
  }) : _now = now ?? DateTime.now,
       _rateLimits = rateLimits ?? mangaDexSharedRateLimits;

  static const _pageLimit = 100;
  static const _searchLimit = 30;
  static const _maxFeedPages = 500;
  static const _feedAttempts = 3;
  static const _retryBase = Duration(milliseconds: 300);
  static const _maxResponseBytes = 2 * 1024 * 1024;
  static final _titlePath = RegExp(r'^/title/([0-9a-fA-F-]{36})(?:/.*)?$');

  final OpenConnection _openConnection;
  final DateTime Function() _now;
  final MangaDexRateLimits _rateLimits;
  final Future<void> Function(Duration) retryDelay;

  static Future<void> _defaultRetryDelay(Duration delay) => Future<void>.delayed(delay);

  Future<MangaDexCatalogResult> fetch(
    String storyUrl, {
    String language = 'en',
    void Function() checkActive = _alwaysActive,
    void Function(HttpConnection?)? onConnection,
  }) async {
    final mangaId = _parseMangaId(storyUrl);
    final metadata = await _getJson('/manga/$mangaId?includes%5B%5D=cover_art', checkActive, onConnection);
    final manga = metadata['data'];
    if (metadata['result'] != 'ok' || manga is! Map) {
      throw const MangaDexCatalogException('MangaDex returned invalid manga metadata.');
    }
    if (manga['attributes'] is! Map) throw const MangaDexCatalogException('MangaDex manga metadata is incomplete.');
    final summary = _summary(mangaId, manga);
    if (summary == null) throw const MangaDexCatalogException('MangaDex manga has no title.');

    final releases = <MangaDexRelease>[];
    final seen = <String>{};
    var offset = 0;
    var pages = 0;
    int? declaredTotal;
    while (true) {
      checkActive();
      final page = await _feedPage(mangaId, offset, language, seen, declaredTotal, checkActive, onConnection);
      declaredTotal = page.total ?? declaredTotal;
      if (page.count == 0) break;
      seen.addAll(page.ids);
      releases.addAll(page.releases);
      offset += page.count;
      pages++;
      if (declaredTotal != null && offset >= declaredTotal) break;
      if (pages >= _maxFeedPages) {
        throw const MangaDexCatalogException('MangaDex chapter feed is incomplete (page limit reached).');
      }
    }
    if (declaredTotal != null && offset < declaredTotal) {
      throw MangaDexCatalogException('MangaDex chapter feed is incomplete ($offset of $declaredTotal chapters).');
    }
    return (
      title: summary.title,
      coverUrl: summary.coverUrl,
      description: summary.description,
      releases: _selectLatest(releases),
    );
  }

  Future<_FeedPage> _feedPage(
    String mangaId,
    int offset,
    String language,
    Set<String> seen,
    int? knownTotal,
    void Function() checkActive,
    void Function(HttpConnection?)? onConnection,
  ) async {
    final path = _feedPath(mangaId, offset, language);
    for (var attempt = 1; ; attempt++) {
      checkActive();
      try {
        final page = await _getJson(path, checkActive, onConnection);
        return _parseFeedPage(page, seen, offset, knownTotal, language);
      } catch (failure) {
        if (attempt >= _feedAttempts || !_isTransient(failure)) rethrow;
        await retryDelay(_retryBase * attempt);
      }
    }
  }

  _FeedPage _parseFeedPage(
    Map<String, Object?> page,
    Set<String> seen,
    int offset,
    int? knownTotal,
    String language,
  ) {
    if (page['result'] != 'ok') {
      throw const MangaDexCatalogException.retryable('MangaDex chapter feed returned an error.');
    }
    final data = page['data'];
    if (data is! List) throw const MangaDexCatalogException.retryable('MangaDex chapter feed is malformed.');
    final rawTotal = page['total'];
    final total = rawTotal is int && rawTotal >= 0 ? rawTotal : knownTotal;
    if (data.isEmpty) {
      if (total != null && offset < total) {
        throw MangaDexCatalogException.retryable(
          'MangaDex chapter feed is incomplete (missing page at offset $offset).',
        );
      }
      return (ids: const <String>[], releases: const [], count: 0, total: total);
    }
    final pageIds = <String>{};
    final ids = <String>[];
    final releases = <MangaDexRelease>[];
    for (final item in data) {
      final id = item is Map && item['id'] is String ? item['id'] as String : null;
      if (id == null || !pageIds.add(id) || seen.contains(id)) continue;
      ids.add(id);
      final release = _parseRelease(item, language);
      if (release != null) releases.add(release);
    }
    if (pageIds.isEmpty) throw const MangaDexCatalogException.retryable('MangaDex chapter feed is malformed.');
    if (ids.isEmpty) throw const MangaDexCatalogException.retryable('MangaDex chapter feed repeated a page.');
    return (ids: ids, releases: releases, count: data.length, total: total);
  }

  static bool _isTransient(Object failure) => switch (failure) {
    MangaDexCatalogException(:final retryable) => retryable,
    IoFailure() => true,
    _ => false,
  };

  /// MangaDex titles in [language]: the most followed, or the best matches for [query].
  /// MangaDex matches [query] against primary and alternative titles (including
  /// Japanese and English), and popularity ordering keeps canonical entries above
  /// fan works/anthologies with similar names.
  Future<MangaDexSearchPage> search(String query, {String language = 'en', int offset = 0}) async {
    final title = query.trim();
    final start = offset < 0 ? 0 : offset;
    final page = await _getJson(
      '/manga?limit=$_searchLimit&offset=$start&includes%5B%5D=cover_art'
      '&availableTranslatedLanguage%5B%5D=${Uri.encodeQueryComponent(language)}'
      '&hasAvailableChapters=true&contentRating%5B%5D=safe&contentRating%5B%5D=suggestive'
      '&order%5BfollowedCount%5D=desc'
      '${title.isEmpty ? '' : '&title=${Uri.encodeQueryComponent(title)}'}',
      _alwaysActive,
      null,
    );
    final data = page['data'];
    if (page['result'] != 'ok' || data is! List) {
      throw const MangaDexCatalogException('MangaDex search results are malformed.');
    }
    final results = <MangaDexSummary>[];
    final seen = <String>{};
    for (final item in data) {
      if (item is! Map || item['id'] is! String) continue;
      final id = item['id'] as String;
      if (!uuidPattern.hasMatch(id) || !seen.add(id)) continue;
      final summary = _summary(id, item);
      if (summary != null) results.add(summary);
    }
    final count = data.length;
    final nextOffset = start + count;
    final rawTotal = page['total'];
    final total = rawTotal is int && rawTotal >= 0 ? rawTotal : null;
    final hasMore = count > 0 && (total != null ? nextOffset < total : count >= _searchLimit);
    return (results: results, offset: start, limit: _searchLimit, total: total, nextOffset: nextOffset, hasMore: hasMore);
  }

  static MangaDexSummary? _summary(String id, Map<Object?, Object?> manga) {
    final attributes = manga['attributes'];
    if (attributes is! Map) return null;
    final title = _title(attributes);
    if (title == null) return null;
    String? localized(Object? map) => map is Map ? [map['en'], ...map.values].map(_text).nonNulls.firstOrNull : null;
    String? cover;
    final relationships = manga['relationships'];
    if (relationships is List) {
      for (final relation in relationships) {
        if (relation is Map && relation['type'] == 'cover_art' && relation['attributes'] is Map) {
          final file = _text((relation['attributes'] as Map)['fileName']);
          if (file != null && !file.contains('/')) cover = 'https://uploads.mangadex.org/covers/$id/$file.512.jpg';
        }
      }
    }
    return (id: id, title: title, coverUrl: cover, description: localized(attributes['description']) ?? '');
  }

  /// Prefers the English primary title, then an English alternative title, then
  /// any primary/alternative translation MangaDex provides.
  static String? _title(Map<Object?, Object?> attributes) {
    final primary = attributes['title'];
    if (primary is Map) {
      final english = _text(primary['en']);
      if (english != null) return english;
    }
    final alternatives = attributes['altTitles'];
    if (alternatives is List) {
      for (final entry in alternatives) {
        if (entry is Map) {
          final english = _text(entry['en']);
          if (english != null) return english;
        }
      }
    }
    if (primary is Map) {
      for (final value in primary.values) {
        final text = _text(value);
        if (text != null) return text;
      }
    }
    if (alternatives is List) {
      for (final entry in alternatives) {
        if (entry is Map) {
          for (final value in entry.values) {
            final text = _text(value);
            if (text != null) return text;
          }
        }
      }
    }
    return null;
  }

  Future<Map<String, Object?>> _getJson(
    String path,
    void Function() checkActive,
    void Function(HttpConnection?)? onConnection,
  ) async {
    await _rateLimits.awaitApi(checkActive);
    final connection = _openConnection(Uri.parse('https://api.mangadex.org$path'));
    onConnection?.call(connection);
    try {
      final status = await connection.send(
        headers: const {'Accept': 'application/json', 'User-Agent': mangaDexUserAgent},
      );
      if (status == 429) {
        final retryAt = connection.header('x-ratelimit-retry-after');
        if (retryAt != null) {
          _rateLimits.extendFromRateLimitHeader(retryAt);
        } else {
          _rateLimits.extendFromDelayHeader(connection.header('retry-after'));
        }
        throw const MangaDexCatalogException('MangaDex rate limited the API request (HTTP 429).');
      }
      if (!isSuccess(status)) {
        final message = 'MangaDex API request failed (HTTP $status).';
        if (status == 408 || status == 425 || status >= 500) {
          throw MangaDexCatalogException.retryable(message);
        }
        throw MangaDexCatalogException(message);
      }
      final bytes = await readBounded(
        connection,
        limit: _maxResponseBytes,
        checkActive: checkActive,
        tooLarge: () => const MangaDexCatalogException('MangaDex response exceeded size limit.'),
      );
      return decodeJsonObject(bytes) ??
          (throw const MangaDexCatalogException.retryable('MangaDex returned malformed JSON.'));
    } finally {
      onConnection?.call(null);
      connection.disconnect();
    }
  }

  MangaDexRelease? _parseRelease(Object? item, String language) {
    if (item is! Map || item['result'] == 'error') return null;
    final id = item['id'];
    final attributes = item['attributes'];
    if (id is! String || !uuidPattern.hasMatch(id) || attributes is! Map) return null;
    final pages = attributes['pages'];
    if (pages is! int || pages <= 0) return null;
    if (attributes['isUnavailable'] == true || _text(attributes['externalUrl']) != null) return null;
    if (_isFuture(attributes['publishAt']) || _isFuture(attributes['readableAt'])) return null;
    if (attributes['translatedLanguage'] != language) return null;
    final rawChapter = _text(attributes['chapter']);
    final relationships = item['relationships'];
    final groups = <String>{
      if (relationships is List)
        for (final relation in relationships)
          if (relation is Map && relation['type'] == 'scanlation_group')
            ?(_text(relation['attributes'] is Map ? relation['attributes']['name'] : null) ?? _text(relation['id'])),
    };
    return (
      id: id,
      title: _text(attributes['title']) ?? (rawChapter == null ? 'Special chapter' : 'Chapter $rawChapter'),
      chapter: ChapterNumber.tryParse(rawChapter),
      groups: groups.toList(),
      language: language,
      readableAt: _text(attributes['readableAt']),
      updatedAt: _text(attributes['updatedAt']),
    );
  }

  /// Keeps the newest release of each numbered chapter, and every special chapter.
  static List<MangaDexRelease> _selectLatest(List<MangaDexRelease> releases) {
    final numeric = <ChapterNumber, MangaDexRelease>{};
    final special = <String, MangaDexRelease>{};
    for (final release in releases) {
      final number = release.chapter;
      if (number == null) {
        special.putIfAbsent(release.id, () => release);
      } else {
        numeric.update(number, (kept) => _compareAge(release, kept) > 0 ? release : kept, ifAbsent: () => release);
      }
    }
    int byNumber(MangaDexRelease a, MangaDexRelease b) => a.chapter!.compareTo(b.chapter!);
    int byId(MangaDexRelease a, MangaDexRelease b) => a.id.compareTo(b.id);
    return [...numeric.values.toList()..sort(byNumber), ...special.values.toList()..sort(byId)];
  }

  static int _compareAge(MangaDexRelease a, MangaDexRelease b) {
    final readable = _instant(a.readableAt).compareTo(_instant(b.readableAt));
    if (readable != 0) return readable;
    final updated = _instant(a.updatedAt).compareTo(_instant(b.updatedAt));
    return updated != 0 ? updated : a.id.compareTo(b.id);
  }

  static DateTime _instant(String? value) =>
      (value == null ? null : DateTime.tryParse(value)) ?? DateTime.fromMillisecondsSinceEpoch(-1 << 52);

  bool _isFuture(Object? value) {
    final text = _text(value);
    if (text == null) return false;
    final instant = DateTime.tryParse(text);
    return instant == null || instant.isAfter(_now());
  }

  static String _feedPath(String id, int offset, String language) =>
      '/manga/$id/feed?limit=$_pageLimit&offset=$offset'
      '&translatedLanguage%5B%5D=${Uri.encodeQueryComponent(language)}'
      '&includes%5B%5D=scanlation_group'
      '&contentRating%5B%5D=safe&contentRating%5B%5D=suggestive&contentRating%5B%5D=erotica'
      // Never send includeEmptyPages=0 or includeExternalUrl=0 here. MangaDex
      // treats those flags as inclusion filters, returning only empty/external
      // chapters and hiding normal readable ones. Empty pages and external URLs
      // are rejected per chapter after parsing instead.
      '&includeFutureUpdates=0&includeFuturePublishAt=0&includeUnavailable=0'
      '&order%5Bchapter%5D=desc';

  static String _parseMangaId(String value) {
    final Uri url;
    try {
      url = parseStrictUri(value);
    } on FormatException catch (failure) {
      throw MangaDexCatalogException('Enter a valid MangaDex title URL.', failure);
    }
    if (!url.isScheme('https') ||
        !const {'mangadex.org', 'www.mangadex.org'}.contains(url.host) ||
        url.userInfo.isNotEmpty ||
        url.port != 443) {
      throw const MangaDexCatalogException('Story must use a MangaDex HTTPS title URL.');
    }
    final id = _titlePath.firstMatch(url.path)?[1];
    if (id == null) throw const MangaDexCatalogException('Story must use a MangaDex title URL.');
    if (!uuidPattern.hasMatch(id)) throw const MangaDexCatalogException('MangaDex title ID is invalid.');
    return id.toLowerCase();
  }
}

void _alwaysActive() {}

String? _text(Object? value) => value is String && value.trim().isNotEmpty && value != 'null' ? value : null;

Map<String, Object?>? decodeJsonObject(List<int> bytes) {
  try {
    final value = jsonDecode(utf8.decode(bytes, allowMalformed: true));
    return value is Map<String, Object?> ? value : null;
  } on FormatException {
    return null;
  }
}
