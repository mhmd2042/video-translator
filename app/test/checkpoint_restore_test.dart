// Startup restore: saved checkpoints rebuild job cards after the app
// is closed and reopened (see services/job_restore.dart).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:video_translator/services/job_checkpoint.dart';
import 'package:video_translator/services/job_restore.dart';

void main() {
  test('loadAll reads every checkpoint, skips corrupt files', () async {
    final dir = await Directory.systemTemp.createTemp('restore_test_');
    addTearDown(() => dir.delete(recursive: true));

    final good = JobCheckpoint(
      jobId: '1111111111111',
      filePath: '/tmp/does_not_matter.mp4',
      filename: 'a.mp4',
      sourceLang: 'auto',
      targetLang: 'ar',
      quality: 'fast',
      stage: 'transcribed',
      progress: 30,
    );
    await good.save(dir);
    // Corrupt file: must be skipped, not throw.
    await File('${dir.path}/bad.json').writeAsString('{not json');
    // Empty jobId: skipped.
    await File('${dir.path}/empty.json').writeAsString(
      jsonEncode({'jobId': '', 'filePath': '/x.mp4'}),
    );

    final all = await JobCheckpoint.loadAll(dir);
    expect(all.length, 1);
    expect(all.first.jobId, '1111111111111');
    expect(all.first.stage, 'transcribed');
  });

  test('videoJobFromCheckpoint: existing file -> paused + resumable', () {
    final dir = Directory.systemTemp.createTempSync('restore_test_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final video = File('${dir.path}/clip.mp4')..createSync();

    final cp = JobCheckpoint(
      jobId: '2222222222222',
      filePath: video.path,
      filename: 'clip.mp4',
      sourceLang: 'en',
      targetLang: 'ar',
      quality: 'fast',
      stage: 'translated',
      progress: 55,
    );
    final job = videoJobFromCheckpoint(cp);
    expect(job.id, '2222222222222');
    expect(job.status, 'paused');
    expect(job.isPaused, isTrue);
    expect(job.progress, 55);
    expect(job.filePath, video.path);
    expect(job.stageMessage, contains('للحرق'));
  });

  test('videoJobFromCheckpoint: missing file -> failed, not resumable',
      () {
    final cp = JobCheckpoint(
      jobId: '3333333333333',
      filePath: '/tmp/this_file_is_gone.mp4',
      filename: 'gone.mp4',
      sourceLang: 'auto',
      targetLang: 'ar',
      quality: 'fast',
      stage: 'transcribed',
      progress: 30,
    );
    final job = videoJobFromCheckpoint(cp);
    expect(job.status, 'failed');
    expect(job.isRetriable, isTrue);
    expect(job.stageMessage, contains('غير موجود'));
    expect(job.error, contains('غير موجود'));
  });

  test('videoJobFromCheckpoint: burning stage -> paused, check server',
      () {
    final dir = Directory.systemTemp.createTempSync('restore_test_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final video = File('${dir.path}/burn.mp4')..createSync();

    final cp = JobCheckpoint(
      jobId: '4444444444444',
      filePath: video.path,
      filename: 'burn.mp4',
      sourceLang: 'auto',
      targetLang: 'ar',
      quality: 'fast',
      stage: 'burning',
      progress: 90,
    );
    final job = videoJobFromCheckpoint(cp);
    expect(job.status, 'paused');
    expect(job.progress, 90);
    expect(job.stageMessage, contains('للحرق'));
  });
}
