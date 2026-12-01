import 'package:flutter/material.dart';

import '../theme.dart';

class StatusIcon extends StatelessWidget {
  const StatusIcon({super.key, required this.status, required this.failed});

  final String status;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    final (icon, color) = switch ((failed, status)) {
      (true, _) => (Icons.error_outline, AppColors.danger),
      (false, 'done') => (Icons.check_circle, AppColors.success),
      (false, 'burning') => (Icons.local_fire_department, AppColors.warning),
      (false, 'translating') => (Icons.translate, AppColors.primary),
      (false, 'transcribing') => (Icons.downloading, AppColors.primary),
      (false, 'paused') => (Icons.pause_circle_outline, AppColors.warning),
      (false, 'queued') => (Icons.hourglass_empty, AppColors.textSecondary),
      (false, 'canceling') => (Icons.cancel_outlined, AppColors.warning),
      _ => (Icons.hourglass_empty, AppColors.warning),
    };
    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: AppRadius.rMd,
      ),
      child: Icon(icon, color: color, size: 20),
    );
  }
}
