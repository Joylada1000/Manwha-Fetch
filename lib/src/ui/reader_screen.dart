import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_controller.dart';
import '../failures.dart';
import '../library/library.dart';
import 'widgets.dart';

void openReader(BuildContext context, AppController controller, Series series, String chapterUrl) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ReaderScreen(controller, series, chapterUrl)));

/// Full-screen pages: a continuous strip, or one page at a time.
class ReaderScreen extends StatefulWidget {
  const ReaderScreen(this.controller, this.series, this.chapterUrl, {super.key});

  final AppController controller;
  final Series series;
  final String chapterUrl;

  @override
  State<ReaderScreen> createState() => _ReaderScreenState();
}

class _ReaderScreenState extends State<ReaderScreen> {
  late var _chapterUrl = widget.chapterUrl;
  List<String>? _pages;
  var _ratios = <double>[];
  String? _error;
  var _page = 0;
  var _chrome = true;
  ScrollController? _scroll;
  PageController? _pager;
  double _width = 0;

  AppController get _controller => widget.controller;
  Series get _series => widget.series;
  bool get _paged => _controller.library.pagedReader;

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _open();
  }

  @override
  void dispose() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _scroll?.dispose();
    _pager?.dispose();
    super.dispose();
  }

  void _resetViews() {
    _scroll?.dispose();
    _pager?.dispose();
    _scroll = null;
    _pager = null;
  }

  Future<void> _open() async {
    final url = _chapterUrl;
    setState(() {
      _pages = null;
      _error = null;
      _resetViews();
    });
    try {
      final download = _series.downloads[url] ?? (throw const IoFailure('This chapter is not downloaded.'));
      final pages = await _controller.pages.open(download.uri, download.name);
      final ratios = await _controller.pageSizes(pages);
      if (!mounted || url != _chapterUrl) return;
      final saved = _series.read.contains(url) ? 0 : _series.pages[url] ?? 0;
      setState(() {
        _pages = pages;
        _ratios = ratios;
        _page = saved.clamp(0, pages.length - 1);
      });
      _record();
    } catch (failure) {
      if (mounted && url == _chapterUrl) {
        setState(() => _error = failureMessage(failure) ?? 'This chapter could not be opened.');
      }
    }
  }

  void _record() => _controller.recordProgress(_series, _chapterUrl, _page, finished: _page == _pages!.length - 1);

  void _show(int page) {
    if (page == _page) return;
    setState(() => _page = page);
    _record();
  }

  /// Top of each page in the continuous strip.
  double _offsetOf(int page) => _ratios.take(page).fold(0, (sum, ratio) => sum + _width / ratio);

  void _onScroll() {
    final scroll = _scroll!;
    if (scroll.position.pixels >= scroll.position.maxScrollExtent - 1) return _show(_pages!.length - 1);
    final middle = scroll.position.pixels + scroll.position.viewportDimension / 2;
    var bottom = 0.0;
    for (var i = 0; i < _ratios.length; i++) {
      bottom += _width / _ratios[i];
      if (bottom > middle) return _show(i);
    }
  }

  void _jump(int page) {
    if (_paged) {
      _pager?.jumpToPage(page);
    } else if (_scroll case final scroll?) {
      scroll.jumpTo(min(_offsetOf(page), scroll.position.maxScrollExtent));
    }
    _show(page);
  }

  void _turn(int step) {
    final next = _series.neighbour(_chapterUrl, step);
    if (next == null) return;
    _chapterUrl = next.url;
    _open();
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
        : Stack(
            children: [
              GestureDetector(onTap: () => setState(() => _chrome = !_chrome), child: _content()),
              if (_chrome) ...[_topBar(), _bottomBar()],
            ],
          ),
  );

  Widget _content() {
    final pages = _pages!;
    final density = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        _width = constraints.maxWidth;
        final cacheWidth = (_width * density).round();
        Widget image(int index) => Image.file(
          File(pages[index]),
          cacheWidth: cacheWidth,
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => const Center(child: Icon(Icons.broken_image_outlined)),
        );
        if (_paged) {
          _pager ??= PageController(initialPage: _page);
          return PageView.builder(
            controller: _pager,
            reverse: _controller.library.rightToLeft,
            itemCount: pages.length,
            onPageChanged: _show,
            itemBuilder: (_, index) => InteractiveViewer(maxScale: 4, child: image(index)),
          );
        }
        _scroll ??= ScrollController(initialScrollOffset: _offsetOf(_page))..addListener(_onScroll);
        return ListView.builder(
          controller: _scroll,
          padding: EdgeInsets.zero,
          itemCount: pages.length,
          itemExtentBuilder: (index, _) => index < _ratios.length ? _width / _ratios[index] : null,
          itemBuilder: (_, index) => image(index),
        );
      },
    );
  }

  Widget _topBar() => Positioned(
    top: 0,
    left: 0,
    right: 0,
    child: AppBar(
      backgroundColor: Colors.black87,
      title: Text(_series.chapter(_chapterUrl)?.title ?? '', style: const TextStyle(fontSize: 16)),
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

  Widget _bottomBar() {
    final count = _pages!.length;
    return Positioned(
      bottom: 0,
      left: 0,
      right: 0,
      child: ColoredBox(
        color: Colors.black87,
        child: SafeArea(
          top: false,
          child: Row(
            children: [
              IconButton(
                tooltip: 'Previous chapter',
                icon: const Icon(Icons.skip_previous),
                onPressed: _series.neighbour(_chapterUrl, -1) == null ? null : () => _turn(-1),
              ),
              Text('${_page + 1}/$count'),
              Expanded(
                child: Slider(
                  value: _page.toDouble(),
                  max: max(1, count - 1).toDouble(),
                  onChanged: count < 2 ? null : (value) => _jump(value.round()),
                ),
              ),
              IconButton(
                tooltip: 'Next chapter',
                icon: const Icon(Icons.skip_next),
                onPressed: _series.neighbour(_chapterUrl, 1) == null ? null : () => _turn(1),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
