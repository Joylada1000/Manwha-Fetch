import 'failures.dart';
import 'uris.dart';

enum MangaSource {
  upManga('Up-Manga', 'up-manga.com'),
  goManga('Go-Manga', 'go-manga.com', aliases: ['go-mangax.com']),
  godDoujin('God-Doujin', 'god-doujin.com'),
  whyToon('WhyToon', 'whytoon.com'),
  mangaDex('MangaDex', 'mangadex.org'),
  comix('Comix', 'comix.to');

  const MangaSource(this.displayName, this._host, {List<String> aliases = const []}) : _aliases = aliases;

  final String displayName;
  final String _host;
  final List<String> _aliases;

  bool acceptsDocumentHost(String host) => _accepts(host, _host) || _aliases.any((allowed) => _accepts(host, allowed));

  static bool _accepts(String host, String allowed) => host == allowed || host.endsWith('.$allowed');
}

/// URL allowlist scoped by source and purpose; extracted URLs and redirects never widen source trust.
abstract final class MangaUrlPolicy {
  static MangaSource sourceForStory(String value) => sourceForDocument(_validateCommon(value));

  static MangaSource sourceForDocument(Uri uri) {
    final host = uri.host.toLowerCase();
    for (final source in MangaSource.values) {
      if (source.acceptsDocumentHost(host)) return source;
    }
    throw const PermanentBatchFailure('Story host is not a supported manga source.');
  }

  static MangaSource? sourceForDocumentOrNull(String value) {
    try {
      return sourceForStory(value);
    } on PermanentBatchFailure {
      return null;
    }
  }

  static Uri validateDocument(MangaSource source, String value) {
    final uri = _validateCommon(value);
    _ensure(
      source.acceptsDocumentHost(uri.host),
      '${source.displayName} redirected outside its allowed document hosts.',
    );
    return uri;
  }

  static Uri validateAnyDocument(String value) {
    final uri = _validateCommon(value);
    sourceForDocument(uri);
    return uri;
  }

  static Uri validateImage(MangaSource source, String value) {
    final uri = _validateCommon(value);
    final accepted = switch (source) {
      MangaSource.upManga || MangaSource.goManga => source.acceptsDocumentHost(uri.host),
      MangaSource.godDoujin => MangaSource._accepts(uri.host, 'webtoon168.com'),
      MangaSource.whyToon => uri.host == 'gd.whytoon.com' || uri.host == 'storage.whytoon.com',
      MangaSource.mangaDex || MangaSource.comix => false,
    };
    _ensure(accepted, 'Image host is not allowed for ${source.displayName}.');
    return uri;
  }

  static Uri validateAnyImage(String value) {
    final uri = _validateCommon(value);
    _ensure(
      MangaSource.upManga.acceptsDocumentHost(uri.host) ||
          MangaSource.goManga.acceptsDocumentHost(uri.host) ||
          uri.host == 'gd.whytoon.com' ||
          uri.host == 'storage.whytoon.com',
      'Image host is not allowed for a supported source.',
    );
    return uri;
  }

  static Uri resolveDocument(MangaSource source, Uri base, String reference) =>
      validateDocument(source, base.resolveUri(_parse(reference)).toString());

  static Uri resolveImage(MangaSource source, Uri base, String reference) =>
      validateImage(source, base.resolveUri(_parse(reference)).toString());

  static Uri _validateCommon(String value) {
    final uri = _parse(value);
    _ensure(uri.host.isNotEmpty, 'URL must have a valid host.');
    _ensure(uri.isScheme('https'), 'Only HTTPS URLs are allowed.');
    _ensure(uri.userInfo.isEmpty, 'URL credentials are not allowed.');
    _ensure(uri.port == 443, 'Only the default HTTPS port is allowed.');
    return uri;
  }

  static void _ensure(bool condition, String message) {
    if (!condition) throw PermanentBatchFailure(message);
  }

  static Uri _parse(String value) {
    try {
      return parseStrictUri(value);
    } on FormatException {
      throw const PermanentBatchFailure('Invalid manga URL.');
    }
  }
}
