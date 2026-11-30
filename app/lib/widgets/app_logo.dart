import 'package:flutter/material.dart';

import '../theme.dart';

/// App identity: a play triangle (video) beside two stacked caption bars
/// (subtitles / translated text) inside a rounded square. Deliberately
/// plain, geometric and free of "AI" imagery.
class AppLogo extends StatelessWidget {
  const AppLogo({super.key, this.size = 46});

  final double size;

  @override
  Widget build(BuildContext context) {
    final barGap = size * 0.02;
    final barThickness = size * 0.035;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(size * 0.2),
        border: Border.all(color: AppColors.primary),
      ),
      alignment: Alignment.center,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            Icons.play_arrow_rounded,
            size: size * 0.4,
            color: AppColors.primary,
          ),
          SizedBox(width: size * 0.06),
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _CaptionBar(width: size * 0.3, thickness: barThickness),
              SizedBox(height: barGap),
              _CaptionBar(width: size * 0.2, thickness: barThickness),
            ],
          ),
        ],
      ),
    );
  }
}

class _CaptionBar extends StatelessWidget {
  const _CaptionBar({required this.width, required this.thickness});

  final double width;
  final double thickness;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      height: thickness,
      decoration: BoxDecoration(
        color: AppColors.primary,
        borderRadius: BorderRadius.circular(thickness / 2),
      ),
    );
  }
}