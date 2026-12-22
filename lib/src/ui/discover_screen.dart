import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../failures.dart';
import '../library/catalog.dart';
import '../manga_dex_catalog.dart';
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
  List<MangaDexSummary>? _results;
  String? _error;
  var _searched = '';
  var _request = 0;

  @override
  void initState() {
    super.initState();
    _search('');
  }

  @override
  void dispose() {
    _query.dispose();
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
    setState(() {
      _results = null;
      _error = null;
      _searched = query;
    });
    try {
      final results = await widget.controller.catalog.search(query);
      if (mounted && request == _request) setState(() => _results = results);
    } catch (failure) {
      if (mounted && request == _request) setState(() => _error = failureMessage(failure) ?? 'Search failed.');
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
    if (results.isEmpty) return const Notice(icon: Icons.search_off, message: 'Nothing found with English chapters.');
    return GridView.builder(
      padding: const EdgeInsets.all(16),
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
    );
  }
}
