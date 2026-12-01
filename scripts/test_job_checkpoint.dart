// Standalone logic test for lib/services/job_checkpoint.dart.
// Run on the laptop with: dart scripts/test_job_checkpoint.dart
// (no flutter_test needed: the file under test imports dart:* only).
import 'dart:io';
import 'dart:typed_data';

import '../app/lib/services/job_checkpoint.dart';

void check(bool cond, String name) {
  if (!cond) throw StateError('FAIL: $name');
  print('ok: $name');
}

/// Builds a synthetic PCM16 mono 16 kHz WAV of [seconds] seconds.
Uint8List makeWav(int seconds) {
  const rate = 16000;
  final dataSize = rate * 2 * seconds;
  final out = Uint8List(44 + dataSize);
  final bd = out.buffer.asByteData();
  void ascii(int off, String s) {
    for (var i = 0; i < s.length; i++) {
      out[off + i] = s.codeUnitAt(i);
    }
  }

  ascii(0, 'RIFF');
  bd.setUint32(4, 36 + dataSize, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  bd.setUint32(16, 16, Endian.little);
  bd.setUint16(20, 1, Endian.little);
  bd.setUint16(22, 1, Endian.little);
  bd.setUint32(24, rate, Endian.little);
  bd.setUint32(28, rate * 2, Endian.little);
  bd.setUint16(32, 2, Endian.little);
  bd.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  bd.setUint32(40, dataSize, Endian.little);
  for (var i = 0; i < dataSize ~/ 2; i++) {
    bd.setInt16(44 + i * 2, (i % 1000) - 500, Endian.little);
  }
  return out;
}

Future<void> main() async {
  // --- WAV parse + chunk plan -------------------------------------------
  final wav = makeWav(125); // 2 min 5 s
  final info = WavChunker.parse(wav);
  check(info != null, 'parse PCM16 mono 16kHz WAV');
  check(info!.durationMs == 125000, 'duration 125000 ms (got ${info.durationMs})');
  check(info.sampleRate == 16000 && info.channels == 1, 'sample rate/channels');

  final chunks = WavChunker.plan(info, 60);
  check(chunks.length == 3, '125 s -> 3 chunks of <=60 s (got ${chunks.length})');
  check(chunks[0].startMs == 0 && chunks[0].endMs == 60000, 'chunk 0 = 0..60000');
  check(chunks[1].startMs == 60000 && chunks[1].endMs == 120000, 'chunk 1 = 60000..120000');
  check(chunks[2].startMs == 120000 && chunks[2].endMs == 125000, 'chunk 2 = 120000..125000');

  // --- chunk bytes round-trip -------------------------------------------
  final c0 = WavChunker.writeChunk(wav, info, chunks[0]);
  final c0info = WavChunker.parse(c0);
  check(c0info != null && c0info.durationMs == 60000, 'chunk 0 parses as 60 s WAV');
  check(c0.length == 44 + 16000 * 2 * 60, 'chunk 0 byte size');
  // First sample of chunk 1 must equal the sample at 60 s in the original.
  final c1 = WavChunker.writeChunk(wav, info, chunks[1]);
  final origAt60 = wav.buffer.asByteData().getInt16(44 + 16000 * 2 * 60, Endian.little);
  final chunkAt0 = c1.buffer.asByteData().getInt16(44, Endian.little);
  check(origAt60 == chunkAt0, 'chunk 1 starts at the right sample');

  // --- non-PCM rejected ---------------------------------------------------
  final bad = Uint8List.fromList(wav);
  bad[20] = 3; // audio format 3 = float, not PCM
  check(WavChunker.parse(bad) == null, 'non-PCM WAV rejected (fallback path)');
  check(WavChunker.parse(Uint8List(10)) == null, 'tiny file rejected');
  check(WavChunker.plan(info, 60).length == 3, 'plan is deterministic');

  // --- checkpoint save/load round-trip ------------------------------------
  final dir = await Directory.systemTemp.createTemp('ckpt_test_');
  try {
    final cp = JobCheckpoint(
      jobId: '1234567890123',
      filePath: '/sdcard/Movies/a.mp4',
      filename: 'a.mp4',
      sourceLang: 'auto',
      targetLang: 'ar',
      quality: 'fast',
      stage: 'transcribed',
      wavPath: '/cache/audio_1.wav',
      segments: [
        {'id': 1, 'text': 'hello', 'start_ms': 100, 'end_ms': 900, 'speaker': null},
        {'id': 2, 'text': 'world', 'start_ms': 1000, 'end_ms': 1800, 'speaker': '1'},
      ],
      translations: {'1': 'مرحبا'},
      transcribedUpToMs: 60000,
      progress: 28,
    );
    await cp.save(dir);
    final loaded = await JobCheckpoint.load(dir, '1234567890123');
    check(loaded != null, 'checkpoint loads back');
    check(loaded!.stage == 'transcribed', 'stage survives round-trip');
    check(loaded.segments.length == 2 && loaded.segments[1]['text'] == 'world',
        'segments survive round-trip');
    check(loaded.translations['1'] == 'مرحبا', 'translations survive round-trip');
    check(loaded.transcribedUpToMs == 60000, 'transcribedUpToMs survives');
    check(loaded.filePath == '/sdcard/Movies/a.mp4', 'filePath survives (retry needs it)');

    // Simulate resume: mark translated, add SRT, save again.
    loaded.stage = 'translated';
    loaded.translations = {'1': 'مرحبا', '2': 'عالم'};
    loaded.srt = '1\n00:00:00,100 --> 00:00:00,900\nمرحبا\n';
    await loaded.save(dir);
    final resumed = await JobCheckpoint.load(dir, '1234567890123');
    check(resumed!.stage == 'translated' && resumed.srt != null, 'resume state persists');
    check(resumed.translations.length == 2, 'all translations kept on resume');

    // Missing checkpoint -> null (fresh job path).
    check(await JobCheckpoint.load(dir, 'nope') == null, 'missing checkpoint is null');
    await JobCheckpoint.delete(dir, '1234567890123');
    check(await JobCheckpoint.load(dir, '1234567890123') == null, 'delete removes checkpoint');
  } finally {
    await dir.delete(recursive: true);
  }

  // --- pause exception carries partial work --------------------------------
  final paused = ChunkedTranscriptionPaused([
    {'id': 1, 'text': 'x', 'start_ms': 0, 'end_ms': 500},
  ], 60000);
  check(paused.partialSegments.length == 1 && paused.doneUpToMs == 60000,
      'pause exception carries partial segments + position');

  print('ALL CHECKPOINT TESTS PASSED');
}
