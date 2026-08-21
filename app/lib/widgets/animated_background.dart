import 'package:flutter/material.dart';
import '../theme.dart';

/// Animated floating gradient blobs behind the UI for a lively, modern look.
class AnimatedBackground extends StatefulWidget {
  const AnimatedBackground({super.key, this.child});

  final Widget? child;

  @override
  State<AnimatedBackground> createState() => _AnimatedBackgroundState();
}

class _AnimatedBackgroundState extends State<AnimatedBackground>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 18),
    )..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        Positioned.fill(
          child: DecoratedBox(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0xFF2A070C), AppColors.bg, AppColors.bg],
              ),
            ),
          ),
        ),
        AnimatedBuilder(
          animation: _controller,
          child: RepaintBoundary(child: _blob(AppColors.primary, 0.45, 240)),
          builder: (context, child) {
            return Positioned(
              top: -80 + _controller.value * 40,
              right: -60,
              child: child!,
            );
          },
        ),
        AnimatedBuilder(
          animation: _controller,
          child: RepaintBoundary(child: _blob(AppColors.secondary, 0.18, 200)),
          builder: (context, child) {
            final t = (1 - _controller.value);
            return Positioned(
              top: 180 + t * 30,
              left: -70,
              child: child!,
            );
          },
        ),
        AnimatedBuilder(
          animation: _controller,
          child: RepaintBoundary(child: _blob(AppColors.accent, 0.10, 260)),
          builder: (context, child) {
            return Positioned(
              bottom: -100 + _controller.value * 50,
              left: 60,
              child: child!,
            );
          },
        ),
        if (widget.child != null) Positioned.fill(child: widget.child!),
      ],
    );
  }

  Widget _blob(Color color, double opacity, double size) {
    return IgnorePointer(
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: RadialGradient(
            colors: [
              color.withValues(alpha: opacity),
              color.withValues(alpha: 0.0),
            ],
          ),
        ),
      ),
    );
  }
}

/// The app logo: black tile with a red/blue diagonal badge and play mark.
class AppLogo extends StatelessWidget {
  const AppLogo({super.key, this.size = 46});

  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: AppColors.bg,
        borderRadius: BorderRadius.circular(size * 0.26),
        border: Border.all(color: AppColors.primary.withValues(alpha: 0.7)),
        boxShadow: [
          BoxShadow(
            color: AppColors.primary.withValues(alpha: 0.4),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      alignment: Alignment.center,
      child: Container(
        width: size * 0.6,
        height: size * 0.6,
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [AppColors.primary, AppColors.secondary],
          ),
          borderRadius: BorderRadius.circular(size * 0.2),
        ),
        alignment: Alignment.center,
        child: Icon(
          Icons.play_arrow_rounded,
          size: size * 0.4,
          color: Colors.white,
        ),
      ),
    );
  }
}
