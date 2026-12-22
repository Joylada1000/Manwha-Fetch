import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../batch_model.dart';
import 'theme.dart';
import 'widgets.dart';

class DownloadsScreen extends StatelessWidget {
  const DownloadsScreen(this.controller, {super.key});

  final AppController controller;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) => Scaffold(
      appBar: AppBar(
        title: const Text('Downloads', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 26)),
        actions: [
          if (controller.batches.any((it) => !it.ownsActiveSlot))
            TextButton(onPressed: controller.clearFinished, child: const Text('Clear finished')),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (controller.problem case final problem?)
            Card(
              child: ListTile(leading: const Icon(Icons.error_outline), title: Text(problem)),
            ),
          if (controller.batches.isEmpty) const Notice(icon: Icons.download_outlined, message: 'Nothing in the queue.'),
          for (final batch in controller.batches)
            Padding(key: ValueKey(batch.batchId), padding: const EdgeInsets.only(bottom: 12), child: _card(batch)),
        ],
      ),
    ),
  );

  /// Which chapters this card is about.
  static String _range(BatchManifest batch) {
    String label(BatchChapterRecord it) => it.number ?? it.title;
    final first = label(batch.chapters.first);
    final last = label(batch.chapters.last);
    return first == last ? 'ch. $first' : 'ch. $first–$last';
  }

  Widget _card(BatchManifest batch) {
    final total = batch.chapters.length;
    final done = batch.chapters.where((it) => it.state == ChapterRunState.complete).length;
    final title = switch (batch.state) {
      BatchState.complete => 'Complete',
      BatchState.failed => 'Failed',
      BatchState.cancelled => 'Cancelled',
      BatchState.interrupted => 'Interrupted',
      BatchState.scheduleFailed => 'Could not be scheduled',
      BatchState.retryPreparing => 'Preparing retry…',
      BatchState.schedulePending || BatchState.scheduled => batch.error == null ? 'Queued' : 'Will retry shortly',
      BatchState.running => 'Downloading',
    };
    return Card(
      clipBehavior: Clip.antiAlias,
      child: ExpansionTile(
        shape: const Border(),
        title: Text(batch.storyName ?? batch.storyUrl, style: const TextStyle(fontWeight: FontWeight.w700)),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            Text('$title • $done of $total chapters • ${_range(batch)}', style: const TextStyle(color: faint)),
            LinearProgressIndicator(value: done / total, borderRadius: BorderRadius.circular(4)),
            if (batch.error case final error?) Text(error, style: const TextStyle(color: faint, fontSize: 12)),
          ],
        ),
        trailing: batch.ownsActiveSlot
            ? IconButton(
                tooltip: 'Cancel',
                icon: const Icon(Icons.close),
                onPressed: controller.busy ? null : () => controller.cancel(batch.batchId),
              )
            : batch.state.canRetry
            ? IconButton(
                tooltip: 'Retry',
                icon: const Icon(Icons.refresh, color: accent),
                onPressed: controller.busy ? null : () => controller.retry(batch.batchId),
              )
            : const Icon(Icons.check_circle, color: accent),
        children: [
          for (final chapter in batch.chapters)
            ListTile(
              dense: true,
              title: Text(chapter.title),
              subtitle: chapter.error == null ? null : Text(chapter.error!, style: const TextStyle(color: faint)),
              trailing: switch (chapter.state) {
                ChapterRunState.complete => const Icon(Icons.check, color: accent),
                ChapterRunState.failed => const Icon(Icons.error_outline),
                ChapterRunState.cancelled => const Icon(Icons.block, color: faint),
                _ => Text(
                  chapter.totalPages == null || chapter.state != ChapterRunState.downloading
                      ? chapter.state.name
                      : '${chapter.pagesCompleted}/${chapter.totalPages}',
                  style: const TextStyle(color: faint),
                ),
              },
            ),
        ],
      ),
    );
  }
}
