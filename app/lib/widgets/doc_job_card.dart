import 'package:flutter/material.dart';

import '../models/doc_job.dart';
import '../theme.dart';
import 'status_badge.dart';
import 'status_icon.dart';

class DocJobCard extends StatelessWidget {
  const DocJobCard({
    super.key,
    required this.job,
    required this.languages,
    required this.onDownload,
    required this.onDelete,
  });

  final DocJob job;
  final Map<String, String> languages;
  final Future<void> Function(DocJob) onDownload;
  final Future<void> Function(DocJob) onDelete;

  @override
  Widget build(BuildContext context) {
    final isManga = job.type == 'manga';
    return Container(
      padding: const EdgeInsets.all(AppSpacing.s4),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: AppRadius.rMd,
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              StatusIcon(status: job.status, failed: job.isFailed),
              const SizedBox(width: AppSpacing.s3),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      job.filename,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: AppColors.textPrimary,
                        fontWeight: FontWeight.w700,
                        fontSize: 15,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.s1),
                    Text(
                      _langLabel(),
                      style: AppTextStyles.bodySmall.copyWith(
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              StatusBadge(status: job.status, failed: job.isFailed),
            ],
          ),
          const SizedBox(height: AppSpacing.s3),
          if (job.isActive) ...[
            ClipRRect(
              borderRadius: AppRadius.rMd,
              child: LinearProgressIndicator(
                value: job.progress > 0 ? job.progress / 100 : null,
                minHeight: 6,
                backgroundColor: AppColors.surfaceLight,
                color: AppColors.primary,
              ),
            ),
            const SizedBox(height: AppSpacing.s2),
            Row(
              children: [
                Expanded(
                  child: Text(
                    job.stageMessage,
                    style: AppTextStyles.bodySmall.copyWith(
                      color: AppColors.textSecondary,
                    ),
                  ),
                ),
                Text(
                  '${job.progress}%',
                  style: AppTextStyles.bodySmall.copyWith(
                    color: AppColors.textSecondary,
                  ),
                ),
              ],
            ),
          ] else if (job.isFailed)
            Text(
              job.error ?? 'حدث خطأ أثناء الترجمة',
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: AppColors.danger, fontSize: 12),
            )
          else if (job.isDone)
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: () => onDownload(job),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.success,
                  foregroundColor: Colors.black87,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                ),
                icon: const Icon(Icons.download_for_offline),
                label: Text(
                  isManga
                      ? 'تحميل الصور المترجمة (zip)'
                      : 'تحميل الرواية المترجمة',
                ),
              ),
            ),
          if (!job.isActive)
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () => onDelete(job),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.danger,
                  side: const BorderSide(color: AppColors.danger),
                  padding: const EdgeInsets.symmetric(vertical: 10),
                ),
                icon: const Icon(Icons.delete_outline, size: 18),
                label: const Text('حذف'),
              ),
            ),
        ],
      ),
    );
  }

  String _langLabel() {
    final src = job.sourceLang == 'auto'
        ? 'تلقائي'
        : (languages[job.sourceLang] ?? job.sourceLang);
    final tgt = languages[job.targetLang] ?? job.targetLang;
    final extra = (job.pageCount != null && job.type == 'manga')
        ? ' \u2022 ${job.pageCount} صفحة'
        : '';
    return 'من $src إلى $tgt$extra';
  }
}
