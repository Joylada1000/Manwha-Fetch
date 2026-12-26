import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../library/chapter_pages.dart';

/// The pixel size to decode a page at for its current display box.
///
/// Both dimensions are returned so the decoder can stay within the space the
/// page actually occupies, instead of decoding a full-size bitmap. The ratio
/// is preserved by [ResizeImagePolicy.fit] when the provider is built.
({int width, int height}) pageDecodeSize({
  required double ratio,
  required Size viewport,
  required double density,
  required bool paged,
}) {
  final safeRatio = ratio.isFinite && ratio > 0 ? ratio : fallbackPageRatio;
  final safeDensity = density.isFinite && density > 0 ? density : 1.0;
  final maxWidth = math.max(1.0, viewport.width * safeDensity);
  final maxHeight = math.max(1.0, viewport.height * safeDensity);
  if (!paged) {
    final width = maxWidth;
    final height = width / safeRatio;
    return (width: math.max(1, width.round()), height: math.max(1, height.round()));
  }
  // One-page mode fits the whole page inside the viewport.
  if (maxWidth / maxHeight > safeRatio) {
    final height = maxHeight;
    return (width: math.max(1, (height * safeRatio).round()), height: math.max(1, height.round()));
  }
  final width = maxWidth;
  return (width: math.max(1, width.round()), height: math.max(1, (width / safeRatio).round()));
}

/// Never decode larger than the source page itself, so low-resolution scans
/// are not upscaled into a bigger bitmap.
({int width, int height}) clampPageDecodeSize(
  ({int width, int height}) target, {
  required int sourceWidth,
  required int sourceHeight,
}) {
  final width = target.width > 0 ? target.width : 1;
  final height = target.height > 0 ? target.height : 1;
  if (sourceWidth <= 0 || sourceHeight <= 0) return (width: width, height: height);
  final scale = math.min(1.0, math.min(width / sourceWidth, height / sourceHeight));
  if (scale >= 1.0) return (width: sourceWidth, height: sourceHeight);
  return (
    width: math.max(1, (sourceWidth * scale).round()),
    height: math.max(1, (sourceHeight * scale).round()),
  );
}

class PageImageRequest {
  const PageImageRequest({required this.path, required this.width, required this.height});

  final String path;
  final int width;
  final int height;

  /// Approximate decoded size at 4 bytes per pixel.
  int get bytes => width * height * 4;

  @override
  bool operator ==(Object other) =>
      other is PageImageRequest && other.path == path && other.width == width && other.height == height;

  @override
  int get hashCode => Object.hash(path, width, height);
}

/// Keeps decoded page images for the pages around the reader position and
/// evicts older pages from Flutter's image cache so large chapters stay bounded.
class ReaderPageImageCache {
  ReaderPageImageCache({this.maxBytes = 32 * 1024 * 1024, this.imageCache});

  final int maxBytes;
  final ImageCache? imageCache;

  ImageCache get _cache => imageCache ?? PaintingBinding.instance.imageCache;

  var _requests = const <PageImageRequest>[];
  final _providers = <int, ImageProvider>{};
  final _loading = <int>{};
  final _cached = <int>{};
  var _generation = 0;
  var _preloadToken = 0;

  List<PageImageRequest> get requests => _requests;
  int get providerCount => _providers.length;

  ImageProvider? providerAt(int index) => _providers[index];

  /// Sets the chapter and decode sizes, dropping every provider from the old
  /// chapter or layout.
  void setPages(List<PageImageRequest> requests) {
    _evictAll();
    _requests = requests;
    _generation++;
    _preloadToken++;
  }

  ImageProvider providerFor(int index) {
    final request = _requests[index];
    return _providers.putIfAbsent(index, () {
      return ResizeImage(
        FileImage(File(request.path)),
        width: request.width,
        height: request.height,
        policy: ResizeImagePolicy.fit,
      );
    });
  }

  void _evictIndex(int index) {
    final provider = _providers.remove(index);
    _loading.remove(index);
    _cached.remove(index);
    if (provider != null) _evictProvider(provider);
  }

  void _evictProvider(ImageProvider provider) {
    final cache = _cache;
    provider
        .obtainKey(ImageConfiguration.empty)
        .then<void>((key) {
          cache.evict(key, includeLive: false);
        })
        .catchError((Object _) {});
  }

  void _evictAll() {
    for (final index in _providers.keys.toList()) {
      _evictIndex(index);
    }
    _providers.clear();
    _loading.clear();
    _cached.clear();
  }

  /// Drops everything cached for this reader (used when closing it or changing
  /// chapter).
  void clear() {
    _evictAll();
    _requests = const [];
    _generation++;
    _preloadToken++;
  }

  /// Evicts fallback providers outside a small radius (memory-pressure trim).
  void evictOutside(int page, {int radius = 1}) {
    if (_requests.isEmpty) return;
    final center = page.clamp(0, _requests.length - 1);
    for (final index in _providers.keys.toList()) {
      if ((index - center).abs() > radius) _evictIndex(index);
    }
  }

  /// Evicts pages outside the reader's window and preloads the nearby ones
  /// within [maxBytes]. Pages are decoded one at a time, ahead in the reading
  /// direction first, then behind.
  ///
  /// [skip] reports pages that should not use the file cache (for example pages
  /// handled by the RAM window or already decoded): those are dropped from the
  /// file cache immediately.
  Future<void> preloadAround(
    BuildContext context,
    int page, {
    required int radius,
    bool forward = true,
    bool Function(int index)? skip,
  }) async {
    final requests = _requests;
    if (requests.isEmpty) return;
    final center = page.clamp(0, requests.length - 1);
    final generation = _generation;
    final token = ++_preloadToken;

    if (skip != null) {
      for (final index in _providers.keys.toList()) {
        if (skip(index)) _evictIndex(index);
      }
    }

    final order = <int>[center];
    final direction = forward ? 1 : -1;
    for (var distance = 1; distance <= radius; distance++) {
      final ahead = center + direction * distance;
      if (ahead >= 0 && ahead < requests.length) order.add(ahead);
      final behind = center - direction * distance;
      if (behind >= 0 && behind < requests.length) order.add(behind);
    }

    // The visible page is kept even when it alone is larger than the soft
    // budget; other pages are kept in priority order while they fit.
    final keep = <int>{};
    var budget = 0;
    for (final index in order) {
      if (skip?.call(index) ?? false) continue;
      final bytes = requests[index].bytes;
      if (keep.isEmpty || budget + bytes <= maxBytes) {
        keep.add(index);
        budget += bytes;
      }
    }
    for (final index in _providers.keys.toList()) {
      if (!keep.contains(index)) _evictIndex(index);
    }

    for (final index in order) {
      if (skip?.call(index) ?? false) continue;
      if (!keep.contains(index)) continue;
      if (generation != _generation || token != _preloadToken) return;
      await _preloadIndex(context, index, generation, token);
    }
  }

  Future<void> _preloadIndex(BuildContext context, int index, int generation, int token) async {
    if (generation != _generation || token != _preloadToken) return;
    if (_loading.contains(index) || _cached.contains(index)) return;
    final provider = providerFor(index);
    _loading.add(index);
    try {
      await precacheImage(provider, context, onError: (_, _) {});
      if (generation == _generation && _providers[index] == provider) _cached.add(index);
    } finally {
      if (generation == _generation && _providers[index] == provider) _loading.remove(index);
    }
  }
}
