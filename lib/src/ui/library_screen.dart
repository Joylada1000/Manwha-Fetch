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
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Panelist', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 26)),
    ),
    body: ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final shelf = controller.library.shelf;
        if (shelf.isEmpty) {
          return Notice(
            icon: Icons.auto_stories_outlined,
            message: 'Your shelf is empty.\nFind a series to download and read offline.',
            action: FilledButton(onPressed: onDiscover, child: const Text('Discover series')),
          );
        }
        final current = shelf
            .where((it) => it.lastChapterUrl != null && it.downloads.containsKey(it.lastChapterUrl))
            .firstOrNull;
        return CustomScrollView(
          slivers: [
            if (current != null) SliverToBoxAdapter(child: _Continue(controller, current)),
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
                    coverUrl: series.coverUrl,
                    subtitle: count == 0 ? 'Saved' : '$count downloaded',
                    onTap: () => openSeries(context, controller, series.url),
                  );
                },
              ),
            ),
          ],
        );
      },
    ),
  );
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
                  child: Cover(url: series.coverUrl, title: series.title, radius: 8),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('CONTINUE READING', style: TextStyle(color: accent, fontSize: 11, letterSpacing: 1.2)),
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
