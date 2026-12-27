import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../library/library.dart';
import 'reader_screen.dart';
import 'series_screen.dart';
import 'theme.dart';
import 'widgets.dart';

class LibraryScreen extends StatelessWidget {
  const LibraryScreen(this.controller, {super.key, required this.onDiscover});

  final AppController controller;
  final VoidCallback onDiscover;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final shelf = controller.library.shelf;
      final localName = controller.library.localFolderName;
      return Scaffold(
        appBar: AppBar(
          title: const Text(
            'Panelist',
            style: TextStyle(fontWeight: FontWeight.w800, fontSize: 26),
          ),
          actions: [
            IconButton(
              tooltip: localName == null
                  ? 'Choose local folder'
                  : 'Local folder: $localName',
              icon: const Icon(Icons.folder_open_outlined),
              onPressed: () => _chooseLocalFolder(context, controller),
            ),
          ],
        ),
        body: shelf.isEmpty
            ? Notice(
                icon: Icons.auto_stories_outlined,
                message: 'Your shelf is empty.\nChoose a local manga folder to add series.',
                action: Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    FilledButton.icon(
                      onPressed: () => _chooseLocalFolder(context, controller),
                      icon: const Icon(Icons.folder_open_outlined),
                      label: const Text('Choose local folder'),
                    ),
                    OutlinedButton(
                      onPressed: onDiscover,
                      child: const Text('Discover series'),
                    ),
                  ],
                ),
              )
            : _shelf(shelf),
      );
    },
  );

  Widget _shelf(List<Series> shelf) {
    final current = shelf
        .where(
          (it) =>
              it.lastChapterUrl != null &&
              it.downloads.containsKey(it.lastChapterUrl),
        )
        .firstOrNull;
    return CustomScrollView(
      slivers: [
        if (current != null)
          SliverToBoxAdapter(child: _Continue(controller, current)),
        SliverPadding(
          padding: const EdgeInsets.all(16),
          sliver: SliverGrid.builder(
            gridDelegate: SeriesTile.grid,
            itemCount: shelf.length,
            itemBuilder: (context, index) {
              final series = shelf[index];
              final count = series.downloads.length;
              return SeriesTile(
                title: series.title,
                coverUrl: series.displayCoverUrl,
                subtitle: series.isLocal
                    ? 'Local • ${series.chapters.length} chapters'
                    : (count == 0 ? 'Saved' : '$count downloaded'),
                onTap: () => openSeries(
                  context,
                  controller,
                  series.url,
                  fromLibrary: true,
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

Future<void> _chooseLocalFolder(
  BuildContext context,
  AppController controller,
) async {
  final ok = await controller.chooseLocalFolder();
  if (!context.mounted) return;
  final problem = controller.problem;
  if (problem != null) {
    showProblem(context, problem);
  } else if (ok) {
    showProblem(context, 'Local library updated.');
  }
}

class _Continue extends StatelessWidget {
  const _Continue(this.controller, this.series);

  final AppController controller;
  final Series series;

  @override
  Widget build(BuildContext context) {
    final chapter = series.chapter(series.lastChapterUrl)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Card(
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => openReader(context, controller, series, chapter.url),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              spacing: 14,
              children: [
                SizedBox(
                  width: 56,
                  height: 82,
                  child: Cover(
                    url: series.displayCoverUrl,
                    title: series.title,
                    radius: 8,
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'CONTINUE READING',
                        style: TextStyle(
                          color: accent,
                          fontSize: 11,
                          letterSpacing: 1.2,
                        ),
                      ),
                      Text(
                        series.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      Text(
                        chapter.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: faint),
                      ),
                    ],
                  ),
                ),
                const Icon(Icons.play_circle_fill, color: accent, size: 36),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
