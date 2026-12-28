import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'theme.dart';

/// First frame shown while the engine, library and scheduler initialize.
class LoadingScreen extends StatefulWidget {
  const LoadingScreen({
    super.key,
    this.error,
    this.onRetry,
    this.slowAfter = const Duration(seconds: 3),
  });

  final String? error;
  final VoidCallback? onRetry;
  final Duration slowAfter;

  @override
  State<LoadingScreen> createState() => _LoadingScreenState();
}

class _LoadingScreenState extends State<LoadingScreen>
    with TickerProviderStateMixin {
  late final AnimationController _entrance;
  late final AnimationController _pulse;
  Timer? _slowTimer;
  var _slow = false;
  var _started = false;
  var _reduced = false;

  @override
  void initState() {
    super.initState();
    _entrance = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1350),
    );
    _slowTimer = Timer(widget.slowAfter, () {
      if (mounted) setState(() => _slow = true);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = MediaQuery.disableAnimationsOf(context);
    if (_started && reduced == _reduced) return;
    _started = true;
    _reduced = reduced;
    if (reduced) {
      _entrance.value = 1;
      _pulse.value = 0.35;
    } else {
      _entrance.forward(from: 0);
      if (widget.error == null) _pulse.repeat();
    }
  }

  @override
  void didUpdateWidget(covariant LoadingScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_reduced) return;
    if (widget.error == null) {
      if (!_pulse.isAnimating) _pulse.repeat();
    } else {
      _pulse.stop();
    }
  }

  @override
  void dispose() {
    _slowTimer?.cancel();
    _entrance.dispose();
    _pulse.dispose();
    super.dispose();
  }

  Animation<double> _interval(double begin, double end) => CurvedAnimation(
    parent: _entrance,
    curve: Interval(begin, end, curve: Curves.easeOutCubic),
  );

  @override
  Widget build(BuildContext context) {
    final error = widget.error;
    final logoIn = _interval(0, 0.62);
    final titleIn = _interval(0.24, 0.82);
    final loaderIn = _interval(0.48, 1);

    return Scaffold(
      key: const ValueKey('loading-screen'),
      backgroundColor: ink,
      body: Stack(
        fit: StackFit.expand,
        children: [
          const _Backdrop(),
          SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 32,
                  vertical: 24,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    FadeTransition(
                      opacity: logoIn,
                      child: ScaleTransition(
                        scale: Tween(begin: 0.88, end: 1.0).animate(logoIn),
                        child: const _LogoMark(),
                      ),
                    ),
                    const SizedBox(height: 22),
                    FadeTransition(
                      opacity: titleIn,
                      child: SlideTransition(
                        position: Tween(
                          begin: const Offset(0, 0.22),
                          end: Offset.zero,
                        ).animate(titleIn),
                        child: const Text(
                          'Panelist',
                          style: TextStyle(
                            color: text,
                            fontSize: 24,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.4,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 34),
                    FadeTransition(
                      opacity: error == null ? loaderIn : titleIn,
                      child: error == null
                          ? _LoadingStatus(
                              pulse: _pulse,
                              reduced: _reduced,
                              slow: _slow,
                            )
                          : _ErrorStatus(
                              message: error,
                              onRetry: widget.onRetry,
                            ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Backdrop extends StatelessWidget {
  const _Backdrop();

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [ink, Color(0xFF0C0D11)],
        ),
      ),
      child: Center(
        child: IgnorePointer(
          child: Container(
            width: 320,
            height: 320,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [
                  accent.withValues(alpha: 0.085),
                  accent.withValues(alpha: 0),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LogoMark extends StatelessWidget {
  const _LogoMark();

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: 'Panelist logo',
      image: true,
      child: SizedBox(
        key: const ValueKey('loading-logo'),
        width: 88,
        height: 88,
        child: Image.asset(
          'assets/panelist.png',
          width: 88,
          height: 88,
          fit: BoxFit.contain,
          filterQuality: FilterQuality.medium,
          excludeFromSemantics: true,
        ),
      ),
    );
  }
}

class _LoadingStatus extends StatelessWidget {
  const _LoadingStatus({
    required this.pulse,
    required this.reduced,
    required this.slow,
  });

  final AnimationController pulse;
  final bool reduced;
  final bool slow;

  @override
  Widget build(BuildContext context) {
    final message = slow
        ? 'Still getting things ready'
        : 'Opening your library';
    return Column(
      key: const ValueKey('loading-status'),
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          key: const ValueKey('loading-indicator'),
          width: 30,
          height: 26,
          child: RepaintBoundary(
            child: AnimatedBuilder(
              animation: pulse,
              builder: (context, _) => CustomPaint(
                painter: _PanelPulsePainter(
                  progress: reduced ? 0.35 : pulse.value,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 18),
        AnimatedSwitcher(
          duration: reduced ? Duration.zero : const Duration(milliseconds: 320),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (child, animation) => FadeTransition(
            opacity: animation,
            child: SlideTransition(
              position: Tween(
                begin: const Offset(0, 0.25),
                end: Offset.zero,
              ).animate(animation),
              child: child,
            ),
          ),
          child: Text(
            message,
            key: ValueKey(message),
            style: const TextStyle(
              color: faint,
              fontSize: 13.5,
              fontWeight: FontWeight.w500,
              letterSpacing: 0.2,
            ),
          ),
        ),
      ],
    );
  }
}

class _PanelPulsePainter extends CustomPainter {
  const _PanelPulsePainter({required this.progress});

  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    const barWidth = 4.0;
    const gap = 6.0;
    const totalWidth = barWidth * 3 + gap * 2;
    final left = (size.width - totalWidth) / 2;
    final centerY = size.height / 2;

    for (var i = 0; i < 3; i++) {
      final phase = (progress + i * 0.17) % 1.0;
      final wave = 0.5 - 0.5 * math.cos(phase * math.pi * 2);
      final height = 8 + 15 * wave;
      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(
          left + i * (barWidth + gap),
          centerY - height / 2,
          barWidth,
          height,
        ),
        const Radius.circular(2),
      );
      canvas.drawRRect(
        rect,
        Paint()..color = accent.withValues(alpha: 0.42 + 0.58 * wave),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _PanelPulsePainter oldDelegate) =>
      oldDelegate.progress != progress;
}

class _ErrorStatus extends StatelessWidget {
  const _ErrorStatus({required this.message, required this.onRetry});

  final String message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return Column(
      key: const ValueKey('loading-error'),
      mainAxisSize: MainAxisSize.min,
      children: [
        const Text(
          'Could not open your library',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: text,
            fontSize: 16,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          message,
          textAlign: TextAlign.center,
          style: const TextStyle(color: faint, fontSize: 13, height: 1.4),
        ),
        if (onRetry != null) ...[
          const SizedBox(height: 20),
          OutlinedButton(
            onPressed: onRetry,
            style: OutlinedButton.styleFrom(
              foregroundColor: accent,
              side: BorderSide(color: accent.withValues(alpha: 0.45)),
              padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(24),
              ),
            ),
            child: const Text('Try again'),
          ),
        ],
      ],
    );
  }
}
