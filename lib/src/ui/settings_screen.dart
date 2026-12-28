import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../chapter.dart';
import '../compression.dart';
import '../manga_dex_language.dart';
import 'theme.dart';
import 'widgets.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen(this.controller, {super.key});

  final AppController controller;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Settings', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 26)),
    ),
    body: ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final library = controller.library;
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _section('Storage', [
              ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: const Text('Main Download Folder'),
                subtitle: Text(
                  '${library.destinationName ?? 'Not chosen'}\n'
                  '${controller.storageAccessible ? 'Accessible' : (controller.storageChecked ? 'Unavailable' : 'Not checked')}',
                ),
                isThreeLine: true,
              ),
              ListTile(
                leading: const Icon(Icons.drive_file_move_outline),
                title: const Text('Change Main Download Folder'),
                subtitle: const Text('Existing downloads are not moved or deleted'),
                enabled: !controller.busy,
                onTap: () async {
                  final ok = await controller.chooseMainFolder();
                  if (!context.mounted) return;
                  final problem = controller.problem;
                  if (!ok) {
                    if (problem != null) showProblem(context, problem);
                    return;
                  }
                  showProblem(
                    context,
                    'Main Download Folder changed. Existing downloads were not moved.',
                  );
                },
              ),
              ListTile(
                leading: const Icon(Icons.fact_check_outlined),
                title: const Text('Validate folder access'),
                enabled: !controller.busy,
                onTap: () async {
                  await controller.validateStorage();
                  if (!context.mounted) return;
                  if (controller.storageAccessible) {
                    showProblem(context, 'Main Download Folder is accessible.');
                  } else {
                    showProblem(
                      context,
                      controller.storageProblem ??
                          'The Main Download Folder is not accessible.',
                    );
                  }
                },
              ),
              if (controller.canOpenMainFolder)
                ListTile(
                  leading: const Icon(Icons.open_in_new),
                  title: const Text('Open folder'),
                  subtitle: Text(library.destinationName ?? 'Main Download Folder'),
                  onTap: () async {
                    final opened = await controller.openMainFolder();
                    if (!context.mounted) return;
                    if (!opened) {
                      showProblem(
                        context,
                        controller.storageProblem ??
                            'Could not open the folder in a file manager.',
                      );
                    }
                  },
                ),
            ]),
            _section('Downloads', [
              ListTile(
                leading: const Icon(Icons.description_outlined),
                title: const Text('File format'),
                trailing: SegmentedButton<ChapterOutputFormat>(
                  showSelectedIcon: false,
                  segments: [
                    for (final it in ChapterOutputFormat.values) ButtonSegment(value: it, label: Text(it.label)),
                  ],
                  selected: {library.format},
                  onSelectionChanged: (value) => controller.settingsChanged((it) => it.format = value.single),
                ),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.wifi),
                title: const Text('Wi-Fi only'),
                subtitle: const Text('For downloads added from now on'),
                value: library.wifiOnly,
                onChanged: (value) => controller.settingsChanged((it) => it.wifiOnly = value),
              ),
            ]),
            _section('Compression', [
              for (final mode in CompressionMode.values)
                ListTile(
                  leading: Icon(
                    mode == library.compressionMode ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                    color: mode == library.compressionMode ? accent : faint,
                  ),
                  title: Text(mode.label),
                  subtitle: Text(_compressionHint(mode)),
                  selected: mode == library.compressionMode,
                  trailing: mode == library.compressionMode ? const Icon(Icons.check, color: accent) : null,
                  onTap: () => controller.settingsChanged((it) => it.compressionMode = mode),
                ),
            ]),
            _section('Local library', [
              ListTile(
                leading: const Icon(Icons.folder_open_outlined),
                title: const Text('Local manga folder'),
                subtitle: Text(
                  library.localFolderName == null
                      ? 'Not chosen — use Manga Title/cover.jpg + Chapter 001.cbz'
                      : '${library.localFolderName} — Manga Title/cover.jpg + Chapter 001.cbz',
                ),
                onTap: () async {
                  final ok = await controller.chooseLocalFolder();
                  if (!context.mounted) return;
                  final problem = controller.problem;
                  if (problem != null) {
                    showProblem(context, problem);
                  } else if (ok) {
                    showProblem(context, 'Local library updated.');
                  }
                },
              ),
            ]),
            _section('Parallel downloads', [
              _number('Series at once', 'The rest wait in the queue', library.seriesAtOnce, [1, 2, 3], (value) {
                controller.settingsChanged((it) => it.seriesAtOnce = value);
              }),
              _number('Chapters at once', 'Per series', library.chapterConcurrency, [1, 2, 3, 4], (value) {
                controller.settingsChanged((it) => it.chapterConcurrency = value);
              }),
              _number(
                'Pages at once',
                'Per chapter. Lower it if a site rate limits',
                library.pagesAtOnce,
                [2, 4, 6, 8, 10],
                (value) {
                  controller.settingsChanged((it) => it.pagesAtOnce = value);
                },
              ),
            ]),
            _section('Reader', [
              SwitchListTile(
                secondary: const Icon(Icons.auto_stories_outlined),
                title: const Text('One page at a time'),
                subtitle: const Text('Off: continuous scroll'),
                value: library.pagedReader,
                onChanged: (value) => controller.settingsChanged((it) => it.pagedReader = value),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.swipe_left_outlined),
                title: const Text('Right to left'),
                subtitle: const Text('Page order in one-page mode'),
                value: library.rightToLeft,
                onChanged: (value) => controller.settingsChanged((it) => it.rightToLeft = value),
              ),
              ListTile(
                leading: const Icon(Icons.cleaning_services_outlined),
                title: const Text('Clear reading cache'),
                subtitle: const Text('Downloaded files are kept'),
                onTap: () async {
                  await controller.pages.clear();
                  if (!context.mounted) return;
                  showProblem(context, 'Reading cache cleared.');
                },
              ),
            ]),
            _section('MangaDex', [
              ListTile(
                title: const Text('Chapter language'),
                subtitle: const Text('For new searches and series'),
                trailing: DropdownButton<MangaDexLanguage>(
                  value: library.mangaDexLanguage,
                  underline: const SizedBox.shrink(),
                  items: [
                    for (final language in MangaDexLanguage.values)
                      DropdownMenuItem(value: language, child: Text(language.label)),
                  ],
                  onChanged: (language) {
                    if (language != null) controller.settingsChanged((it) => it.mangaDexLanguage = language);
                  },
                ),
              ),
            ]),
            _section('About', [
              ListTile(
                leading: const Icon(Icons.info_outline),
                title: const Text('App version'),
                subtitle: Text(controller.appVersion),
              ),
            ]),
          ],
        );
      },
    ),
  );

  static String _compressionHint(CompressionMode mode) => switch (mode) {
    CompressionMode.original => 'Keep original image files and quality. No WebP conversion.',
    CompressionMode.webp => 'Automatically compress CBZ pages to lossy WebP, quality 80, original dimensions.',
  };

  static Widget _section(String title, List<Widget> children) => Padding(
    padding: const EdgeInsets.only(bottom: 20),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Text(
            title,
            style: const TextStyle(color: accent, fontWeight: FontWeight.w700),
          ),
        ),
        Card(
          clipBehavior: Clip.antiAlias,
          child: Column(children: children),
        ),
      ],
    ),
  );

  static Widget _number(String title, String hint, int value, List<int> choices, ValueChanged<int> onChanged) =>
      ListTile(
        title: Text(title),
        subtitle: Text(hint),
        trailing: DropdownButton<int>(
          value: choices.contains(value) ? value : choices.last,
          underline: const SizedBox.shrink(),
          items: [for (final it in choices) DropdownMenuItem(value: it, child: Text('$it'))],
          onChanged: (next) => onChanged(next!),
        ),
      );
}
