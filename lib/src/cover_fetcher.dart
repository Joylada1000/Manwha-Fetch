import 'dart:typed_data';

import 'failures.dart';
import 'http_transport.dart';
import 'manga_source.dart';

typedef CoverImage = ({Uint8List bytes, String extension});

/// Fetches a story's cover image with the same source-host allowlist as pages.
class CoverFetcher {
  const CoverFetcher([this._openConnection = openIoConnection]);

  static const _userAgent = 'Panelist/0.2.2 (Android)';
  static const maxCoverBytes = 16 * 1024 * 1024;
  static const _maxRedirects = 5;

  final OpenConnection _openConnection;

  Future<CoverImage> fetch({
    required String storyUrl,
    required String coverUrl,
  }) async {
    final source = MangaUrlPolicy.sourceForStory(storyUrl.trim());
    var current = validateCover(source, coverUrl);
    for (var redirects = 0; ; redirects++) {
      final connection = _openConnection(current);
      try {
        final status = await connection.send(
          headers: {
            'Accept': 'image/avif,image/webp,image/apng,image/*,*/*;q=0.8',
            'User-Agent': _userAgent,
            if (source == MangaSource.godDoujin)
              'Referer': 'https://god-doujin.com/',
          },
        );
        if (isRedirect(status)) {
          if (redirects == _maxRedirects) {
            throw const IoFailure('Too many cover redirects');
          }
          final location = connection.header('location');
          if (location == null) {
            throw const IoFailure('Cover redirect has no destination');
          }
          current = _redirect(source, current, location);
          continue;
        }
        if (status == 401 || status == 403) {
          throw IoFailure(
            '${source.displayName} refused cover download (HTTP $status).',
          );
        }
        if (!isSuccess(status)) {
          throw IoFailure('Cover download failed (HTTP $status).');
        }
        final mediaType = mediaTypeOf(connection) ?? '';
        if (!mediaType.startsWith('image/') || mediaType == 'image/') {
          throw const IoFailure('Cover response is not an image.');
        }
        final bytes = await readBounded(
          connection,
          limit: maxCoverBytes,
          checkActive: () {},
          tooLarge: () => const IoFailure('Cover image is too large.'),
        );
        final extension = _rasterExtension(bytes);
        if (extension == null) {
          throw const IoFailure('Cover is not a supported image.');
        }
        return (bytes: bytes, extension: extension);
      } finally {
        connection.disconnect();
      }
    }
  }

  static Uri validateCover(MangaSource source, String value) {
    final trimmed = value.trim();
    if (source != MangaSource.mangaDex) {
      return MangaUrlPolicy.validateImage(source, trimmed);
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host != 'uploads.mangadex.org' ||
        uri.userInfo.isNotEmpty ||
        uri.port != 443) {
      throw const PermanentBatchFailure(
        'Cover host is not allowed for MangaDex.',
      );
    }
    return uri;
  }

  static Uri _redirect(MangaSource source, Uri current, String location) {
    if (source != MangaSource.mangaDex) {
      return MangaUrlPolicy.resolveImage(source, current, location);
    }
    final resolved = current.resolve(location).toString();
    return validateCover(source, resolved);
  }

  static String? _rasterExtension(Uint8List bytes) {
    bool matches(List<int> signature, [int offset = 0]) {
      if (bytes.length < offset + signature.length) return false;
      for (var i = 0; i < signature.length; i++) {
        if (bytes[offset + i] != signature[i]) return false;
      }
      return true;
    }

    if (matches(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) {
      return 'png';
    }
    if (matches(const [0xFF, 0xD8, 0xFF])) return 'jpg';
    if (matches('GIF87a'.codeUnits) || matches('GIF89a'.codeUnits)) {
      return 'gif';
    }
    if (matches('RIFF'.codeUnits) && matches('WEBP'.codeUnits, 8)) {
      return 'webp';
    }
    if (matches('BM'.codeUnits)) return 'bmp';
    return null;
  }
}
