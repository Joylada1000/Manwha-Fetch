import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../batch_model.dart';
import '../chapter.dart';
import '../failures.dart';
import '../library/library.dart';
import 'reader_screen.dart';
import 'theme.dart';
import 'widgets.dart';

void openSeries(BuildContext context, AppController controller, String url) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => SeriesScreen(controller, url)));

class SeriesScreen extends StatefulWidget {
  const SeriesScreen(this.controller, this.url, {super.key});

  final AppController controller;
  final String url;

  @override
  State<SeriesScreen> createState() => _SeriesScreenState();
}

class _SeriesScreenState extends State<SeriesScreen> {
  Series? _series;
  String? _error;
  var _loading = true;
  var _newestFirst = false;
  final _selected = <String>{};

  AppController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _series = _controller.library.series[widget.url.trim()];
    _load();
  }

  /// Shows what is stored at once; the source refreshes it when reachable.
  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final series = await _controller.load(widget.url);
      if (mounted) setState(() => _series = series);
    } catch (failure) {
      if (mounted) setState(() => _error = failureMessage(failure) ?? 'Could not load chapters.');
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _download(Series series) async {
    final chapters = [
      for (final it in series.chapters)
        if (_selected.contains(it.url)) it,
    ];
    final started = await _controller.download(series, chapters);
    if (!mounted) return;
    if (started) setState(_selected.clear);
    final problem = _controller.problem;
    showProblem(context, problem ?? (started ? 'Added to downloads.' : 'Download not started.'));
  }

  Future<void> _confirmRemove(Series series, MangaChapter chapter) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete download?'),
        content: Text('“${series.downloads[chapter.url]!.name}” will be deleted from your folder.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Keep')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
        ],
      ),
    );
    if (confirmed == true) await _controller.remove(series, chapter.url);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _controller,
    builder: (context, _) {
      final series = _series;
      if (series == null) {
        return Scaffold(
          appBar: AppBar(),
          body: _loading
              ? const Center(child: CircularProgressIndicator())
              : Notice(
                  icon: Icons.error_outline,
                  message: _error ?? 'Could not load chapters.',
                  action: OutlinedButton(onPressed: _load, child: const Text('Try again')),
                ),
        );
      }
      final chapters = _newestFirst ? series.chapters.reversed.toList() : series.chapters;
      final waiting = [
        for (final it in series.chapters)
          if (!series.downloads.containsKey(it.url) && _controller.stateOf(series, it.url) == null) it.url,
      ];
      return Scaffold(
        appBar: AppBar(
          title: Text(series.title),
          actions: [
            IconButton(
              tooltip: series.saved ? 'Remove from library' : 'Save to library',
              icon: Icon(series.saved ? Icons.bookmark : Icons.bookmark_border),
              onPressed: () => _controller.toggleSaved(series),
            ),
          ],
        ),
        body: CustomScrollView(
          slivers: [
            SliverToBoxAdapter(child: _header(series)),
            if (_loading) const SliverToBoxAdapter(child: LinearProgressIndicator()),
            if (_error case final error?)
              SliverToBoxAdapter(
                child: ListTile(
                  leading: const Icon(Icons.cloud_off),
                  title: Text(error),
                  trailing: TextButton(onPressed: _load, child: const Text('Retry')),
                ),
              ),
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 4, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${series.chapters.length} chapters',
                        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                      ),
                    ),
                    IconButton(
                      tooltip: _newestFirst ? 'Show oldest first' : 'Show newest first',
                      icon: const Icon(Icons.swap_vert),
                      onPressed: () => setState(() => _newestFirst = !_newestFirst),
                    ),
                    TextButton(
                      onPressed: waiting.isEmpty
                          ? null
                          : () => setState(() {
                              if (_selected.containsAll(waiting)) {
                                _selected.clear();
                              } else {
                                _selected.addAll(waiting);
                              }
                            }),
                      child: Text(waiting.isNotEmpty && _selected.containsAll(waiting) ? 'Clear' : 'Select all'),
                    ),
                  ],
                ),
              ),
            ),
            SliverList.builder(
              itemCount: chapters.length,
              itemBuilder: (context, index) => _chapterRow(series, chapters[index]),
            ),
          ],
        ),
        bottomNavigationBar: _selected.isEmpty ? null : _downloadBar(series),
      );
    },
  );

  Widget _header(Series series) {
    final next = series.downloads.containsKey(series.lastChapterUrl)
        ? series.lastChapterUrl
        : series.chapters.where((it) => series.downloads.containsKey(it.url)).firstOrNull?.url;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 16,
            children: [
              SizedBox(
                width: 110,
                height: 162,
                child: Cover(url: series.coverUrl, title: series.title),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 6,
                  children: [
                    Text(series.title, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
                    Text(Uri.parse(series.url).host, style: const TextStyle(color: accent, fontSize: 12)),
                    if (series.description.isNotEmpty)
                      Text(
                        series.description,
                        maxLines: 5,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: faint),
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (next != null)
            FilledButton.icon(
              onPressed: () => openReader(context, _controller, series, next),
              icon: const Icon(Icons.play_arrow),
              label: Text(next == series.lastChapterUrl ? 'Continue reading' : 'Start reading'),
            ),
        ],
      ),
    );
  }

  Widget _chapterRow(Series series, MangaChapter chapter) {
    final downloaded = series.downloads.containsKey(chapter.url);
    final state = _controller.stateOf(series, chapter.url);
    final read = series.read.contains(chapter.url);
    final details = [
      chapter.number?.toPlainString() ?? 'Special',
      ...chapter.scanlationGroupCredits,
      if (chapter.mangaDexChapterId != null) 'MangaDex',
    ].join(' • ');
    final selectable = !downloaded && state == null;
    void toggle() => setState(() => _selected.remove(chapter.url) || _selected.add(chapter.url));
    return ListTile(
      selected: _selected.contains(chapter.url),
      title: Text(
        chapter.title.trim().isEmpty ? 'Chapter' : chapter.title,
        style: TextStyle(color: read ? faint : null),
      ),
      subtitle: Text(details, style: const TextStyle(color: faint, fontSize: 12)),
      onTap: downloaded ? () => openReader(context, _controller, series, chapter.url) : (selectable ? toggle : null),
      onLongPress: downloaded ? () => _confirmRemove(series, chapter) : null,
      trailing: downloaded
          ? IconButton(
              tooltip: 'Delete download',
              icon: const Icon(Icons.offline_pin, color: accent),
              onPressed: () => _confirmRemove(series, chapter),
            )
          : state != null && state != ChapterRunState.complete
          ? Text(state.name, style: const TextStyle(color: faint, fontSize: 12))
          : Checkbox(value: _selected.contains(chapter.url), onChanged: (_) => toggle()),
    );
  }

  Widget _downloadBar(Series series) => Material(
    color: paper,
    child: SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          spacing: 12,
          children: [
            SegmentedButton<ChapterOutputFormat>(
              showSelectedIcon: false,
              segments: [for (final it in ChapterOutputFormat.values) ButtonSegment(value: it, label: Text(it.label))],
              selected: {_controller.format},
              onSelectionChanged: (value) => _controller.settingsChanged((library) => library.format = value.single),
            ),
            Expanded(
              child: FilledButton(
                onPressed: _controller.busy ? null : () => _download(series),
                child: Text('${_controller.activeCount > 0 ? 'Queue' : 'Download'} ${_selected.length}'),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}
