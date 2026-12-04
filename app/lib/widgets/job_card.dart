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
    this.onPause,
    this.onResume,
    this.onRetry,
    this.onMoveEarlier,
    this.onMoveLater,
    this.onEditSubtitles,
    this.onPreview,
    this.onVideoOcr,
    this.queuePosition = 0,
    this.queueLength = 0,
  });

  final VideoJob job;
  final Map<String, String> languages;
  final Future<void> Function(VideoJob) onDownload;
  final Future<void> Function(VideoJob)? onCancel;
  final Future<void> Function(VideoJob)? onDelete;

  /// Pause a running job (progress is checkpointed, resume continues
  /// from the last completed chunk/stage).
  final Future<void> Function(VideoJob)? onPause;

  /// Resume a paused job from its checkpoint.
  final Future<void> Function(VideoJob)? onResume;

  /// Retry a failed / cancelled job without re-picking the file.
  final Future<void> Function(VideoJob)? onRetry;

  /// Reorder a queued job in the waiting queue.
  final Future<void> Function(VideoJob)? onMoveEarlier;
  final Future<void> Function(VideoJob)? onMoveLater;

  /// Open the in-app subtitle editor for this job (only passed when the
  /// job has a checkpoint with segments to edit).
  final Future<void> Function(VideoJob)? onEditSubtitles;

  /// Open the pre-burn preview + subtitle export for this job.
  final Future<void> Function(VideoJob)? onPreview;

  /// Item 6: open the video-OCR screen for this job (reads burned-in
  /// on-screen text and merges it into the subtitles).
  final Future<void> Function(VideoJob)? onVideoOcr;

  /// 1-based position in the waiting queue (0 = not queued).
  final int queuePosition;
  final int queueLength;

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
            if (job.isActive || job.isPaused) ...[              ClipRRect(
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
            ] else if (job.isQueued) ...[
              Text(
                queuePosition > 0
                    ? 'في الانتظار — الموضع $queuePosition من $queueLength في القائمة'
                    : 'في الانتظار — سيبدأ بعد انتهاء الفيديو الحالي',
                style: AppTextStyles.bodySmall.copyWith(
                  color: AppColors.textSecondary,
                ),
              ),
            ] else if (job.isFailed)
              Text(
                job.error ?? 'حدث خطأ أثناء المعالجة',
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: AppColors.danger, fontSize: 12),
              )
            else if (job.isCanceled)
              Text(
                'أُلغيت المعالجة — يمكن إعادة المحاولة دون اختيار الملف من جديد',
                style: AppTextStyles.bodySmall.copyWith(
                  color: AppColors.textSecondary,
                ),
              )
            else if (job.isDone)
              _DownloadButton(job: job, onDownload: onDownload),
            if (job.isActive && !job.isQueued) ...[
              const SizedBox(height: AppSpacing.s2),
              Row(
                children: [
                  if (onPause != null)
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => onPause!(job),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppColors.warning,
                          side: const BorderSide(color: AppColors.warning),
                          padding: const EdgeInsets.symmetric(vertical: 10),
                        ),
                        icon: const Icon(Icons.pause, size: 18),
                        label: const Text('إيقاف مؤقت'),
                      ),
                    ),
                  if (onPause != null && onCancel != null)
                    const SizedBox(width: 8),
                  if (onCancel != null)
                    Expanded(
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
                ],
              ),
            ] else if (job.isPaused) ...[
              const SizedBox(height: AppSpacing.s2),
              Row(
                children: [
                  if (onResume != null)
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: () => onResume!(job),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          padding: const EdgeInsets.symmetric(vertical: 10),
                        ),
                        icon: const Icon(Icons.play_arrow, size: 18),
                        label: const Text('استئناف'),
                      ),
                    ),
                  if (onResume != null && onDelete != null)
                    const SizedBox(width: 8),
                  if (onDelete != null)
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => onDelete!(job),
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
            ] else if (job.isQueued) ...[
              const SizedBox(height: AppSpacing.s2),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: queuePosition > 1 && onMoveEarlier != null
                          ? () => onMoveEarlier!(job)
                          : null,
                      icon: const Icon(Icons.arrow_upward, size: 18),
                      label: const Text('قدّم'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed:
                          queuePosition > 0 &&
                              queuePosition < queueLength &&
                              onMoveLater != null
                          ? () => onMoveLater!(job)
                          : null,
                      icon: const Icon(Icons.arrow_downward, size: 18),
                      label: const Text('أخّر'),
                    ),
                  ),
                ],
              ),
            ] else if (job.isRetriable) ...[
              const SizedBox(height: AppSpacing.s2),
              Row(
                children: [
                  if (onRetry != null)
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: () => onRetry!(job),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          padding: const EdgeInsets.symmetric(vertical: 10),
                        ),
                        icon: const Icon(Icons.refresh, size: 18),
                        label: const Text('إعادة المحاولة'),
                      ),
                    ),
                  if (onRetry != null && onDelete != null)
                    const SizedBox(width: 8),
                  if (onDelete != null)
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => onDelete!(job),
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
            ] else if (job.isDone && onDelete != null) ...[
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
                  label: const Text('حذف الفيديو'),
                ),
              ),
            ],
            // Subtitle tools: shown for jobs that are not running/queued
            // and have a checkpoint with segments (editor + preview).
            // They sit alongside the state buttons above, so a paused,
            // failed or finished job can be edited / previewed / exported.
            if ((onEditSubtitles != null || onPreview != null) &&
                !job.isActive &&
                !job.isQueued) ...[
              const SizedBox(height: AppSpacing.s2),
              Row(
                children: [
                  if (onPreview != null)
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => onPreview!(job),
                        icon: const Icon(Icons.play_circle_outline, size: 18),
                        label: const Text('معاينة وتصدير'),
                      ),
                    ),
                  if (onPreview != null && onEditSubtitles != null)
                    const SizedBox(width: 8),
                  if (onEditSubtitles != null)
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => onEditSubtitles!(job),
                        icon: const Icon(Icons.edit_note, size: 18),
                        label: const Text('تحرير الترجمة'),
                      ),
                    ),
                ],
              ),
              // Item 6: video OCR (burned-in on-screen text).
              if (onVideoOcr != null) ...[
                const SizedBox(height: AppSpacing.s2),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: () => onVideoOcr!(job),
                    icon: const Icon(Icons.text_fields, size: 18),
                    label: const Text('قراءة نصوص الشاشة (OCR)'),
                  ),
                ),
              ],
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
      case 'paused':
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
