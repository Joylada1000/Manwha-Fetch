import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../failures.dart';
import '../library/catalog.dart';
import '../manga_dex_catalog.dart';
import '../manga_dex_language.dart';
import 'series_screen.dart';
import 'theme.dart';
import 'widgets.dart';

class DiscoverScreen extends StatefulWidget {
  const DiscoverScreen(this.controller, {super.key});

  final AppController controller;

  @override
  State<DiscoverScreen> createState() => _DiscoverScreenState();
}

class _DiscoverScreenState extends State<DiscoverScreen> {
  final _query = TextEditingController();
  final _scroll = ScrollController();
  List<MangaDexSummary>? _results;
  String? _error;
  String? _loadMoreError;
  String _searched = '';
  var _language = MangaDexLanguage.english;
  var _nextOffset = 0;
  var _hasMore = false;
  var _loadingMore = false;
  var _request = 0;

  @override
  void initState() {
    super.initState();
    _search('');
  }

  @override
  void dispose() {
    _query.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// A link opens that series; anything else searches MangaDex.
  void _submit(String value) {
    final input = value.trim();
    if (input.startsWith(RegExp('https?://'))) {
      openSeries(context, widget.controller, input);
    } else {
      _search(input);
    }
  }

  Future<void> _search(String query) async {
    final request = ++_request;
    final language = widget.controller.library.mangaDexLanguage;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {
      _results = null;
      _error = null;
      _loadMoreError = null;
      _searched = query;
      _language = language;
      _nextOffset = 0;
      _hasMore = false;
      _loadingMore = false;
    });
    try {
      final page = await widget.controller.catalog.search(query, language: language);
      if (!mounted || request != _request) return;
      setState(() {
        _results = page.results;
        _nextOffset = page.nextOffset;
        _hasMore = page.hasMore;
      });
    } catch (failure) {
      if (mounted && request == _request) setState(() => _error = failureMessage(failure) ?? 'Search failed.');
    }
  }

  Future<void> _loadMore() async {
    final current = _results;
    if (current == null || _loadingMore || !_hasMore) return;
    final request = _request;
    final query = _searched;
    final language = _language;
    final offset = _nextOffset;
    setState(() {
      _loadingMore = true;
      _loadMoreError = null;
    });
    try {
      final page = await widget.controller.catalog.search(query, language: language, offset: offset);
      if (!mounted || request != _request) return;
      setState(() {
        final seen = {for (final item in current) item.id};
        _results = [...current, ...page.results.where((item) => seen.add(item.id))];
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

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Discover', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 26)),
    ),
    body: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: TextField(
            controller: _query,
            textInputAction: TextInputAction.search,
            autocorrect: false,
            onSubmitted: _submit,
            decoration: InputDecoration(
              hintText: 'Search MangaDex or paste a link',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: IconButton(
                icon: const Icon(Icons.arrow_forward),
                tooltip: 'Go',
                onPressed: () => _submit(_query.text),
              ),
            ),
          ),
        ),
        const Padding(
          padding: EdgeInsets.fromLTRB(20, 8, 20, 0),
          child: Text(
            'Links work for Up-Manga, Go-Manga, God-Doujin, WhyToon and MangaDex.',
            style: TextStyle(color: faint, fontSize: 12),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: Text(
            _searched.isEmpty ? 'Popular on MangaDex' : 'Results for “$_searched”',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
          ),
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
    if (results == null) return const Center(child: CircularProgressIndicator());
    if (results.isEmpty && !_hasMore && !_loadingMore && _loadMoreError == null) {
      return Notice(icon: Icons.search_off, message: 'Nothing found with ${_language.label} chapters.');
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
                onTap: () => openSeries(context, widget.controller, Catalog.mangaDexUrl(hit.id)),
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
            Text(error, textAlign: TextAlign.center, style: const TextStyle(color: faint)),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _loadMore,
              icon: const Icon(Icons.refresh),
              label: const Text('Try again'),
            ),
          ],
        ),
      );
    }
    if (!_hasMore) return const SizedBox(height: 24);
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
