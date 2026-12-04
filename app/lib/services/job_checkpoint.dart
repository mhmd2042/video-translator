// Job checkpoint + WAV chunking (pure Dart: no Flutter imports, so this
// file is unit-testable with plain `dart`).
//
// Why this exists:
//  * Whisper's transcribe() is a single native call with no pause/resume:
//    cancelling it loses everything. So transcription is split into
//    fixed time chunks (see LocalTranscriber.transcribeChunked) and the
//    completed chunks are saved here after each chunk.
//  * Translation and burn are single server calls; their *inputs*
//    (transcribed segments, translated text, built SRT) are saved here,
//    so a retry / resume after a network drop never re-runs a stage that
//    already finished. Only the interrupted stage itself is retried:
//    translate re-sends the saved segments, burn re-uploads the saved SRT.
//  * A checkpoint is written to the app cache dir as <jobId>.json and is
//    deleted when the user deletes the job. It is NOT synced anywhere and
//    contains no token.
//
// Honest limits (also shown to the user in the app where relevant):
//  * Resume granularity for transcription is one chunk (60 s of audio):
//    the chunk in progress when pause/network-loss happens is re-run.
//  * A burn interrupted by a network drop is re-uploaded from scratch
//    (the server has no resumable upload); transcription + translation
//    are NOT repeated.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Thrown by [LocalTranscriber.transcribeChunked] when a pause was requested
/// between transcription chunks. Carries the segments completed so far so
/// the caller can save them and resume after the last completed chunk.
class ChunkedTranscriptionPaused implements Exception {
  final List<Map<String, dynamic>> partialSegments;
  final int doneUpToMs;
  ChunkedTranscriptionPaused(this.partialSegments, this.doneUpToMs);
  @override
  String toString() => 'ChunkedTranscriptionPaused($doneUpToMs ms done)';
}

/// Durable per-job progress, saved to disk after every stage/chunk.
class JobCheckpoint {
  final String jobId;
  final String filePath;
  final String filename;
  final String sourceLang;
  final String targetLang;

  /// Item 3: all languages this job is translated into, primary first.
  /// Kept in sync with [targetLang] (targetLangs[0] == targetLang).
  final List<String> targetLangs;

  /// Item 3: translations for the extra languages, per language:
  /// {lang: {segmentId: text}}. The primary language stays in
  /// [translations] (unchanged shape, used by the editor/preview/burn).
  Map<String, Map<String, String>> translationsByLang;
  final String quality;

  /// Language detected from the transcript ('auto' source only).
  String detectedLang;

  /// One of: start | extracted | transcribed | translated | burning.
  String stage;
  String? wavPath;
  List<Map<String, dynamic>> segments;
  Map<String, String> translations;
  String? srt;
  int progress;

  /// End of the last fully transcribed chunk, in ms of audio.
  int transcribedUpToMs;
  DateTime updatedAt;

  JobCheckpoint({
    required this.jobId,
    required this.filePath,
    required this.filename,
    required this.sourceLang,
    required this.targetLang,
    required this.quality,
    List<String>? targetLangs,
    Map<String, Map<String, String>>? translationsByLang,
    this.detectedLang = '',
    this.stage = 'start',
    this.wavPath,
    List<Map<String, dynamic>>? segments,
    Map<String, String>? translations,
    this.srt,
    this.progress = 0,
    this.transcribedUpToMs = 0,
    DateTime? updatedAt,
  }) : targetLangs = targetLangs ?? [targetLang],
       translationsByLang = translationsByLang ?? {},
       segments = segments ?? [],
       translations = translations ?? {},
       updatedAt = updatedAt ?? DateTime.now();

  Map<String, dynamic> toJson() => {
    'jobId': jobId,
    'filePath': filePath,
    'filename': filename,
    'sourceLang': sourceLang,
    'targetLang': targetLang,
    'targetLangs': targetLangs,
    'translationsByLang': translationsByLang,
    'quality': quality,
    'detectedLang': detectedLang,
    'stage': stage,
    'wavPath': wavPath,
    'segments': segments,
    'translations': translations,
    'srt': srt,
    'progress': progress,
    'transcribedUpToMs': transcribedUpToMs,
    'updatedAt': updatedAt.toIso8601String(),
  };

  factory JobCheckpoint.fromJson(Map<String, dynamic> json) {
    return JobCheckpoint(
      jobId: json['jobId'] as String? ?? '',
      filePath: json['filePath'] as String? ?? '',
      filename: json['filename'] as String? ?? '',
      sourceLang: json['sourceLang'] as String? ?? 'auto',
      targetLang: json['targetLang'] as String? ?? 'ar',
      targetLangs: (json['targetLangs'] as List?)
              ?.map((e) => e.toString())
              .where((e) => e.isNotEmpty)
              .toList() ??
          [(json['targetLang'] as String? ?? 'ar')],
      translationsByLang: (json['translationsByLang'] as Map?)?.map(
            (k, v) => MapEntry(
              k.toString(),
              (v as Map).map((ik, iv) => MapEntry(ik.toString(), iv.toString())),
            ),
          ) ??
          {},
      quality: json['quality'] as String? ?? 'fast',
      detectedLang: json['detectedLang'] as String? ?? '',
      stage: json['stage'] as String? ?? 'start',
      wavPath: json['wavPath'] as String?,
      segments: (json['segments'] as List?)
              ?.map((e) => Map<String, dynamic>.from(e as Map))
              .toList() ??
          [],
      translations: (json['translations'] as Map?)
              ?.map((k, v) => MapEntry(k.toString(), v.toString())) ??
          {},
      srt: json['srt'] as String?,
      progress: (json['progress'] as num?)?.toInt() ?? 0,
      transcribedUpToMs: (json['transcribedUpToMs'] as num?)?.toInt() ?? 0,
      updatedAt:
          DateTime.tryParse(json['updatedAt'] as String? ?? '') ??
          DateTime.now(),
    );
  }

  File _file(Directory dir) => File('${dir.path}/$jobId.json');

  Future<void> save(Directory dir) async {
    updatedAt = DateTime.now();
    await _file(dir).writeAsString(jsonEncode(toJson()));
  }

  static Future<JobCheckpoint?> load(Directory dir, String jobId) async {
    final f = File('${dir.path}/$jobId.json');
    if (!f.existsSync()) return null;
    try {
      final data = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      return JobCheckpoint.fromJson(data);
    } catch (_) {
      return null;
    }
  }

  static Future<void> delete(Directory dir, String jobId) async {
    try {
      await File('${dir.path}/$jobId.json').delete();
    } catch (_) {}
  }

  /// Loads every saved checkpoint in [dir] (one `<jobId>.json` file per
  /// job), newest first. Corrupt files are skipped, never thrown: a bad
  /// file must not block restoring the other jobs at startup.
  static Future<List<JobCheckpoint>> loadAll(Directory dir) async {
    final out = <JobCheckpoint>[];
    if (!dir.existsSync()) return out;
    final files = dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.json'));
    for (final f in files) {
      try {
        final data = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        final cp = JobCheckpoint.fromJson(data);
        if (cp.jobId.isNotEmpty) out.add(cp);
      } catch (_) {}
    }
    out.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return out;
  }
}

/// Minimal RIFF/WAVE header info for the PCM16 mono 16 kHz WAV files the
/// app itself produces (see MainActivity.writeWav).
class WavInfo {
  final int sampleRate;
  final int channels;
  final int bitsPerSample;
  final int dataOffset;
  final int dataBytes;

  const WavInfo({
    required this.sampleRate,
    required this.channels,
    required this.bitsPerSample,
    required this.dataOffset,
    required this.dataBytes,
  });

  int get bytesPerFrame => channels * (bitsPerSample ~/ 8);
  int get bytesPerSecond => sampleRate * bytesPerFrame;
  int get durationMs =>
      bytesPerSecond == 0 ? 0 : dataBytes * 1000 ~/ bytesPerSecond;
}

/// One time slice of a WAV file, to be transcribed on its own.
class WavChunk {
  final int index;
  final int startMs;
  final int endMs;
  const WavChunk({required this.index, required this.startMs, required this.endMs});
}

class WavChunker {
  /// Parses a RIFF/WAVE header. Returns null when the file is not
  /// 16-bit PCM (caller then falls back to whole-file transcription).
  static WavInfo? parse(Uint8List bytes) {
    if (bytes.length < 44) return null;
    String ascii(int off, int len) =>
        String.fromCharCodes(bytes.sublist(off, off + len));
    if (ascii(0, 4) != 'RIFF' || ascii(8, 4) != 'WAVE') return null;
    int u16(int off) => bytes[off] | (bytes[off + 1] << 8);
    int u32(int off) =>
        bytes[off] |
        (bytes[off + 1] << 8) |
        (bytes[off + 2] << 16) |
        (bytes[off + 3] << 24);
    var off = 12;
    int? format, channels, sampleRate, bits;
    int? dataOffset, dataBytes;
    while (off + 8 <= bytes.length) {
      final id = ascii(off, 4);
      final size = u32(off + 4);
      if (id == 'fmt ') {
        if (off + 24 > bytes.length) return null;
        format = u16(off + 8);
        channels = u16(off + 10);
        sampleRate = u32(off + 12);
        bits = u16(off + 22);
      } else if (id == 'data') {
        dataOffset = off + 8;
        dataBytes = size;
        break;
      }
      off += 8 + size + (size % 2);
    }
    if (format != 1 ||
        channels == null ||
        sampleRate == null ||
        bits == null ||
        dataOffset == null ||
        dataBytes == null) {
      return null;
    }
    final bitsValue = bits;
    if (bitsValue != 16) return null;
    return WavInfo(
      sampleRate: sampleRate,
      channels: channels,
      bitsPerSample: bitsValue,
      dataOffset: dataOffset,
      dataBytes: dataBytes,
    );
  }

  /// Splits [info] into chunks of at most [chunkSeconds] seconds.
  static List<WavChunk> plan(WavInfo info, int chunkSeconds) {
    final chunkMs = chunkSeconds * 1000;
    final chunks = <WavChunk>[];
    var start = 0;
    var i = 0;
    while (start < info.durationMs) {
      final end = (start + chunkMs).clamp(0, info.durationMs);
      chunks.add(WavChunk(index: i++, startMs: start, endMs: end));
      start = end;
    }
    return chunks;
  }

  /// Builds a standalone WAV (44-byte header + PCM slice) for [chunk].
  /// Slice boundaries are aligned to whole sample frames.
  static Uint8List writeChunk(
    Uint8List wavBytes,
    WavInfo info,
    WavChunk chunk,
  ) {
    final frame = info.bytesPerFrame;
    final startFrame = chunk.startMs * info.sampleRate ~/ 1000;
    final endFrame = chunk.endMs * info.sampleRate ~/ 1000;
    final startByte = info.dataOffset + startFrame * frame;
    final endByte = (info.dataOffset + endFrame * frame).clamp(
      0,
      info.dataOffset + info.dataBytes,
    );
    final dataSize = endByte - startByte;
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
    bd.setUint16(20, 1, Endian.little); // PCM
    bd.setUint16(22, info.channels, Endian.little);
    bd.setUint32(24, info.sampleRate, Endian.little);
    bd.setUint32(28, info.bytesPerSecond, Endian.little);
    bd.setUint16(32, frame, Endian.little);
    bd.setUint16(34, info.bitsPerSample, Endian.little);
    ascii(36, 'data');
    bd.setUint32(40, dataSize, Endian.little);
    out.setRange(44, 44 + dataSize, wavBytes, startByte);
    return out;
  }
}
