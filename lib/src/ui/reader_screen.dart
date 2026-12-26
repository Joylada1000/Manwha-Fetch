import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_controller.dart';
import '../chapter.dart';
import '../failures.dart';
import '../library/chapter_pages.dart';
import '../library/library.dart';
import 'ram_pages.dart';
import 'reader_images.dart';
import 'widgets.dart';

void openReader(BuildContext context, AppController controller, Series series, String chapterUrl) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ReaderScreen(controller, series, chapterUrl)));

/// Full-screen pages: a continuous strip, or one page at a time.
class ReaderScreen extends StatefulWidget {
  const ReaderScreen(
    this.controller,
    this.series,
    this.chapterUrl, {
    super.key,
    this.windowBudgetBytes,
    this.decodeWorkers,
    this.pageDecode,
    this.pageImages,
  });

  final AppController controller;
  final Series series;
  final String chapterUrl;

  /// Overrides the device-tiered RAM window budget (tests use a smaller budget).
  final int? windowBudgetBytes;

  /// Overrides the number of concurrent page decode workers (tests use one).
  final int? decodeWorkers;

  /// Overrides the low-level page decoder (tests gate or count decodes).
  final DecodePageImage? pageDecode;

  /// Overrides the fallback disk image cache (tests verify what is decoded).
  final ReaderPageImageCache? pageImages;

  @override
  State<ReaderScreen> createState() => _ReaderScreenState();
}

class _ReaderScreenState extends State<ReaderScreen> with WidgetsBindingObserver {
  static const _recordDelay = Duration(milliseconds: 350);
  static const _tapWindow = Duration(milliseconds: 500);
  static const _hideDelay = Duration(seconds: 3);
  static const _warmWindow = 5;
  static const _chapterSwapDecodeWait = Duration(milliseconds: 450);

  late var _chapterUrl = widget.chapterUrl;
  String? _pagesUrl;
  List<String>? _pages;
  List<PageMetadata> _metadata = const [];
  String? _error;
  var _page = 0;
  final _pageNotifier = ValueNotifier(0);
  final _chrome = ValueNotifier(true);
  ScrollController? _scroll;
  PageController? _pager;
  late final ReaderPageImageCache _pageImages = widget.pageImages ?? ReaderPageImageCache();
  PageWindowDecoder? _decoder;
  var _opening = false;
  var _openToken = 0;
  var _knownFailedCount = 0;
  var _forward = true;
  var _pageZoomed = false;
  final _warmedChapters = <String>{};

  // Layout metrics for the current chapter and viewport.
  List<String>? _layoutPages;
  Size? _viewport;
  double? _layoutDensity;
  bool? _layoutPaged;
  var _heights = <double>[];
  var _offsets = <double>[0];
  var _prefetchScheduled = false;

  Timer? _recordTimer;
  String? _recordedUrl;
  int? _recordedPage;
  bool? _recordedFinished;
  Timer? _tapTimer;
  Timer? _hideTimer;
  var _tapCount = 0;

  AppController get _controller => widget.controller;
  Series get _series => widget.series;
  bool get _paged => _controller.library.pagedReader;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _startHideTimer();
    _open();
  }

  @override
  void dispose() {
    _openToken++;
    WidgetsBinding.instance.removeObserver(this);
    _opening = false;
    _hideTimer?.cancel();
    _recordTimer?.cancel();
    _recordNow();
    _decoder?.dispose();
    _decoder = null;
    _pageImages.clear();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _resetViews();
    _chrome.dispose();
    _pageNotifier.dispose();
    super.dispose();
  }

  @override
  void didHaveMemoryPressure() {
    if (!mounted) return;
    _decoder?.trimToCurrent(ahead: 1, behind: 0);
    _pageImages.evictOutside(_page, radius: 1);
  }

  void _resetViews() {
    _resetTaps();
    _pageZoomed = false;
    _scroll?.removeListener(_onScroll);
    _scroll?.dispose();
    _pager?.dispose();
    _scroll = null;
    _pager = null;
  }

  void _resetTaps() {
    _tapTimer?.cancel();
    _tapTimer = null;
    _tapCount = 0;
  }

  /// The top and bottom bars stay for three seconds after the last reader
  /// action, then disappear until the three-tap gesture brings them back.
  void _startHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(_hideDelay, () {
      _hideTimer = null;
      if (!mounted) return;
      _hideChrome();
    });
  }

  void _noteActivity() {
    if (!_chrome.value) return;
    _startHideTimer();
  }

  void _showChrome() {
    _chrome.value = true;
    _startHideTimer();
  }

  void _hideChrome() {
    _hideTimer?.cancel();
    _hideTimer = null;
    _chrome.value = false;
  }

  /// Only three taps inside one 500 ms window toggle the reader's status UI.
  /// Single and double taps are ignored immediately; there is no delay while
  /// waiting for a possible follow-up tap. Once the bars auto-hide, only this
  /// gesture can reveal them again.
  void _onReaderTap() {
    _noteActivity();
    if (_tapCount == 0) {
      _tapCount = 1;
      _tapTimer = Timer(_tapWindow, _resetTaps);
      return;
    }
    _tapCount++;
    if (_tapCount < 3) return;
    _resetTaps();
    if (_chrome.value) {
      _hideChrome();
    } else {
      _showChrome();
    }
  }

  PageWindowDecoder _buildDecoder(List<String> pages, List<PageImageRequest> requests) {
    final decoder = PageWindowDecoder(
      paths: pages,
      sizes: [for (final request in requests) (width: request.width, height: request.height)],
      maxBytes: widget.windowBudgetBytes ?? _controller.pageWindowBudgetBytes,
      workers: widget.decodeWorkers ?? 2,
      decode: widget.pageDecode ?? decodePageAtSize,
    );
    decoder.addListener(() {
      if (!mounted || _opening || !identical(decoder, _decoder)) return;
      final failed = decoder.failedCount;
      if (failed != _knownFailedCount) {
        _knownFailedCount = failed;
        _schedulePrefetch();
      }
    });
    return decoder;
  }

  Future<void> _open() async {
    final url = _chapterUrl;
    final token = ++_openToken;
    _opening = true;
    _recordTimer?.cancel();
    try {
      final download = _series.downloads[url] ?? (throw const IoFailure('This chapter is not downloaded.'));
      final pages = await _controller.pages.open(download.uri, download.name);
      if (pages.isEmpty) throw const IoFailure('This chapter has no pages.');
      final metadata = await _controller.pageSizes(pages);
      if (!mounted || token != _openToken || url != _chapterUrl) return;
      final saved = _series.read.contains(url) ? 0 : _series.pages[url] ?? 0;
      final initial = saved.clamp(0, pages.length - 1);

      // On a chapter switch, decode the new first page while the old page is
      // still painted, then swap in one frame. Initial opens build immediately.
      PageWindowDecoder? prepared;
      List<PageImageRequest>? preparedRequests;
      final viewport = _viewport;
      final density = _layoutDensity;
      final paged = _layoutPaged;
      if (_pages != null && viewport != null && density != null && paged != null) {
        preparedRequests = _requestsFor(pages, metadata, viewport, density, paged);
        prepared = _buildDecoder(pages, preparedRequests);
        prepared.start(initial);
        try {
          await prepared.waitForPage(initial).timeout(_chapterSwapDecodeWait);
        } on TimeoutException catch (_) {
          // Keep the old page up for at most the short wait, then show the new
          // content with its placeholder while decoding continues.
        }
        if (!mounted || token != _openToken || url != _chapterUrl) {
          prepared.dispose();
          return;
        }
      }

      final oldDecoder = _decoder;
      setState(() {
        _error = null;
        _pages = pages;
        _metadata = metadata;
        _pagesUrl = url;
        _page = initial;
        _pageNotifier.value = initial;
        _opening = false;
        if (prepared != null) {
          _decoder = prepared;
          _knownFailedCount = prepared.failedCount;
          _layoutPages = pages;
          _viewport = viewport;
          _layoutDensity = density;
          _layoutPaged = paged;
          _offsetMetrics(viewport!);
          _pageImages.setPages(preparedRequests!);
        } else {
          _decoder = null;
          _knownFailedCount = 0;
          _layoutPages = null;
          _viewport = null;
          _layoutDensity = null;
          _layoutPaged = null;
          _heights = [];
          _offsets = [0];
        }
        _resetViews();
        _prefetchScheduled = false;
      });
      if (oldDecoder != null) {
        // Old chapter images are disposed after the frame that stops painting them.
        WidgetsBinding.instance.addPostFrameCallback((_) => oldDecoder.dispose());
      }
      if (_chrome.value) _startHideTimer();
      _recordNow(force: true);
      _schedulePrefetch();
      _warmNeighbours();
    } catch (failure) {
      if (!mounted || token != _openToken || url != _chapterUrl) return;
      final oldDecoder = _decoder;
      setState(() {
        _error = failureMessage(failure) ?? 'This chapter could not be opened.';
        _opening = false;
        _pages = null;
        _pagesUrl = null;
        _metadata = const [];
        _layoutPages = null;
        _viewport = null;
        _layoutDensity = null;
        _layoutPaged = null;
        _heights = [];
        _offsets = [0];
        _decoder = null;
        _knownFailedCount = 0;
        _resetViews();
        _pageImages.clear();
      });
      if (oldDecoder != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => oldDecoder.dispose());
      }
    }
  }

  void _recordNow({bool force = false}) {
    _recordTimer?.cancel();
    _recordTimer = null;
    final pages = _pages;
    final url = _pagesUrl;
    if (pages == null || pages.isEmpty || url == null) return;
    final page = _page.clamp(0, pages.length - 1);
    final finished = page == pages.length - 1;
    if (!force && _recordedUrl == url && _recordedPage == page && _recordedFinished == finished) return;
    _recordedUrl = url;
    _recordedPage = page;
    _recordedFinished = finished;
    _controller.recordProgress(_series, url, page, finished: finished);
  }

  /// Delays progress writes while scrolling so a drag across many pages does
  /// not write the library file on every page boundary.
  void _scheduleRecord() {
    _recordTimer?.cancel();
    _recordTimer = Timer(_recordDelay, _recordNow);
  }

  void _show(int page) {
    if (_opening || page == _page) return;
    final forward = page > _page;
    _page = page;
    _forward = forward;
    _pageNotifier.value = page;
    _decoder?.moveTo(page, forward: forward);
    _scheduleRecord();
    _schedulePrefetch();
    _warmNeighbours();
  }

  void _offsetMetrics(Size viewport) {
    final count = _pages!.length;
    _heights = [for (var i = 0; i < count; i++) viewport.width / _ratioAt(i)];
    final offsets = List<double>.filled(_heights.length + 1, 0);
    for (var i = 0; i < _heights.length; i++) {
      offsets[i + 1] = offsets[i] + _heights[i];
    }
    _offsets = offsets;
  }

  double _ratioAt(int index) {
    final ratio = index < _metadata.length ? _metadata[index].ratio : fallbackPageRatio;
    return ratio.isFinite && ratio > 0 ? ratio : fallbackPageRatio;
  }

  PageImageRequest _pageRequest(
    int index,
    String path,
    List<PageMetadata> metadata,
    Size viewport,
    double density,
    bool paged,
  ) {
    final meta = index < metadata.length ? metadata[index] : fallbackPageMetadata;
    final ratio = meta.ratio.isFinite && meta.ratio > 0 ? meta.ratio : fallbackPageRatio;
    final target = pageDecodeSize(ratio: ratio, viewport: viewport, density: density, paged: paged);
    final size = clampPageDecodeSize(target, sourceWidth: meta.sourceWidth, sourceHeight: meta.sourceHeight);
    return PageImageRequest(path: path, width: size.width, height: size.height);
  }

  List<PageImageRequest> _requestsFor(
    List<String> pages,
    List<PageMetadata> metadata,
    Size viewport,
    double density,
    bool paged,
  ) => [
    for (var i = 0; i < pages.length; i++) _pageRequest(i, pages[i], metadata, viewport, density, paged),
  ];

  /// Top of each page in the continuous strip.
  double _offsetOf(int page) {
    if (_offsets.isEmpty) return 0;
    return _offsets[page.clamp(0, _offsets.length - 1)];
  }

  int _pageAt(double offset) {
    final count = _offsets.length - 1;
    if (count <= 1) return 0;
    var low = 0;
    var high = count - 1;
    while (low < high) {
      final middle = (low + high) >> 1;
      if (_offsets[middle + 1] <= offset) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  void _onScroll() {
    if (_opening) return;
    final scroll = _scroll;
    if (scroll == null || !scroll.hasClients) return;
    final pages = _pages;
    if (pages == null || pages.isEmpty) return;
    final position = scroll.position;
    if (position.pixels >= position.maxScrollExtent - 1) {
      _show(pages.length - 1);
      return;
    }
    final middle = position.pixels + position.viewportDimension / 2;
    _show(_pageAt(middle));
  }

  void _jump(int page) {
    if (_opening) return;
    final pages = _pages;
    if (pages == null) return;
    if (_pageZoomed) setState(() => _pageZoomed = false);
    final target = page.clamp(0, pages.length - 1);
    if (_paged) {
      _pager?.jumpToPage(target);
    } else {
      final scroll = _scroll;
      if (scroll != null && scroll.hasClients) {
        scroll.jumpTo(min(_offsetOf(target), scroll.position.maxScrollExtent));
      }
    }
    _show(target);
  }

  void _turn(int step) {
    if (_opening) return;
    final current = _pagesUrl ?? _chapterUrl;
    final next = _series.neighbour(current, step);
    if (next == null) return;
    _recordTimer?.cancel();
    _recordNow();
    _chapterUrl = next.url;
    _open();
  }

  void _schedulePrefetch() {
    if (_prefetchScheduled || !mounted || _pages == null || _viewport == null || _opening) return;
    _prefetchScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _prefetchScheduled = false;
      final decoder = _decoder;
      if (!mounted || _pages == null || _viewport == null || _opening || decoder == null) return;
      final radius = _paged ? 2 : 3;
      // Pending pages are decoded by the RAM window; only pages that failed
      // there need the disk fallback prefetched.
      _pageImages
          .preloadAround(
            context,
            _page,
            radius: radius,
            forward: _forward,
            skip: (index) => !decoder.isFailed(index),
          )
          .catchError((_) {});
    });
  }

  void _warmNeighbours() {
    final pages = _pages;
    if (pages == null || pages.isEmpty || _opening) return;
    final url = _pagesUrl ?? _chapterUrl;
    if (pages.length - 1 - _page < _warmWindow) _warm(_series.neighbour(url, 1));
    if (_page < _warmWindow) _warm(_series.neighbour(url, -1));
  }

  void _warm(MangaChapter? chapter) {
    if (chapter == null) return;
    final download = _series.downloads[chapter.url];
    if (download == null) return;
    if (!_warmedChapters.add(chapter.url)) return;
    unawaited(() async {
      try {
        final pages = await _controller.pages.open(download.uri, download.name);
        if (pages.isEmpty) return;
        await _controller.pageSizes(pages);
      } catch (_) {
        // Best-effort warm-up; allow a later attempt to retry after failure.
        _warmedChapters.remove(chapter.url);
      }
    }());
  }

  void _configureMetrics(BoxConstraints constraints, double density) {
    final pages = _pages!;
    final viewport = Size(constraints.maxWidth, constraints.maxHeight);
    final paged = _paged;
    final changed =
        _layoutPages != pages || _viewport != viewport || _layoutDensity != density || _layoutPaged != paged;
    if (!changed) return;
    final hadLayout = _viewport != null;
    _layoutPages = pages;
    _viewport = viewport;
    _layoutDensity = density;
    _layoutPaged = paged;
    _offsetMetrics(viewport);
    final requests = _requestsFor(pages, _metadata, viewport, density, paged);
    _pageImages.setPages(requests);
    final previous = _decoder;
    final next = _buildDecoder(pages, requests);
    _decoder = next;
    _knownFailedCount = 0;
    next.start(_page);
    if (previous != null) {
      // A rotation or mode switch changed the decode sizes; release the old
      // images after this frame stops painting them.
      WidgetsBinding.instance.addPostFrameCallback((_) => previous.dispose());
    }
    _schedulePrefetch();
    if (hadLayout && !paged && _scroll != null) {
      // Keep the current page in view after a rotation or size change.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final scroll = _scroll;
        if (!mounted || scroll == null || !scroll.hasClients || _pages != pages) return;
        scroll.jumpTo(min(_offsetOf(_page), scroll.position.maxScrollExtent));
      });
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.black,
    body: _error != null
        ? SafeArea(
            child: Notice(
              icon: Icons.broken_image_outlined,
              message: _error!,
              action: OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Back')),
            ),
          )
        : _pages == null
        ? const Center(child: CircularProgressIndicator())
        : IgnorePointer(
            ignoring: _opening,
            child: Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (_) => _noteActivity(),
              onPointerMove: (_) => _noteActivity(),
              onPointerSignal: (_) => _noteActivity(),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Positioned.fill(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _onReaderTap,
                      child: NotificationListener<ScrollEndNotification>(
                        onNotification: (_) {
                          _recordNow();
                          return false;
                        },
                        child: _content(_pages!),
                      ),
                    ),
                  ),
                  Positioned.fill(
                    child: ValueListenableBuilder<bool>(
                      valueListenable: _chrome,
                      builder: (context, visible, _) =>
                          visible ? Stack(children: [_topBar(), _bottomBar(_pages!.length)]) : const SizedBox.shrink(),
                    ),
                  ),
                ],
              ),
            ),
          ),
  );

  Widget _content(List<String> pages) {
    final density = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        _configureMetrics(constraints, density);
        if (_paged) {
          final pager = _pager ??= PageController(initialPage: _page);
          return PageView.builder(
            controller: pager,
            reverse: _controller.library.rightToLeft,
            allowImplicitScrolling: true,
            // A zoomed page owns single-finger panning; PageView must not
            // fight it for the horizontal drag.
            physics: _pageZoomed ? const NeverScrollableScrollPhysics() : null,
            itemCount: pages.length,
            onPageChanged: _show,
            itemBuilder: (_, index) => _ZoomablePage(
              onZoomChanged: (zoomed) {
                if (!mounted || zoomed == _pageZoomed) return;
                setState(() => _pageZoomed = zoomed);
              },
              child: _pageImage(index),
            ),
          );
        }
        final scroll = _scroll ??= ScrollController(initialScrollOffset: _offsetOf(_page))..addListener(_onScroll);
        return ListView.builder(
          controller: scroll,
          padding: EdgeInsets.zero,
          itemCount: pages.length,
          itemExtentBuilder: (index, _) => index < _heights.length ? _heights[index] : null,
          itemBuilder: (_, index) => _pageImage(index),
        );
      },
    );
  }

  Widget _pageImage(int index) => _ReaderPage(decoder: _decoder, cache: _pageImages, index: index);

  Widget _topBar() => Positioned(
    top: 0,
    left: 0,
    right: 0,
    child: AppBar(
      backgroundColor: Colors.black87,
      title: Text(_series.chapter(_pagesUrl ?? _chapterUrl)?.title ?? '', style: const TextStyle(fontSize: 16)),
      actions: [
        IconButton(
          tooltip: _paged ? 'Continuous scroll' : 'One page at a time',
          icon: Icon(_paged ? Icons.view_day_outlined : Icons.auto_stories_outlined),
          onPressed: () {
            _controller.settingsChanged((library) => library.pagedReader = !library.pagedReader);
            setState(_resetViews);
          },
        ),
      ],
    ),
  );

  Widget _bottomBar(int count) => Positioned(
    bottom: 0,
    left: 0,
    right: 0,
    child: ColoredBox(
      color: Colors.black87,
      child: SafeArea(
        top: false,
        child: ValueListenableBuilder<int>(
          valueListenable: _pageNotifier,
          builder: (context, page, _) => Row(
            children: [
              IconButton(
                tooltip: 'Previous chapter',
                icon: const Icon(Icons.skip_previous),
                onPressed: _series.neighbour(_pagesUrl ?? _chapterUrl, -1) == null ? null : () => _turn(-1),
              ),
              Text('${page + 1}/$count'),
              Expanded(
                child: Slider(
                  value: page.toDouble(),
                  max: max(1, count - 1).toDouble(),
                  onChanged: count < 2 ? null : (value) => _jump(value.round()),
                  onChangeEnd: count < 2 ? null : (_) => _recordNow(),
                ),
              ),
              IconButton(
                tooltip: 'Next chapter',
                icon: const Icon(Icons.skip_next),
                onPressed: _series.neighbour(_pagesUrl ?? _chapterUrl, 1) == null ? null : () => _turn(1),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// One page cell: paints the decoded RAM image, a dark placeholder while
/// pending, or the lazy disk fallback after a decode failure.
class _ReaderPage extends StatelessWidget {
  const _ReaderPage({required this.decoder, required this.cache, required this.index});

  final PageWindowDecoder? decoder;
  final ReaderPageImageCache cache;
  final int index;

  @override
  Widget build(BuildContext context) {
    final decoder = this.decoder;
    if (decoder == null) return const ColoredBox(color: Colors.black);
    return ListenableBuilder(
      listenable: decoder,
      builder: (context, _) {
        final image = decoder.imageAt(index);
        if (image != null) return RawImage(image: image, fit: BoxFit.contain);
        if (decoder.isFailed(index)) {
          return Image(
            image: cache.providerFor(index),
            fit: BoxFit.contain,
            gaplessPlayback: true,
            frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
              if (wasSynchronouslyLoaded || frame != null) return child;
              return const ColoredBox(color: Colors.black);
            },
            errorBuilder: (_, _, _) => const Center(child: Icon(Icons.broken_image_outlined)),
          );
        }
        return const ColoredBox(color: Color(0xFF101010));
      },
    );
  }
}

/// Pinch-to-zoom and pan for one paged-reader page.
///
/// [InteractiveViewer] always registers a scale recognizer, which competes
/// with the enclosing [PageView] and swallows ordinary swipes. This wrapper
/// observes raw pointers instead: at scale 1 it leaves every single-finger
/// gesture to the PageView, and only claims page turns while zoomed.
class _ZoomablePage extends StatefulWidget {
  const _ZoomablePage({required this.child, required this.onZoomChanged});

  final Widget child;
  final ValueChanged<bool> onZoomChanged;

  @override
  State<_ZoomablePage> createState() => _ZoomablePageState();
}

class _ZoomablePageState extends State<_ZoomablePage> {
  static const _minScale = 1.0;
  static const _maxScale = 4.0;
  static const _resetThreshold = 1.05;

  final _pointers = <int, Offset>{};
  var _scale = 1.0;
  var _offset = Offset.zero;
  var _zoomed = false;
  double? _pinchStartDistance;
  double _pinchStartScale = 1;
  Offset _pinchStartFocal = Offset.zero;
  Offset _pinchStartOffset = Offset.zero;

  void _setZoomed(bool value) {
    if (_zoomed == value) return;
    _zoomed = value;
    widget.onZoomChanged(value);
  }

  ({double distance, Offset focal})? _pinchMetrics() {
    if (_pointers.length < 2) return null;
    final positions = _pointers.values.take(2).toList();
    return (
      distance: (positions[0] - positions[1]).distance,
      focal: (positions[0] + positions[1]) / 2,
    );
  }

  void _beginPinch() {
    final metrics = _pinchMetrics();
    if (metrics == null) return;
    _pinchStartDistance = metrics.distance > 0 ? metrics.distance : 1;
    _pinchStartScale = _scale;
    _pinchStartFocal = metrics.focal;
    _pinchStartOffset = _offset;
  }

  Size get _viewport => context.size ?? Size.zero;

  Offset _clampOffset(Offset offset, double scale, Size size) {
    final maxX = max(0.0, (scale - 1) * size.width / 2);
    final maxY = max(0.0, (scale - 1) * size.height / 2);
    return Offset(offset.dx.clamp(-maxX, maxX), offset.dy.clamp(-maxY, maxY));
  }

  void _onPointerDown(PointerDownEvent event) {
    _pointers[event.pointer] = event.localPosition;
    if (_pointers.length == 2) {
      _beginPinch();
      _setZoomed(true);
    }
  }

  void _onPointerMove(PointerMoveEvent event) {
    final previous = _pointers[event.pointer];
    if (previous == null) return;
    _pointers[event.pointer] = event.localPosition;
    final metrics = _pinchMetrics();
    if (metrics != null) {
      final startDistance = _pinchStartDistance;
      if (startDistance == null) {
        _beginPinch();
        return;
      }
      final scale = (_pinchStartScale * metrics.distance / startDistance).clamp(_minScale, _maxScale).toDouble();
      final size = _viewport;
      final center = Offset(size.width / 2, size.height / 2);
      final scene = center + (_pinchStartFocal - center - _pinchStartOffset) / _pinchStartScale;
      final offset = _clampOffset(metrics.focal - center - (scene - center) * scale, scale, size);
      if (scale != _scale || offset != _offset) {
        setState(() {
          _scale = scale;
          _offset = offset;
        });
      }
      return;
    }
    if (_scale > _minScale) {
      final next = _clampOffset(_offset + event.localPosition - previous, _scale, _viewport);
      if (next != _offset) setState(() => _offset = next);
    }
  }

  void _endPointer(PointerEvent event) {
    if (_pointers.remove(event.pointer) == null) return;
    if (_pointers.length >= 2) {
      _beginPinch();
      return;
    }
    _pinchStartDistance = null;
    if (_pointers.isNotEmpty) return;
    if (_scale <= _resetThreshold) {
      setState(() {
        _scale = _minScale;
        _offset = Offset.zero;
      });
      _setZoomed(false);
    } else {
      _setZoomed(true);
    }
  }

  @override
  Widget build(BuildContext context) {
    var child = widget.child;
    if (_scale != _minScale || _offset != Offset.zero) {
      child = Transform(
        alignment: Alignment.center,
        transform: Matrix4.identity()
          ..translateByDouble(_offset.dx, _offset.dy, 0, 1)
          ..scaleByDouble(_scale, _scale, 1, 1),
        child: child,
      );
    }
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _onPointerDown,
      onPointerMove: _onPointerMove,
      onPointerUp: _endPointer,
      onPointerCancel: _endPointer,
      child: ClipRect(child: child),
    );
  }
}
