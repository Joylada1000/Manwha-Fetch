import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

typedef DecodePageImage = Future<ui.Image> Function(String path, int width, int height);
typedef PageDecodeSize = ({int width, int height});

const int mib = 1024 * 1024;
const int defaultPageWindowBudgetBytes = 128 * mib;

/// Device-tiered budget for decoded reader pages.
int pageWindowBudgetFor({
  required bool lowRamDevice,
  required int totalMemoryBytes,
  required int memoryClassMb,
}) {
  if (lowRamDevice) return 48 * mib;
  if (totalMemoryBytes > 0) {
    return totalMemoryBytes <= 4 * 1024 * mib ? 96 * mib : 128 * mib;
  }
  if (memoryClassMb > 0 && memoryClassMb <= 128) return 48 * mib;
  if (memoryClassMb > 0 && memoryClassMb <= 256) return 96 * mib;
  return defaultPageWindowBudgetBytes;
}

/// Decodes a raster file once, downsampled to keep it inside the [width]x[height]
/// box the page will be displayed at.
Future<ui.Image> decodePageAtSize(String path, int width, int height) async {
  final safeWidth = width > 0 ? width : 1;
  final safeHeight = height > 0 ? height : 1;
  final bytes = await File(path).readAsBytes();
  final codec = await ui.instantiateImageCodec(bytes, targetWidth: safeWidth, targetHeight: safeHeight);
  try {
    final frame = await codec.getNextFrame();
    return frame.image;
  } finally {
    codec.dispose();
  }
}

/// Keeps a bounded, prioritized window of decoded pages around the reader.
///
/// The current page is decoded first, then pages ahead in the reading
/// direction, then a small look-behind. Completed images stay in an LRU-style
/// ring inside [maxBytes]; when the budget is exceeded the page farthest from
/// the current one is evicted first. Evicted pages are not retried for the
/// same position (avoiding decode/evict churn) until the reader moves.
///
/// A page that fails to decode is recorded once and left to the file fallback.
class PageWindowDecoder extends ChangeNotifier {
  PageWindowDecoder({
    required List<String> paths,
    required List<PageDecodeSize> sizes,
    this.maxBytes = defaultPageWindowBudgetBytes,
    this.workers = 2,
    DecodePageImage? decode,
    this.lookAhead = 4,
    this.lookBehind = 1,
  }) : paths = List.unmodifiable(paths),
       sizes = List.unmodifiable(sizes),
       decode = decode ?? decodePageAtSize,
       assert(workers > 0) {
    _count = math.min(this.paths.length, this.sizes.length);
  }

  final List<String> paths;
  final List<PageDecodeSize> sizes;
  final DecodePageImage decode;
  final int maxBytes;
  final int workers;
  final int lookAhead;
  final int lookBehind;

  late final int _count;
  final _images = <int, ui.Image>{};
  final _imageBytes = <int, int>{};
  final _failed = <int>{};
  final _inFlight = <int>{};
  final _skipped = <int>{};
  final _waiters = <int, List<Completer<void>>>{};
  var _bytes = 0;
  var _current = 0;
  var _forward = true;
  var _activeWorkers = 0;
  var _started = false;
  var _disposed = false;

  int get pageCount => _count;
  int get current => _current;
  int get bytes => _bytes;
  int get failedCount => _failed.length;
  bool get isDisposed => _disposed;
  bool get isStarted => _started;

  ui.Image? imageAt(int index) => _images[index];
  bool isDecoded(int index) => _images.containsKey(index);
  bool isFailed(int index) => _failed.contains(index);
  bool isServed(int index) => _images.containsKey(index) || _failed.contains(index);

  /// Number of decoded images currently held. Mainly useful for diagnostics/tests.
  int get imageCount => _images.length;

  /// Starts decoding around [page], prioritizing it and the pages ahead of it.
  void start(int page, {bool forward = true}) {
    if (_disposed || _count == 0) return;
    _started = true;
    _current = page.clamp(0, _count - 1);
    _forward = forward;
    _skipped.clear();
    _kick();
  }

  /// Updates the current page; pending work is re-ranked on the next turn.
  void moveTo(int page, {bool forward = true}) {
    if (_disposed || _count == 0) return;
    final next = page.clamp(0, _count - 1);
    if (next == _current && forward == _forward) return;
    _current = next;
    _forward = forward;
    _skipped.clear();
    _kick();
  }

  /// Drops decoded pages outside the small current window and pauses eager
  /// decoding until the reader moves to another page (memory-pressure trim).
  void trimToCurrent({int ahead = 1, int behind = 0}) {
    if (_disposed || _count == 0) return;
    final keep = <int>{_current};
    final direction = _forward ? 1 : -1;
    for (var distance = 1; distance <= ahead; distance++) {
      final index = _current + direction * distance;
      if (index >= 0 && index < _count) keep.add(index);
    }
    for (var distance = 1; distance <= behind; distance++) {
      final index = _current - direction * distance;
      if (index >= 0 && index < _count) keep.add(index);
    }
    var changed = false;
    for (final index in _images.keys.toList()) {
      if (!keep.contains(index)) {
        _removeImage(index);
        changed = true;
      }
    }
    for (var index = 0; index < _count; index++) {
      if (!keep.contains(index)) _skipped.add(index);
    }
    if (changed) notifyListeners();
  }

  /// Completes once [index] has been decoded, failed, or discarded as stale.
  Future<void> waitForPage(int index) {
    if (_disposed || index < 0 || index >= _count || isServed(index)) return Future.value();
    // Pages outside both the look-ahead/look-behind window and in-flight work
    // are not queued at this position, so waiting for them would never finish.
    if (!_inFlight.contains(index) && !_isWanted(index)) return Future.value();
    final completer = Completer<void>();
    _waiters.putIfAbsent(index, () => []).add(completer);
    return completer.future;
  }

  void _kick() {
    if (_disposed || !_started) return;
    while (_activeWorkers < workers) {
      final next = _nextIndex();
      if (next == null) break;
      _activeWorkers++;
      _inFlight.add(next);
      unawaited(_decodeIndex(next));
    }
  }

  int? _nextIndex() {
    for (final index in _priorityOrder()) {
      if (_images.containsKey(index) || _failed.contains(index) || _inFlight.contains(index)) continue;
      if (index != _current && _skipped.contains(index)) continue;
      return index;
    }
    return null;
  }

  List<int> _priorityOrder() {
    final order = <int>[];
    if (_count == 0) return order;
    order.add(_current);
    final direction = _forward ? 1 : -1;
    for (var distance = 1; distance <= lookAhead; distance++) {
      final index = _current + direction * distance;
      if (index >= 0 && index < _count) order.add(index);
    }
    for (var distance = 1; distance <= lookBehind; distance++) {
      final index = _current - direction * distance;
      if (index >= 0 && index < _count) order.add(index);
    }
    return order;
  }

  bool _isWanted(int index) {
    final delta = (index - _current) * (_forward ? 1 : -1);
    if (delta == 0) return true;
    if (delta > 0) return delta <= lookAhead && !_skipped.contains(index);
    return -delta <= lookBehind && !_skipped.contains(index);
  }

  int _costOf(int index) {
    final size = sizes[index];
    final width = size.width > 0 ? size.width : 1;
    final height = size.height > 0 ? size.height : 1;
    return width * height * 4;
  }

  Future<void> _decodeIndex(int index) async {
    final size = sizes[index];
    final cost = _costOf(index);
    try {
      final image = await decode(paths[index], size.width, size.height);
      if (_disposed) {
        image.dispose();
        return;
      }
      _inFlight.remove(index);
      _activeWorkers--;
      if (!_isWanted(index) || _images.containsKey(index)) {
        image.dispose();
        _completeWaiters(index);
        _kick();
        return;
      }
      _images[index] = image;
      _imageBytes[index] = cost;
      _bytes += cost;
      _evictOverBudget();
      _completeWaiters(index);
      notifyListeners();
      _kick();
    } catch (_) {
      if (_disposed) return;
      _inFlight.remove(index);
      _activeWorkers--;
      final alreadyFailed = _failed.add(index) == false;
      _completeWaiters(index);
      if (!alreadyFailed) notifyListeners();
      _kick();
    }
  }

  void _evictOverBudget() {
    while (_bytes > maxBytes && _images.length > 1) {
      int? victim;
      var worstScore = -1;
      for (final index in _images.keys) {
        if (index == _current) continue;
        final delta = (index - _current) * (_forward ? 1 : -1);
        final distance = delta.abs();
        final score = distance * 4 + (delta < 0 ? 3 : 1);
        if (score > worstScore) {
          worstScore = score;
          victim = index;
        }
      }
      if (victim == null) break;
      _removeImage(victim);
      _skipped.add(victim);
    }
  }

  void _removeImage(int index) {
    final image = _images.remove(index);
    if (image == null) return;
    _bytes -= _imageBytes.remove(index) ?? 0;
    image.dispose();
  }

  void _completeWaiters(int index) {
    final waiters = _waiters.remove(index);
    if (waiters == null) return;
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final image in _images.values) {
      image.dispose();
    }
    _images.clear();
    _imageBytes.clear();
    _bytes = 0;
    _inFlight.clear();
    _skipped.clear();
    final pending = _waiters.values.expand((it) => it).toList();
    _waiters.clear();
    for (final waiter in pending) {
      if (!waiter.isCompleted) waiter.complete();
    }
    super.dispose();
  }
}
