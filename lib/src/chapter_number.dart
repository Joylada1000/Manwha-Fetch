/// Exact decimal chapter number. Doubles would merge or reorder large and
/// fractional chapter numbers.
class ChapterNumber implements Comparable<ChapterNumber> {
  const ChapterNumber._(this._unscaled, this._scale);

  static final _pattern = RegExp(r'^([+-]?)(\d*)(?:\.(\d*))?(?:[eE]([+-]?\d{1,9}))?$');
  static const _maxScale = 10000;

  final BigInt _unscaled;
  final int _scale;

  static ChapterNumber? tryParse(String? value) {
    final match = value == null ? null : _pattern.firstMatch(value);
    if (match == null) return null;
    final fraction = match[3] ?? '';
    final digits = '${match[2]}$fraction';
    if (digits.isEmpty) return null;
    final scale = fraction.length - int.parse(match[4] ?? '0');
    if (scale.abs() > _maxScale) return null;
    final magnitude = BigInt.parse(digits);
    return ChapterNumber._(match[1] == '-' ? -magnitude : magnitude, scale);
  }

  bool get isNegative => _unscaled.isNegative;

  ChapterNumber stripTrailingZeros() {
    if (_unscaled == BigInt.zero) return ChapterNumber._(BigInt.zero, 0);
    var unscaled = _unscaled;
    var scale = _scale;
    final ten = BigInt.from(10);
    while (unscaled.remainder(ten) == BigInt.zero) {
      unscaled = unscaled ~/ ten;
      scale--;
    }
    return ChapterNumber._(unscaled, scale);
  }

  String toPlainString() {
    if (_scale <= 0) return (_unscaled * BigInt.from(10).pow(-_scale)).toString();
    final digits = _unscaled.abs().toString().padLeft(_scale + 1, '0');
    final point = digits.length - _scale;
    return '${isNegative ? '-' : ''}${digits.substring(0, point)}.${digits.substring(point)}';
  }

  @override
  int compareTo(ChapterNumber other) {
    final scale = _scale > other._scale ? _scale : other._scale;
    BigInt align(ChapterNumber n) => n._unscaled * BigInt.from(10).pow(scale - n._scale);
    return align(this).compareTo(align(other));
  }

  @override
  bool operator ==(Object other) => other is ChapterNumber && compareTo(other) == 0;

  @override
  int get hashCode => stripTrailingZeros().toPlainString().hashCode;

  @override
  String toString() => toPlainString();
}
