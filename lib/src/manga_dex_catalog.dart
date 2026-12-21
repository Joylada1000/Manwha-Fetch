import 'dart:convert';

import 'chapter_number.dart';
import 'failures.dart';
import 'http_transport.dart';
import 'manga_dex_rate_limits.dart';
import 'uris.dart';

const mangaDexUserAgent = 'Panelist/0.2.0 (Android)';
final uuidPattern = RegExp(r'^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$');

typedef MangaDexRelease = ({
  String id,
  String title,
  ChapterNumber? chapter,
  List<String> groups,
  String? readableAt,
  String? updatedAt,
});

typedef MangaDexCatalogResult = ({String title, String? coverUrl, String description, List<MangaDexRelease> releases});

/// One search or popularity hit.
typedef MangaDexSummary = ({String id, String title, String? coverUrl, String description});

class MangaDexCatalogException extends IoFailure {
  const MangaDexCatalogException(super.message, [super.cause]);
}

/// Public English-only catalog. Transport is pinned to api.mangadex.org and never follows redirects.
class MangaDexCatalog {
  MangaDexCatalog({this._openConnection = openIoConnection, DateTime Function()? now, MangaDexRateLimits? rateLimits})
    : _now = now ?? DateTime.now,
      _rateLimits = rateLimits ?? mangaDexSharedRateLimits;

  static const _pageLimit = 100;
  static const _maxResponseBytes = 2 * 1024 * 1024;
  static final _titlePath = RegExp(r'^/title/([0-9a-fA-F-]{36})(?:/.*)?$');

  final OpenConnection _openConnection;
  final DateTime Function() _now;
  final MangaDexRateLimits _rateLimits;

  Future<MangaDexCatalogResult> fetch(
    String storyUrl, {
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
    var offset = 0;
    while (true) {
      checkActive();
      final page = await _getJson(_feedPath(mangaId, offset), checkActive, onConnection);
      final data = page['data'];
      if (data is! List) throw const MangaDexCatalogException('MangaDex chapter feed is malformed.');
      releases.addAll(data.map(_parseRelease).nonNulls);
      offset += data.length;
      final total = page['total'];
      if (data.isEmpty || offset >= (total is int ? total : offset)) break;
    }
    return (
      title: summary.title,
      coverUrl: summary.coverUrl,
      description: summary.description,
      releases: _selectLatest(releases),
    );
  }

  /// Titles with English chapters: the most followed, or the best matches for [query].
  Future<List<MangaDexSummary>> search(String query) async {
    final title = query.trim();
    final page = await _getJson(
      '/manga?limit=30&includes%5B%5D=cover_art&availableTranslatedLanguage%5B%5D=en&hasAvailableChapters=true'
      '&contentRating%5B%5D=safe&contentRating%5B%5D=suggestive'
      '${title.isEmpty ? '&order%5BfollowedCount%5D=desc' : '&title=${Uri.encodeQueryComponent(title)}'}',
      _alwaysActive,
      null,
    );
    final data = page['data'];
    if (data is! List) throw const MangaDexCatalogException('MangaDex search results are malformed.');
    return [
      for (final item in data)
        if (item is Map && item['id'] is String && uuidPattern.hasMatch(item['id'] as String))
          ?_summary(item['id'] as String, item),
    ];
  }

  static MangaDexSummary? _summary(String id, Map<Object?, Object?> manga) {
    final attributes = manga['attributes'];
    if (attributes is! Map) return null;
    String? localized(Object? map) => map is Map ? [map['en'], ...map.values].map(_text).nonNulls.firstOrNull : null;
    final title = localized(attributes['title']);
    if (title == null) return null;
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
      if (!isSuccess(status)) throw MangaDexCatalogException('MangaDex API request failed (HTTP $status).');
      final bytes = await readBounded(
        connection,
        limit: _maxResponseBytes,
        checkActive: checkActive,
        tooLarge: () => const MangaDexCatalogException('MangaDex response exceeded size limit.'),
      );
      return decodeJsonObject(bytes) ?? (throw const MangaDexCatalogException('MangaDex returned malformed JSON.'));
    } finally {
      onConnection?.call(null);
      connection.disconnect();
    }
  }

  MangaDexRelease? _parseRelease(Object? item) {
    if (item is! Map || item['result'] == 'error') return null;
    final id = item['id'];
    final attributes = item['attributes'];
    if (id is! String || !uuidPattern.hasMatch(id) || attributes is! Map) return null;
    final pages = attributes['pages'];
    if (pages is! int || pages <= 0) return null;
    if (attributes['isUnavailable'] == true || _text(attributes['externalUrl']) != null) return null;
    if (_isFuture(attributes['publishAt']) || _isFuture(attributes['readableAt'])) return null;
    if (attributes['translatedLanguage'] != 'en') return null;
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

  static String _feedPath(String id, int offset) =>
      '/manga/$id/feed?limit=$_pageLimit&offset=$offset'
      '&translatedLanguage%5B%5D=en'
      '&includes%5B%5D=scanlation_group'
      '&contentRating%5B%5D=safe&contentRating%5B%5D=suggestive&contentRating%5B%5D=erotica'
      '&includeEmptyPages=0&includeExternalUrl=0&includeFutureUpdates=0'
      '&includeFuturePublishAt=0&includeUnavailable=0'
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
