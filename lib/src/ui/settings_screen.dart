import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../chapter.dart';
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
            _section('Downloads', [
              ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: const Text('Download folder'),
                subtitle: Text(library.destinationName ?? 'Not chosen'),
                onTap: controller.chooseFolder,
              ),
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
                onTap: () {
                  controller.pages.clear();
                  showProblem(context, 'Reading cache cleared.');
                },
              ),
            ]),
          ],
        );
      },
    ),
  );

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
