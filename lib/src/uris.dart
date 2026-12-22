final _illegalCharacters = RegExp(r'[\x00-\x20"<>\\^`{|}\x7F]|%(?![0-9A-Fa-f]{2})');
final _rawPath = RegExp(r'^(?:[A-Za-z][A-Za-z0-9+.-]*:)?(?://[^/?#]*)?([^?#]*)');

/// Parses [value], rejecting text that [Uri.parse] would silently repair.
Uri parseStrictUri(String value) {
  if (_illegalCharacters.hasMatch(value)) {
    throw FormatException('URL contains illegal characters.', value);
  }
  return Uri.parse(value);
}

/// The path exactly as written. [Uri.path] has already removed dot segments,
/// which would hide an attempted traversal.
String rawUriPath(String value) => _rawPath.firstMatch(value)![1]!;
