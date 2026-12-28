import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../batch_model.dart';
import '../chapter.dart';
import '../failures.dart';
import '../library/library.dart';
import '../library/story_folders.dart';
import '../manga_dex_language.dart';
import 'reader_screen.dart';
import 'theme.dart';
import 'widgets.dart';

void openSeries(
  BuildContext context,
  AppController controller,
  String url, {
  bool fromLibrary = false,
}) => Navigator.of(context).push(
  MaterialPageRoute<void>(
    builder: (_) => SeriesScreen(controller, url, fromLibrary: fromLibrary),
  ),
);

class SeriesScreen extends StatefulWidget {
  const SeriesScreen(
    this.controller,
    this.url, {
    super.key,
    this.fromLibrary = false,
  });

  final AppController controller;
  final String url;
  final bool fromLibrary;

  @override
  State<SeriesScreen> createState() => _SeriesScreenState();
}

class _SeriesScreenState extends State<SeriesScreen> {
  Series? _series;
  String? _error;
  var _loading = true;
  var _newestFirst = false;
  final _selected = <String>{};
  ({String uri, String name})? _destinationOverride;

  AppController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _series = _controller.library.series[widget.url.trim()];
    _load();
  }

  /// Shows what is stored at once; the source refreshes it when reachable.
  Future<void> _load() async {
    final existing = _series;
    if (existing != null && existing.isLocal) {
      setState(() {
        _loading = false;
        _error = null;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final series = await _controller.load(widget.url);
      if (mounted) setState(() => _series = series);
    } catch (failure) {
      if (mounted)
        setState(
          () => _error = failureMessage(failure) ?? 'Could not load chapters.',
        );
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<StoryFolderAction?> _chooseStoryFolder(Series series) => showDialog(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Organize your download?'),
      content: const Text(
        'Would you like to create a dedicated folder for this story?',
      ),
      actions: [
        TextButton(
          onPressed: () =>
              Navigator.pop(dialogContext, StoryFolderAction.useMainFolder),
          child: const Text('Use Main Folder'),
        ),
        FilledButton(
          onPressed: () =>
              Navigator.pop(dialogContext, StoryFolderAction.createFolder),
          child: const Text('Create Folder'),
        ),
      ],
    ),
  );

  Future<void> _download(Series series) async {
    final chapters = [
      for (final it in series.chapters)
        if (_selected.contains(it.url)) it,
    ];
    final started = await _controller.download(
      series,
      chapters,
      destination: _destinationOverride,
      chooseStoryFolder: _destinationOverride == null
          ? _chooseStoryFolder
          : null,
    );
    if (!mounted) return;
    if (started) setState(_selected.clear);
    final problem = _controller.problem;
    showProblem(
      context,
      problem ?? (started ? 'Added to downloads.' : 'Download not started.'),
    );
  }

  Future<void> _changeCover(Series series) async {
    final changed = await _controller.chooseCover(series);
    if (!mounted || changed) return;
    final problem = _controller.problem;
    if (problem != null) showProblem(context, problem);
  }

  Future<void> _downloadCover(BuildContext context, Series series) async {
    final saved = await _controller.downloadCover(series);
    if (!context.mounted) return;
    final problem = _controller.problem;
    showProblem(
      context,
      saved != null
          ? 'Cover saved to $saved.'
          : (problem ?? 'Could not download the cover.'),
    );
  }

  Future<void> _renameChapter(
    BuildContext context,
    Series series,
    MangaChapter chapter,
  ) async {
    final current = series.downloads[chapter.url]!.name;
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _RenameDialog(
        title: 'Rename chapter',
        label: 'File name',
        initialValue: current,
      ),
    );
    if (name == null || name.trim().isEmpty) return;
    final changed = await _controller.renameChapter(series, chapter.url, name);
    if (!changed) {
      if (!context.mounted) return;
      final problem = _controller.problem;
      if (problem != null) showProblem(context, problem);
    }
  }

  Future<void> _chooseDestination() async {
    final folder = await _controller.chooseDownloadDestination();
    if (folder == null) return;
    if (!mounted) return;
    final problem = _controller.problem;
    if (problem != null) {
      showProblem(context, problem);
      return;
    }
    setState(() => _destinationOverride = folder);
  }

  Future<void> _renameStory(BuildContext context, Series series) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _RenameDialog(
        title: 'Rename story',
        label: 'Title',
        initialValue: series.title,
      ),
    );
    if (name == null || name.trim().isEmpty) return;
    final changed = await _controller.renameSeries(series, name);
    if (!changed) {
      if (!context.mounted) return;
      final problem = _controller.problem;
      if (problem != null) showProblem(context, problem);
    }
  }

  Future<void> _confirmRemove(Series series, MangaChapter chapter) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete download?'),
        content: Text(
          '“${series.downloads[chapter.url]!.name}” will be deleted from your folder.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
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
                  action: OutlinedButton(
                    onPressed: _load,
                    child: const Text('Try again'),
                  ),
                ),
        );
      }
      final chapters = _newestFirst
          ? series.chapters.reversed.toList()
          : series.chapters;
      final waiting = [
        for (final it in series.chapters)
          if (!series.downloads.containsKey(it.url) &&
              _controller.stateOf(series, it.url) == null)
            it.url,
      ];
      return Scaffold(
        appBar: AppBar(
          title: Text(series.title),
          actions: [
            if (widget.fromLibrary)
              IconButton(
                tooltip: 'Rename story',
                icon: const Icon(Icons.edit_outlined),
                onPressed: () => _renameStory(context, series),
              ),
          ],
        ),
        body: CustomScrollView(
          slivers: [
            SliverToBoxAdapter(child: _header(series)),
            if (_loading)
              const SliverToBoxAdapter(child: LinearProgressIndicator()),
            if (_error case final error?)
              SliverToBoxAdapter(
                child: ListTile(
                  leading: const Icon(Icons.cloud_off),
                  title: Text(error),
                  trailing: TextButton(
                    onPressed: _load,
                    child: const Text('Retry'),
                  ),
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
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: _newestFirst
                          ? 'Show oldest first'
                          : 'Show newest first',
                      icon: const Icon(Icons.swap_vert),
                      onPressed: () =>
                          setState(() => _newestFirst = !_newestFirst),
                    ),
                    if (!series.isLocal)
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
                        child: Text(
                          waiting.isNotEmpty && _selected.containsAll(waiting)
                              ? 'Clear'
                              : 'Select all',
                        ),
                      ),
                  ],
                ),
              ),
            ),
            SliverList.builder(
              itemCount: chapters.length,
              itemBuilder: (context, index) =>
                  _chapterRow(series, chapters[index]),
            ),
          ],
        ),
        bottomNavigationBar: series.isLocal || _selected.isEmpty
            ? null
            : _downloadBar(series),
      );
    },
  );

  Widget _header(Series series) {
    final next = series.downloads.containsKey(series.lastChapterUrl)
        ? series.lastChapterUrl
        : series.chapters
              .where((it) => series.downloads.containsKey(it.url))
              .firstOrNull
              ?.url;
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
                child: Cover(url: series.displayCoverUrl, title: series.title),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 6,
                  children: [
                    Text(
                      series.title,
                      style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    Text(
                      series.isLocal
                          ? 'Local${_controller.library.localFolderName == null ? '' : ' • ${_controller.library.localFolderName}'}'
                          : Uri.parse(series.url).host,
                      style: const TextStyle(color: accent, fontSize: 12),
                    ),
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
          if (widget.fromLibrary)
            OutlinedButton.icon(
              onPressed: _controller.busy ? null : () => _changeCover(series),
              icon: const Icon(Icons.add_photo_alternate_outlined),
              label: Text(series.hasCustomCover ? 'Change cover' : 'Add cover'),
            )
          else
            OutlinedButton.icon(
              onPressed: _controller.busy || series.coverUrl == null
                  ? null
                  : () => _downloadCover(context, series),
              icon: const Icon(Icons.download_outlined),
              label: const Text('Download story cover'),
            ),
          if (next != null)
            FilledButton.icon(
              onPressed: () => openReader(context, _controller, series, next),
              icon: const Icon(Icons.play_arrow),
              label: Text(
                next == series.lastChapterUrl
                    ? 'Continue reading'
                    : 'Start reading',
              ),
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
      if (chapter.language case final code?) mangaDexLanguageLabel(code),
      ...chapter.scanlationGroupCredits,
      if (chapter.mangaDexChapterId != null) 'MangaDex',
    ].join(' • ');
    if (series.isLocal) {
      return ListTile(
        title: Text(
          chapter.title.trim().isEmpty ? 'Chapter' : chapter.title,
          style: TextStyle(color: read ? faint : null),
        ),
        trailing: Icon(
          read ? Icons.check_circle_outline : Icons.chevron_right,
          color: read ? faint : accent,
        ),
        onTap: () => openReader(context, _controller, series, chapter.url),
      );
    }
    final selectable = !downloaded && state == null;
    void toggle() => setState(
      () => _selected.remove(chapter.url) || _selected.add(chapter.url),
    );
    return ListTile(
      selected: _selected.contains(chapter.url),
      title: Text(
        chapter.title.trim().isEmpty ? 'Chapter' : chapter.title,
        style: TextStyle(color: read ? faint : null),
      ),
      subtitle: Text(
        details,
        style: const TextStyle(color: faint, fontSize: 12),
      ),
      onTap: downloaded
          ? () => openReader(context, _controller, series, chapter.url)
          : (selectable ? toggle : null),
      onLongPress: downloaded ? () => _confirmRemove(series, chapter) : null,
      trailing: downloaded
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: 'Rename chapter file',
                  icon: const Icon(
                    Icons.drive_file_rename_outline,
                    color: accent,
                  ),
                  onPressed: () => _renameChapter(context, series, chapter),
                ),
                IconButton(
                  tooltip: 'Delete download',
                  icon: const Icon(Icons.offline_pin, color: accent),
                  onPressed: () => _confirmRemove(series, chapter),
                ),
              ],
            )
          : state != null && state != ChapterRunState.complete
          ? Text(state.name, style: const TextStyle(color: faint, fontSize: 12))
          : Checkbox(
              value: _selected.contains(chapter.url),
              onChanged: (_) => toggle(),
            ),
    );
  }

  String get _destinationName {
    final override = _destinationOverride;
    if (override != null) {
      return 'This batch to ${override.name.isEmpty ? 'selected folder' : override.name}';
    }
    final series = _series;
    final tree = series?.downloadFolderTreeUri;
    if (series != null && tree != null && tree.isNotEmpty) {
      final folder = series.folders
          .where((it) => it.treeUri == tree && it.name.isNotEmpty)
          .firstOrNull;
      if (folder != null) return folder.name;
    }
    if (series?.useMainDownloadFolder ?? false) {
      return 'Main Download Folder${_controller.library.destinationName == null ? '' : ' • ${_controller.library.destinationName}'}';
    }
    return _controller.library.destinationName ?? 'Choose download folder';
  }

  Widget _downloadBar(Series series) => Material(
    color: paper,
    child: SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 8,
          children: [
            Row(
              spacing: 8,
              children: [
                const Icon(Icons.folder_outlined, size: 18, color: faint),
                Expanded(
                  child: Text(
                    _destinationName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: faint, fontSize: 12),
                  ),
                ),
                TextButton(
                  onPressed: _controller.busy ? null : _chooseDestination,
                  child: const Text('Change'),
                ),
              ],
            ),
            Row(
              spacing: 12,
              children: [
                SegmentedButton<ChapterOutputFormat>(
                  showSelectedIcon: false,
                  segments: [
                    for (final it in ChapterOutputFormat.values)
                      ButtonSegment(value: it, label: Text(it.label)),
                  ],
                  selected: {_controller.format},
                  onSelectionChanged: (value) => _controller.settingsChanged(
                    (library) => library.format = value.single,
                  ),
                ),
                Expanded(
                  child: FilledButton(
                    onPressed: _controller.busy
                        ? null
                        : () => _download(series),
                    child: Text(
                      '${_controller.activeCount > 0 ? 'Queue' : 'Download'} ${_selected.length}',
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}

/// Owns its text controller for the dialog route's full lifetime, including
/// its closing transition, so the field is never rebuilt after disposal.
class _RenameDialog extends StatefulWidget {
  const _RenameDialog({
    required this.title,
    required this.label,
    required this.initialValue,
  });

  final String title;
  final String label;
  final String initialValue;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final _field = TextEditingController(text: widget.initialValue);

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: TextField(
      controller: _field,
      autofocus: true,
      maxLength: 120,
      decoration: InputDecoration(labelText: widget.label),
      onSubmitted: (value) => Navigator.pop(context, value),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _field.text),
        child: const Text('Rename'),
      ),
    ],
  );
}
