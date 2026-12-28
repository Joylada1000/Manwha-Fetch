import 'package:flutter/material.dart';

import '../app_controller.dart';
import 'theme.dart';
import 'widgets.dart';

/// Mandatory first-launch setup and replacement flow for the Main Download
/// Folder. Shown before Home whenever no accessible folder is configured.
class StorageOnboardingScreen extends StatelessWidget {
  const StorageOnboardingScreen(this.controller, {super.key});

  final AppController controller;

  bool get _replacing => controller.hasMainFolder;

  Future<void> _createNew(BuildContext context) async {
    if (controller.busy) return;
    final parent = await controller.pickSetupParentFolder();
    if (parent == null || !context.mounted) return;
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _FolderNameDialog(initialValue: 'Panelist'),
    );
    if (name == null || name.trim().isEmpty || !context.mounted) return;
    final ok = await controller.createMainFolderInParent(parent.uri, name);
    if (!context.mounted) return;
    if (!ok) {
      final problem = controller.problem;
      if (problem != null) showProblem(context, problem);
      return;
    }
    showProblem(
      context,
      'Main Download Folder set to “${controller.library.destinationName ?? 'folder'}”.',
    );
  }

  Future<void> _chooseExisting(BuildContext context) async {
    if (controller.busy) return;
    final ok = await controller.chooseMainFolder();
    if (!context.mounted) return;
    if (!ok) {
      final problem = controller.problem;
      if (problem != null) showProblem(context, problem);
      return;
    }
    showProblem(
      context,
      'Main Download Folder set to “${controller.library.destinationName ?? 'folder'}”.',
    );
  }

  Future<void> _checkAgain(BuildContext context) async {
    await controller.validateStorage();
    if (!context.mounted) return;
    if (controller.storageAccessible) {
      showProblem(context, 'Main Download Folder is accessible again.');
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final library = controller.library;
      final busy = controller.busy;
      final problem = controller.problem;
      final storageProblem = controller.storageProblem;
      return Scaffold(
        key: const ValueKey('storage-onboarding-page'),
        appBar: AppBar(
          title: Text(
            _replacing ? 'Replace download folder' : 'Welcome',
            style: const TextStyle(
              fontWeight: FontWeight.w800,
              fontSize: 24,
            ),
          ),
        ),
        body: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 16,
              children: [
                const Row(
                  spacing: 12,
                  children: [
                    Icon(Icons.folder_special_outlined, color: accent, size: 34),
                    Expanded(
                      child: Text(
                        'Set up your Main Download Folder',
                        style: TextStyle(
                          fontSize: 21,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ],
                ),
                Text(
                  _replacing
                      ? 'The folder previously chosen for downloads can no longer be used. '
                            'Your existing downloads were not deleted. Choose a replacement folder '
                            'to continue.'
                      : 'Choose where Panelist saves downloaded stories and chapters. '
                            'You can change this later in Settings.',
                  style: const TextStyle(color: faint, height: 1.4),
                ),
                if (_replacing && library.destinationName != null)
                  Card(
                    child: ListTile(
                      leading: const Icon(Icons.warning_amber_rounded, color: accent),
                      title: Text(library.destinationName!),
                      subtitle: Text(
                        storageProblem ??
                            'This folder is not accessible. Choose a replacement folder.',
                      ),
                    ),
                  ),
                if (problem != null)
                  Card(
                    key: const ValueKey('storage-setup-error'),
                    child: ListTile(
                      leading: const Icon(Icons.error_outline, color: Color(0xFFFF5D73)),
                      title: Text(problem),
                    ),
                  ),
                if (busy) const LinearProgressIndicator(),
                _optionCard(
                  key: const ValueKey('setup-create-folder'),
                  icon: Icons.create_new_folder_outlined,
                  title: 'Create a new folder',
                  subtitle: 'Choose a parent folder, then name your download folder.',
                  enabled: !busy,
                  onTap: () => _createNew(context),
                ),
                _optionCard(
                  key: const ValueKey('setup-choose-folder'),
                  icon: Icons.folder_open_outlined,
                  title: 'Choose an existing folder',
                  subtitle: 'Select a folder you already use on this device.',
                  enabled: !busy,
                  onTap: () => _chooseExisting(context),
                ),
                if (_replacing)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      onPressed: busy ? null : () => _checkAgain(context),
                      icon: const Icon(Icons.refresh),
                      label: const Text('Check folder again'),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    },
  );

  static Widget _optionCard({
    required Key key,
    required IconData icon,
    required String title,
    required String subtitle,
    required bool enabled,
    required VoidCallback onTap,
  }) => Card(
    key: key,
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: enabled ? onTap : null,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          spacing: 14,
          children: [
            Icon(icon, color: enabled ? accent : faint, size: 28),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 4,
                children: [
                  Text(
                    title,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  Text(
                    subtitle,
                    style: const TextStyle(color: faint, fontSize: 12.5),
                  ),
                ],
              ),
            ),
            Icon(Icons.chevron_right, color: enabled ? accent : faint),
          ],
        ),
      ),
    ),
  );
}

class _FolderNameDialog extends StatefulWidget {
  const _FolderNameDialog({required this.initialValue});

  final String initialValue;

  @override
  State<_FolderNameDialog> createState() => _FolderNameDialogState();
}

class _FolderNameDialogState extends State<_FolderNameDialog> {
  late final _field = TextEditingController(text: widget.initialValue);

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Create a new folder'),
    content: TextField(
      controller: _field,
      autofocus: true,
      maxLength: 80,
      decoration: const InputDecoration(labelText: 'Folder name'),
      onSubmitted: (value) => Navigator.pop(context, value),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _field.text),
        child: const Text('Create'),
      ),
    ],
  );
}
