import 'package:flutter/material.dart';

import '../theme.dart';

class StatusBadge extends StatelessWidget {
  const StatusBadge({super.key, required this.status, required this.failed});

  final String status;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    final (label, color) = switch ((failed, status)) {
      (true, _) => ('فشل', AppColors.danger),
      (false, 'done') => ('مكتمل', AppColors.success),
      (false, 'canceled') => ('ملغى', AppColors.textSecondary),
      (false, 'canceling') => ('إيقاف...', AppColors.warning),
      (false, 'paused') => ('متوقف مؤقتاً', AppColors.warning),
      (false, 'queued') => ('في الانتظار', AppColors.textSecondary),
      (false, 'burning') => ('الحرق', AppColors.warning),
      (false, 'translating') => ('ترجمة', AppColors.primary),
      (false, 'transcribing') => ('تفريغ', AppColors.primary),
      (false, 'working') => ('معالجة', AppColors.warning),
      _ => ('انتظار', AppColors.textSecondary),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: AppRadius.rSm,
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 11,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
