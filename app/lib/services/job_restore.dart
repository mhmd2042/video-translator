// Rebuilds job cards from checkpoints saved on disk, so the job list
// survives closing and reopening the app.
//
// Why this exists: the job list used to live only in memory
// (VideoJobsNotifier.state.jobs); checkpoints were written to disk after
// every stage/chunk but nothing read them back at startup, so every job
// vanished on restart and only server jobs came back. Now the notifier
// restores one card per saved checkpoint before merging the server list
// (server data still wins for the same id, e.g. a finished burn with its
// download link).
//
// Pure Dart: no Flutter imports, so this file is unit-testable with plain
// `dart` (see test/checkpoint_restore_test.dart).
import 'dart:io';

import '../models/video_job.dart';
import 'job_checkpoint.dart';

/// Builds the [VideoJob] card for a saved [JobCheckpoint].
///
/// * The original file still exists -> the job is restored as 'paused'
///   with its saved stage + progress, so the user can resume it from the
///   checkpoint (transcription / translation / burn are skipped when
///   already done, see _runJob).
/// * The original file is gone -> the job is restored as 'failed' with a
///   clear message that the video must be added again; it is NOT offered
///   as resumable (the retry button shows the same explanation).
VideoJob videoJobFromCheckpoint(JobCheckpoint cp) {
  final fileExists = cp.filePath.isNotEmpty && File(cp.filePath).existsSync();
  if (!fileExists) {
    return VideoJob(
      id: cp.jobId,
      filename: cp.filename,
      sourceLang: cp.sourceLang,
      targetLang: cp.targetLang,
      quality: cp.quality,
      status: 'failed',
      progress: cp.progress,
      stageMessage: 'الملف الأصلي غير موجود — أضف الفيديو من جديد',
      error: 'الملف الأصلي غير موجود: ${cp.filePath}',
      createdAt: cp.updatedAt.toIso8601String(),
      filePath: cp.filePath,
    );
  }
  final (status, msg) = switch (cp.stage) {
    'extracted' => (
      'paused',
      'تم استخراج الصوت — اضغط استئناف للتفريغ من حيث توقفت',
    ),
    'transcribed' => ('paused', 'تم التفريغ — اضغط استئناف للترجمة'),
    'translated' => ('paused', 'تمت الترجمة — اضغط استئناف للحرق'),
    'burning' => ('paused', 'أُرسل للحرق — اضغط استئناف للتحقق من النتيجة'),
    _ => ('paused', 'متوقف مؤقتاً — اضغط استئناف للمتابعة من حيث توقفت'),
  };
  return VideoJob(
    id: cp.jobId,
    filename: cp.filename,
    sourceLang: cp.sourceLang,
    targetLang: cp.targetLang,
    quality: cp.quality,
    status: status,
    progress: cp.progress,
    stageMessage: msg,
    createdAt: cp.updatedAt.toIso8601String(),
    filePath: cp.filePath,
  );
}
