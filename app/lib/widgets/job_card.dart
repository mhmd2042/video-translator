import 'package:flutter/material.dart';

import '../models/video_job.dart';
import '../theme.dart';
import 'status_badge.dart';
import 'status_icon.dart';

class JobCard extends StatelessWidget {
  const JobCard({
    super.key,
    required this.job,
    required this.languages,
    required this.onDownload,
    this.onCancel,
    this.onDelete,
  });

  final VideoJob job;
  final Map<String, String> languages;
  final Future<void> Function(VideoJob) onDownload;
  final Future<void> Function(VideoJob)? onCancel;
  final Future<void> Function(VideoJob)? onDelete;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.s4),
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
                        _languagesLabel(),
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
                  color: _progressColor,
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
                job.error ?? 'حدث خطأ أثناء المعالجة',
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: AppColors.danger, fontSize: 12),
              )
            else if (job.isDone)
              _DownloadButton(job: job, onDownload: onDownload),
            if (job.isActive && onCancel != null) ...[
              const SizedBox(height: AppSpacing.s2),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: () => onCancel!(job),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.danger,
                    side: const BorderSide(color: AppColors.danger),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                  icon: const Icon(Icons.stop_circle_outlined, size: 18),
                  label: const Text('إيقاف المعالجة'),
                ),
              ),
            ] else if ((job.isDone || job.isFailed || job.isCanceled) &&
                onDelete != null) ...[
              const SizedBox(height: AppSpacing.s2),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: () => onDelete!(job),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.danger,
                    side: const BorderSide(color: AppColors.danger),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                  icon: const Icon(Icons.delete_outline, size: 18),
                  label: Text(job.isDone ? 'حذف الفيديو' : 'حذف'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Color get _progressColor {
    switch (job.status) {
      case 'transcribing':
        return AppColors.primary;
      case 'translating':
        return AppColors.primary;
      case 'burning':
        return AppColors.warning;
      default:
        return AppColors.primary;
    }
  }

  String _languagesLabel() {
    final src = job.sourceLang == 'auto'
        ? 'تلقائي'
        : (languages[job.sourceLang] ?? job.sourceLang);
    final tgt = languages[job.targetLang] ?? job.targetLang;
    return 'من $src إلى $tgt';
  }
}

class _DownloadButton extends StatefulWidget {
  const _DownloadButton({required this.job, required this.onDownload});

  final VideoJob job;
  final Future<void> Function(VideoJob) onDownload;

  @override
  State<_DownloadButton> createState() => _DownloadButtonState();
}

class _DownloadButtonState extends State<_DownloadButton> {
  bool _downloading = false;
  bool _saved = false;

  Future<void> _download() async {
    if (_downloading) return;
    setState(() => _downloading = true);
    try {
      await widget.onDownload(widget.job);
      if (mounted) setState(() => _saved = true);
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      child: ElevatedButton.icon(
        onPressed: _downloading ? null : _download,
        style: ElevatedButton.styleFrom(
          backgroundColor: _saved ? AppColors.success : AppColors.primary,
          padding: const EdgeInsets.symmetric(vertical: 12),
        ),
        icon: _downloading
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              )
            : Icon(_saved ? Icons.check_circle : Icons.download_for_offline),
        label: Text(
          _downloading
              ? 'جارٍ التحميل...'
              : (_saved ? 'تم الحفظ' : 'تحميل الفيديو المترجم'),
        ),
      ),
    );
  }
}
