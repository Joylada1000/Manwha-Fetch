import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../failures.dart';
import 'discover_screen.dart';
import 'downloads_screen.dart';
import 'library_screen.dart';
import 'loading_screen.dart';
import 'settings_screen.dart';
import 'storage_onboarding_screen.dart';
import 'theme.dart';

class PanelistApp extends StatelessWidget {
  const PanelistApp({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Panelist',
    theme: appTheme,
    debugShowCheckedModeBanner: false,
    home: PanelistRoot(controller: controller),
  );
}

/// Shows mandatory storage onboarding until an accessible Main Download
/// Folder is configured, then the main Home shell.
class PanelistRoot extends StatefulWidget {
  const PanelistRoot({super.key, required this.controller});

  final AppController controller;

  @override
  State<PanelistRoot> createState() => _PanelistRootState();
}

class _PanelistRootState extends State<PanelistRoot> {
  @override
  void initState() {
    super.initState();
    _validateIfNeeded();
  }

  @override
  void didUpdateWidget(covariant PanelistRoot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) _validateIfNeeded();
  }

  void _validateIfNeeded() {
    if (!widget.controller.storageChecked) {
      // Validation updates the controller and rebuilds the gate.
      Future<void>.microtask(widget.controller.validateStorage);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final controller = widget.controller;
      if (!controller.storageChecked) {
        return const LoadingScreen(key: ValueKey('storage-checking'));
      }
      if (controller.needsStorageSetup) {
        return StorageOnboardingScreen(
          key: const ValueKey('storage-onboarding'),
          controller,
        );
      }
      return PanelistHome(key: const ValueKey('home'), controller: controller);
    },
  );
}

/// Runs app initialization behind the loading screen, then crossfades into
/// the main shell with no blank intermediate frame.
class PanelistBootstrap extends StatefulWidget {
  const PanelistBootstrap({super.key, required this.initialize});

  final Future<AppController> Function() initialize;

  @override
  State<PanelistBootstrap> createState() => _PanelistBootstrapState();
}

class _PanelistBootstrapState extends State<PanelistBootstrap> {
  AppController? _controller;
  String? _error;
  var _attempt = 0;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    final attempt = ++_attempt;
    try {
      final controller = await widget.initialize();
      if (!mounted || attempt != _attempt) {
        controller.dispose();
        return;
      }
      setState(() => _controller = controller);
    } catch (failure) {
      if (!mounted || attempt != _attempt) return;
      setState(
        () => _error =
            failureMessage(failure) ??
            'Something went wrong while starting Panelist.',
      );
    }
  }

  void _retry() {
    setState(() {
      _error = null;
      _controller = null;
    });
    _start();
  }

  @override
  void dispose() {
    _attempt++;
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Panelist',
    theme: appTheme,
    debugShowCheckedModeBanner: false,
    home: Builder(
      builder: (context) {
        final reduced = MediaQuery.disableAnimationsOf(context);
        return AnimatedSwitcher(
          duration: reduced ? Duration.zero : const Duration(milliseconds: 420),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          layoutBuilder: (current, previous) => Stack(
            fit: StackFit.expand,
            children: [...previous, ?current],
          ),
          transitionBuilder: (child, animation) {
            if (reduced) return child;
            final curved = CurvedAnimation(
              parent: animation,
              curve: Curves.easeOutCubic,
              reverseCurve: Curves.easeInCubic,
            );
            return FadeTransition(
              opacity: curved,
              child: ScaleTransition(
                scale: Tween(begin: 0.988, end: 1.0).animate(curved),
                child: child,
              ),
            );
          },
          child: switch (_controller) {
            final controller? => PanelistRoot(
              key: const ValueKey('root'),
              controller: controller,
            ),
            _ => LoadingScreen(
              key: const ValueKey('loading'),
              error: _error,
              onRetry: _error == null ? null : _retry,
            ),
          },
        );
      },
    ),
  );
}

class PanelistHome extends StatefulWidget {
  const PanelistHome({super.key, required this.controller});

  final AppController controller;

  @override
  State<PanelistHome> createState() => _PanelistHomeState();
}

class _PanelistHomeState extends State<PanelistHome>
    with WidgetsBindingObserver {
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
