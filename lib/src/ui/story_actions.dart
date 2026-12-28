import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../library/library.dart';
import 'widgets.dart';

/// Existing story rename flow, shared by the story page and Library menu.
Future<void> renameStory(BuildContext context, AppController controller, Series series) async {
  final name = await showDialog<String>(
    context: context,
    builder: (_) => StoryRenameDialog(title: 'Rename story', label: 'Title', initialValue: series.title),
  );
  if (name == null || name.trim().isEmpty) return;
  final changed = await controller.renameSeries(series, name);
  if (!changed && context.mounted) {
    final problem = controller.problem;
    if (problem != null) showProblem(context, problem);
  }
}

/// Existing Change Cover flow, shared by the story page and Library menu.
Future<void> changeStoryCover(BuildContext context, AppController controller, Series series) async {
  final changed = await controller.chooseCover(series);
  if (!context.mounted || changed) return;
  final problem = controller.problem;
  if (problem != null) showProblem(context, problem);
}

/// Original rename dialog, kept identical for story and chapter renames.
class StoryRenameDialog extends StatefulWidget {
  const StoryRenameDialog({super.key, required this.title, required this.label, required this.initialValue});

  final String title;
  final String label;
  final String initialValue;

  @override
  State<StoryRenameDialog> createState() => _StoryRenameDialogState();
}

class _StoryRenameDialogState extends State<StoryRenameDialog> {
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
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(onPressed: () => Navigator.pop(context, _field.text), child: const Text('Rename')),
    ],
  );
}
