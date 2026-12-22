import 'package:flutter/material.dart';

import '../app_controller.dart';
import 'discover_screen.dart';
import 'downloads_screen.dart';
import 'library_screen.dart';
import 'settings_screen.dart';
import 'theme.dart';

class PanelistApp extends StatelessWidget {
  const PanelistApp({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) =>
      MaterialApp(title: 'Panelist', theme: appTheme, debugShowCheckedModeBanner: false, home: _Shell(controller));
}

class _Shell extends StatefulWidget {
  const _Shell(this.controller);

  final AppController controller;

  @override
  State<_Shell> createState() => _ShellState();
}

class _ShellState extends State<_Shell> with WidgetsBindingObserver {
  var _tab = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) widget.controller.refresh();
    if (state == AppLifecycleState.paused) widget.controller.pause();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return Scaffold(
      body: IndexedStack(
        index: _tab,
        children: [
          LibraryScreen(controller, onDiscover: () => setState(() => _tab = 1)),
          DiscoverScreen(controller),
          DownloadsScreen(controller),
          SettingsScreen(controller),
        ],
      ),
      bottomNavigationBar: ListenableBuilder(
        listenable: controller,
        builder: (context, _) => NavigationBar(
          selectedIndex: _tab,
          onDestinationSelected: (tab) => setState(() => _tab = tab),
          destinations: [
            const NavigationDestination(
              icon: Icon(Icons.auto_stories_outlined),
              selectedIcon: Icon(Icons.auto_stories),
              label: 'Library',
            ),
            const NavigationDestination(
              icon: Icon(Icons.explore_outlined),
              selectedIcon: Icon(Icons.explore),
              label: 'Discover',
            ),
            NavigationDestination(
              icon: Badge.count(
                count: controller.activeCount,
                isLabelVisible: controller.activeCount > 0,
                child: const Icon(Icons.download_outlined),
              ),
              selectedIcon: const Icon(Icons.download),
              label: 'Downloads',
            ),
            const NavigationDestination(
              icon: Icon(Icons.settings_outlined),
              selectedIcon: Icon(Icons.settings),
              label: 'Settings',
            ),
          ],
        ),
      ),
    );
  }
}
