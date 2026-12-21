import 'failures.dart';
import 'uris.dart';

/// Restricts one MangaDex chapter to its API-provided node and `data/{hash}` path.
class MangaDexNodeScope {
  MangaDexNodeScope._(this._base, String chapterHash)
    : _pagePrefix = '${_base.path.replaceFirst(RegExp(r'/+$'), '')}/data/$chapterHash/';

  factory MangaDexNodeScope.fromApi(String baseUrl, String hash) {
    _requireSafeSegment(hash, 'chapter hash');
    final uri = _parse(baseUrl);
    require(uri.isScheme('https') && uri.userInfo.isEmpty, 'MangaDex node must use HTTPS without credentials.');
    require(!uri.hasQuery && !uri.hasFragment, 'MangaDex node URL cannot have query or fragment.');
    require(
      ['mangadex.network', 'mangadex.org'].any((it) => uri.host == it || uri.host.endsWith('.$it')),
      'MangaDex node host is not allowed.',
    );
    require(uri.port >= 1 && uri.port <= 65535, 'MangaDex node port is invalid.');
    final rawPath = rawUriPath(baseUrl);
    require(!rawPath.split('/').any((it) => it == '.' || it == '..'), 'MangaDex node path contains traversal.');
    require(!_encodedSeparator.hasMatch(rawPath), 'MangaDex node path contains encoded separator.');
    require(!_encodedDot.hasMatch(rawPath), 'MangaDex node path contains encoded traversal.');
    return MangaDexNodeScope._(uri, hash);
  }

  static final _safeSegment = RegExp(r'^[A-Za-z0-9._-]+$');
  static final _encodedSeparator = RegExp('%(2f|5c)', caseSensitive: false);
  static final _encodedDot = RegExp('%2e', caseSensitive: false);

  final Uri _base;
  final String _pagePrefix;

  String pageUrl(String filename) {
    _requireSafeSegment(filename, 'page filename');
    return validatePageUrl(_base.replace(path: '$_pagePrefix$filename').toString()).toString();
  }

  Uri validatePageUrl(String value) {
    final uri = _parse(value);
    require(uri.isScheme('https') && uri.userInfo.isEmpty, 'MangaDex node URL must use HTTPS without credentials.');
    require(!uri.hasQuery && !uri.hasFragment, 'MangaDex node URL cannot have query or fragment.');
    require(uri.host == _base.host && uri.port == _base.port, 'MangaDex page URL changed node origin.');
    require(
      rawUriPath(value) == uri.path && uri.path.startsWith(_pagePrefix),
      'MangaDex page URL escaped chapter data scope.',
    );
    _requireSafeSegment(uri.path.substring(_pagePrefix.length), 'page filename');
    return uri;
  }

  static Uri _parse(String value) {
    try {
      return parseStrictUri(value);
    } on FormatException {
      throw ArgumentError('Invalid MangaDex node URL.');
    }
  }

  static void _requireSafeSegment(String value, String name) =>
      require(value != '.' && value != '..' && _safeSegment.hasMatch(value), 'Unsafe MangaDex $name.');
}

/// The node rejected or lost a page; a fresh image manifest may fix it.
class MangaDexManifestRefreshRequired extends IoFailure {
  const MangaDexManifestRefreshRequired(super.message, [super.cause]);
}
