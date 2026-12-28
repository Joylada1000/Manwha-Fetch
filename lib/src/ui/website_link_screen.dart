import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../library/chapter_availability.dart';
import '../library/library.dart';
import '../manga_dex_language.dart';
import '../manga_site_catalog.dart';
import 'discover_screen.dart';
import 'theme.dart';
import 'widgets.dart';

Future<void> openLinkedWebsite(BuildContext context, AppController controller, String seriesUrl) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => LinkedWebsiteScreen(controller, seriesUrl)));

/// Library menu entry point. Unlinked stories go to Discovery; linked stories
/// open their chapter manager directly.
Future<void> openWebsiteLinkFlow(BuildContext context, AppController controller, String seriesUrl) async {
  final series = controller.library.series[seriesUrl];
  if (series == null) return;
  if (series.websiteLink != null) {
    await openLinkedWebsite(context, controller, seriesUrl);
    return;
  }
  final ok = await chooseAndLinkWebsite(context, controller, seriesUrl);
  if (ok && context.mounted) {
    await openLinkedWebsite(context, controller, seriesUrl);
  }
}

Future<bool> chooseAndLinkWebsite(BuildContext context, AppController controller, String seriesUrl) async {
  final series = controller.library.series[seriesUrl];
  if (series == null) return false;
  final hit = await Navigator.of(context).push<DiscoverHit>(
    MaterialPageRoute<DiscoverHit>(
      builder: (_) => DiscoverScreen(controller, linkStoryUrl: series.url, linkStoryTitle: series.title),
    ),
  );
  if (hit == null || !context.mounted) return false;
  return _confirmAndLink(context, controller, seriesUrl, hit);
}

Future<bool> _confirmAndLink(BuildContext context, AppController controller, String seriesUrl, DiscoverHit hit) async {
  final series = controller.library.series[seriesUrl];
  if (series == null) return false;
  final existing = series.websiteLink;
  final host = Uri.tryParse(hit.url)?.host ?? hit.url;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Link this website?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10,
        children: [
          Text('Link “${series.title}” to “${hit.title}” on $host?'),
          if (existing != null)
            Text(
              'This replaces the current link to “${existing.title}”. Manual '
              'chapter marks and downloaded files are kept.',
              style: const TextStyle(color: faint, fontSize: 13),
            ),
          const Text(
            'Only chapters you mark as downloaded will count. Nothing is '
            'marked automatically.',
            style: TextStyle(color: faint, fontSize: 13),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancel')),
        FilledButton(
          key: const ValueKey('confirm-link-website'),
          onPressed: () => Navigator.pop(dialogContext, true),
          child: const Text('Link Website'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return false;
  final ok = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _LinkProgress(() => controller.linkWebsite(seriesUrl, hit.url)),
  );
  if (ok == true) return true;
  if (context.mounted) {
    final problem = controller.problem;
    if (problem != null) showProblem(context, problem);
  }
  return false;
}

class _LinkProgress extends StatefulWidget {
  const _LinkProgress(this.run);

  final Future<bool> Function() run;

  @override
  State<_LinkProgress> createState() => _LinkProgressState();
}

class _LinkProgressState extends State<_LinkProgress> {
  @override
  void initState() {
    super.initState();
    Future<void>.microtask(() async {
      final ok = await widget.run();
      if (mounted) Navigator.of(context).pop(ok);
    });
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: AlertDialog(
      key: const ValueKey('link-progress'),
      content: const Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 16,
        children: [
          SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)),
          Flexible(child: Text('Saving link and loading chapters…')),
        ],
      ),
    ),
  );
}

class LinkedWebsiteScreen extends StatefulWidget {
  const LinkedWebsiteScreen(this.controller, this.seriesUrl, {super.key});

  final AppController controller;
  final String seriesUrl;

  @override
  State<LinkedWebsiteScreen> createState() => _LinkedWebsiteScreenState();
}

class _LinkedWebsiteScreenState extends State<LinkedWebsiteScreen> {
  final _selected = <String>{};
  final _saved = <String>{};
  String? _selectionKey;
  var _busy = false;

  AppController get _controller => widget.controller;

  void _syncSelection(Series series) {
    final link = series.websiteLink;
    if (link == null) {
      _selectionKey = null;
      _selected.clear();
      _saved.clear();
      return;
    }
    final key = '${link.source}|${link.storyId}';
    if (_selectionKey == key) return;
    _selectionKey = key;
    _selected
      ..clear()
      ..addAll([
        for (final mark in currentLinkMarks(series))
          if (mark.chapterId.isNotEmpty) mark.chapterId,
      ]);
    _saved
      ..clear()
      ..addAll(_selected);
  }

  bool get _dirty => _selected.length != _saved.length || !_selected.containsAll(_saved);

  Future<void> _save() async {
    if (_busy) return;
    setState(() => _busy = true);
    final ok = await _controller.saveManualChapterMarks(widget.seriesUrl, Set<String>.from(_selected));
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (ok) {
        _saved
          ..clear()
          ..addAll(_selected);
      }
    });
    if (ok) {
      showProblem(context, 'Downloaded chapter marks saved.');
    } else {
      final problem = _controller.problem;
      if (problem != null) showProblem(context, problem);
    }
  }

  Future<void> _refresh() async {
    if (_busy) return;
    setState(() => _busy = true);
    final ok = await _controller.refreshWebsiteLink(widget.seriesUrl);
    if (!mounted) return;
    setState(() => _busy = false);
    if (!ok) {
      final problem = _controller.problem;
      if (problem != null) showProblem(context, problem);
    }
  }

  Future<void> _markUpdatesSeen() async {
    if (_busy) return;
    setState(() => _busy = true);
    await _controller.acknowledgeWebsiteUpdates(widget.seriesUrl);
    if (!mounted) return;
    setState(() => _busy = false);
    final problem = _controller.problem;
    if (problem != null) showProblem(context, problem);
  }

  Future<void> _changeWebsite() async {
    if (_busy) return;
    setState(() => _busy = true);
    final ok = await chooseAndLinkWebsite(context, _controller, widget.seriesUrl);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (ok) _selectionKey = null;
    });
  }

  Future<void> _unlink() async {
    if (_busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Unlink website?'),
        content: const Text(
          'The website relationship is removed. Manual downloaded marks and '
          'existing downloaded chapters are kept.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancel')),
          TextButton(
            key: const ValueKey('confirm-unlink-website'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Unlink'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    final ok = await _controller.unlinkWebsite(widget.seriesUrl);
    if (!mounted) return;
    if (!ok) {
      setState(() => _busy = false);
      final problem = _controller.problem;
      if (problem != null) showProblem(context, problem);
      return;
    }
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _controller,
    builder: (context, _) {
      final series = _controller.library.series[widget.seriesUrl];
      if (series == null) {
        return Scaffold(
          appBar: AppBar(title: const Text('Linked Website')),
          body: const Notice(icon: Icons.link_off, message: 'This library story is no longer available.'),
        );
      }
      _syncSelection(series);
      final link = series.websiteLink;
      if (link == null) {
        return Scaffold(
          appBar: AppBar(title: const Text('Linked Website')),
          body: Notice(
            icon: Icons.link_off,
            message: 'No website is linked to this story.',
            action: FilledButton.icon(
              onPressed: _busy ? null : _changeWebsite,
              icon: const Icon(Icons.link),
              label: const Text('Link Website'),
            ),
          ),
        );
      }
      final options = linkedChapterOptions(series);
      final dirty = _dirty;
      final sourceLabel = link.mangaSource?.displayName ?? link.source;
      return Scaffold(
        appBar: AppBar(title: const Text('Linked Website')),
        body: CustomScrollView(
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 8,
                  children: [
                    Text(series.title, style: const TextStyle(fontSize: 14, color: faint)),
                    Text(link.title, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
                    Text(
                      '$sourceLabel • ${Uri.tryParse(link.url)?.host ?? link.url}'
                      ' • Checked ${_formatTimestamp(link.lastCheckedAt)}',
                      style: const TextStyle(color: faint, fontSize: 12),
                    ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        OutlinedButton.icon(
                          key: const ValueKey('refresh-linked-website'),
                          onPressed: _busy ? null : _refresh,
                          icon: const Icon(Icons.refresh, size: 18),
                          label: const Text('Refresh chapters'),
                        ),
                        TextButton.icon(
                          key: const ValueKey('change-linked-website'),
                          onPressed: _busy ? null : _changeWebsite,
                          icon: const Icon(Icons.swap_horiz, size: 18),
                          label: const Text('Change website'),
                        ),
                        if (link.newChapterIds.isNotEmpty)
                          TextButton.icon(
                            key: const ValueKey('seen-linked-updates'),
                            onPressed: _busy ? null : _markUpdatesSeen,
                            icon: const Icon(Icons.done_all, size: 18),
                            label: Text(
                              'Mark ${link.newChapterIds.length} update'
                              '${link.newChapterIds.length == 1 ? '' : 's'} seen',
                            ),
                          ),
                        TextButton.icon(
                          key: const ValueKey('unlink-website'),
                          onPressed: _busy ? null : _unlink,
                          style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
                          icon: const Icon(Icons.link_off, size: 18),
                          label: const Text('Unlink'),
                        ),
                      ],
                    ),
                    if (_busy) const Padding(padding: EdgeInsets.only(top: 4), child: LinearProgressIndicator()),
                  ],
                ),
              ),
            ),
            if (options.isEmpty)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: Notice(
                  icon: Icons.list_alt_outlined,
                  message:
                      'This website entry returned no chapters.\nRefresh or '
                      'choose another entry.',
                ),
              )
            else ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  child: Text(
                    '${options.length} chapters on website • '
                    '${_selected.length} marked manually',
                    style: const TextStyle(color: faint, fontSize: 12),
                  ),
                ),
              ),
              SliverList.builder(
                itemCount: options.length,
                itemBuilder: (context, index) => _optionRow(context, options[index]),
              ),
              const SliverToBoxAdapter(child: SizedBox(height: 24)),
            ],
          ],
        ),
        bottomNavigationBar: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: FilledButton.icon(
              key: const ValueKey('save-manual-chapters'),
              onPressed: _busy || !dirty ? null : _save,
              icon: const Icon(Icons.save_outlined),
              label: Text(dirty ? 'Save downloaded chapters (${_selected.length})' : 'Downloaded chapters saved'),
            ),
          ),
        ),
      );
    },
  );

  Widget _optionRow(BuildContext context, LinkedChapterOption option) {
    final id = option.chapter.chapterId;
    final checked = option.fileAvailable || _selected.contains(id);
    final details = [
      option.chapter.number?.toPlainString() ?? 'Special',
      if (option.chapter.language case final code?) mangaDexLanguageLabel(code),
      ...option.chapter.groups,
      if (option.fileAvailable) 'Downloaded',
      if (option.manuallyMarked) 'Marked manually',
      if (option.isNew) 'New on website',
      if (option.orphanMark) 'No longer listed on website',
    ].join(' • ');
    final reduced = MediaQuery.disableAnimationsOf(context);
    return AnimatedContainer(
      duration: reduced ? Duration.zero : const Duration(milliseconds: 150),
      curve: Curves.easeOutCubic,
      color: checked ? accent.withValues(alpha: 0.08) : Colors.transparent,
      child: Material(
        color: Colors.transparent,
        child: CheckboxListTile(
          key: ValueKey('linked-chapter-$id'),
          value: checked,
          onChanged: option.fileAvailable || _busy
              ? null
              : (value) => setState(() {
                  if (value == true) {
                    _selected.add(id);
                  } else {
                    _selected.remove(id);
                  }
                }),
          controlAffinity: ListTileControlAffinity.leading,
          title: Text(option.chapter.title.trim().isEmpty ? 'Chapter' : option.chapter.title),
          subtitle: Text(details, style: const TextStyle(color: faint, fontSize: 12)),
          secondary: option.isNew
              ? const DecoratedBox(
                  decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
                  child: SizedBox(width: 8, height: 8),
                )
              : option.fileAvailable
              ? const Icon(Icons.offline_pin, color: accent, size: 20)
              : null,
        ),
      ),
    );
  }
}

String _formatTimestamp(int milliseconds) {
  if (milliseconds <= 0) return 'never';
  final time = DateTime.fromMillisecondsSinceEpoch(milliseconds);
  String two(int value) => value.toString().padLeft(2, '0');
  return '${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}:${two(time.minute)}';
}
