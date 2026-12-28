import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../failures.dart';
import '../manga_dex_language.dart';
import '../manga_site_catalog.dart';
import 'series_screen.dart';
import 'theme.dart';
import 'widgets.dart';

class DiscoverScreen extends StatefulWidget {
  const DiscoverScreen(
    this.controller, {
    super.key,
    this.linkStoryUrl,
    this.linkStoryTitle,
  });

  final AppController controller;

  /// When set, Discover is in website-linking mode: selecting a result returns
  /// its [DiscoverHit] to the caller instead of opening the series page.
  final String? linkStoryUrl;
  final String? linkStoryTitle;

  bool get linking => linkStoryUrl != null;

  @override
  State<DiscoverScreen> createState() => _DiscoverScreenState();
}

class _DiscoverScreenState extends State<DiscoverScreen> {
  final _query = TextEditingController();
  final _scroll = ScrollController();
  List<DiscoverHit>? _results;
  String? _error;
  String? _loadMoreError;
  String _searched = '';
  var _source = DiscoverSource.mangaDex;
  var _language = MangaDexLanguage.english;
  var _nextOffset = 0;
  var _hasMore = false;
  var _loadingMore = false;
  var _request = 0;

  @override
  void initState() {
    super.initState();
    final title = widget.linkStoryTitle?.trim() ?? '';
    if (widget.linking && title.isNotEmpty) {
      _query.text = title;
      _search(title);
    } else {
      _search('');
    }
  }

  @override
  void dispose() {
    _query.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// A link opens that series; anything else searches the selected source.
  /// Linking mode returns a pasted link for confirmation instead of opening it.
  void _submit(String value) {
    final input = value.trim();
    if (input.startsWith(RegExp('https?://'))) {
      if (widget.linking) {
        Navigator.of(context).pop<DiscoverHit>(
          (url: input, title: 'Pasted link', coverUrl: null),
        );
      } else {
        openSeries(context, widget.controller, input);
      }
    } else {
      _search(input);
    }
  }

  void _selectSource(DiscoverSource source) {
    if (source == _source) {
      return;
    }
    setState(() => _source = source);
    final input = _query.text.trim();
    _search(input.startsWith(RegExp('https?://')) ? _searched : input);
  }

  Future<void> _search(String query) async {
    final request = ++_request;
    final source = _source;
    final searched = query.trim();
    final language = widget.controller.library.mangaDexLanguage;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {
      _results = null;
      _error = null;
      _loadMoreError = null;
      _searched = searched;
      _language = language;
      _nextOffset = 0;
      _hasMore = false;
      _loadingMore = false;
    });
    try {
      final page = await widget.controller.catalog.discover(source, searched, language: language);
      if (!mounted || request != _request) return;
      setState(() {
        _results = page.results;
        _nextOffset = page.nextOffset;
        _hasMore = page.hasMore;
      });
    } catch (failure) {
      if (mounted && request == _request) {
        setState(() => _error = failureMessage(failure) ?? 'Search failed.');
      }
    }
  }

  Future<void> _loadMore() async {
    final current = _results;
    if (current == null || _loadingMore || !_hasMore) {
      return;
    }
    final request = _request;
    final source = _source;
    final query = _searched;
    final language = _language;
    final offset = _nextOffset;
    setState(() {
      _loadingMore = true;
      _loadMoreError = null;
    });
    try {
      final page = await widget.controller.catalog.discover(source, query, language: language, offset: offset);
      if (!mounted || request != _request) return;
      setState(() {
        final seen = {for (final item in current) item.url};
        _results = [...current, ...page.results.where((item) => seen.add(item.url))];
        _nextOffset = page.nextOffset;
        _hasMore = page.hasMore;
        _loadingMore = false;
      });
    } catch (failure) {
      if (!mounted || request != _request) return;
      setState(() {
        _loadMoreError = failureMessage(failure) ?? 'Could not load more.';
        _loadingMore = false;
      });
    }
  }

  String get _heading {
    if (_searched.isNotEmpty) return 'Results for “$_searched”';
    return switch (_source) {
      DiscoverSource.mangaDex => 'Popular on MangaDex',
      DiscoverSource.goManga => 'Browse Go-Manga',
      DiscoverSource.upManga => 'Browse Up-Manga',
    };
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: widget.linking
          ? const Text('Link Website', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 24))
          : const Text('Discover', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 26)),
    ),
    body: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.linking)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Row(
              spacing: 8,
              children: [
                const Icon(Icons.link, size: 16, color: accent),
                Expanded(
                  child: Text(
                    'For ${widget.linkStoryTitle ?? 'this library story'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: faint, fontSize: 13),
                  ),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: TextField(
            controller: _query,
            textInputAction: TextInputAction.search,
            autocorrect: false,
            onSubmitted: _submit,
            decoration: InputDecoration(
              hintText: 'Search ${_source.label} or paste a link',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: IconButton(
                icon: const Icon(Icons.arrow_forward),
                tooltip: 'Go',
                onPressed: () => _submit(_query.text),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: DiscoverSourceSlider(selected: _source, onChanged: _selectSource),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: Text(_heading, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        ),
        Expanded(child: _body()),
      ],
    ),
  );

  Widget _body() {
    if (_error case final error?) {
      return Notice(
        icon: Icons.cloud_off,
        message: error,
        action: OutlinedButton(onPressed: () => _search(_searched), child: const Text('Try again')),
      );
    }
    final results = _results;
    if (results == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (results.isEmpty && !_hasMore && !_loadingMore && _loadMoreError == null) {
      return Notice(
        icon: Icons.search_off,
        message: _source == DiscoverSource.mangaDex
            ? 'Nothing found with ${_language.label} chapters.'
            : 'Nothing found on ${_source.label}.',
      );
    }
    return CustomScrollView(
      controller: _scroll,
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.all(16),
          sliver: SliverGrid.builder(
            gridDelegate: SeriesTile.grid,
            itemCount: results.length,
            itemBuilder: (context, index) {
              final hit = results[index];
              return SeriesTile(
                title: hit.title,
                coverUrl: hit.coverUrl,
                subtitle: widget.linking ? 'Select this website entry' : null,
                onTap: widget.linking
                    ? () => Navigator.of(context).pop<DiscoverHit>(hit)
                    : () => openSeries(context, widget.controller, hit.url),
              );
            },
          ),
        ),
        SliverToBoxAdapter(child: _more()),
      ],
    );
  }

  Widget _more() {
    if (_loadingMore) {
      return const Padding(
        padding: EdgeInsets.fromLTRB(16, 4, 16, 24),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_loadMoreError case final error?) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
        child: Column(
          children: [
            Text(
              error,
              textAlign: TextAlign.center,
              style: const TextStyle(color: faint),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(onPressed: _loadMore, icon: const Icon(Icons.refresh), label: const Text('Try again')),
          ],
        ),
      );
    }
    if (!_hasMore) {
      return const SizedBox(height: 24);
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      child: Center(
        child: OutlinedButton.icon(
          onPressed: _loadMore,
          icon: const Icon(Icons.expand_more),
          label: const Text('Load more'),
        ),
      ),
    );
  }
}

/// Three-way sliding source selector shown below the search bar.
class DiscoverSourceSlider extends StatelessWidget {
  const DiscoverSourceSlider({super.key, required this.selected, required this.onChanged});

  final DiscoverSource selected;
  final ValueChanged<DiscoverSource> onChanged;

  @override
  Widget build(BuildContext context) {
    final sources = DiscoverSource.values;
    final index = sources.indexOf(selected);
    return Semantics(
      container: true,
      label: 'Discovery source',
      child: Container(
        height: 44,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: paper,
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: line),
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final segment = constraints.maxWidth / sources.length;
            return Stack(
              children: [
                AnimatedPositioned(
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  left: segment * index + 3,
                  top: 3,
                  bottom: 3,
                  width: segment - 6,
                  child: DecoratedBox(
                    decoration: BoxDecoration(color: accent, borderRadius: BorderRadius.circular(19)),
                  ),
                ),
                Row(
                  children: [
                    for (final source in sources)
                      Expanded(
                        child: Semantics(
                          button: true,
                          selected: source == selected,
                          child: InkWell(
                            key: ValueKey('discover-source-${source.name}'),
                            borderRadius: BorderRadius.circular(22),
                            onTap: () => onChanged(source),
                            child: Center(
                              child: AnimatedDefaultTextStyle(
                                duration: const Duration(milliseconds: 180),
                                style: TextStyle(
                                  color: source == selected ? ink : faint,
                                  fontWeight: FontWeight.w700,
                                  fontSize: 13,
                                ),
                                child: Text(source.label, maxLines: 1, overflow: TextOverflow.ellipsis),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
