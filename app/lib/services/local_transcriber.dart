import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:whisper_kit/whisper_kit.dart';

import 'job_checkpoint.dart';
import 'srt_timing.dart';

class LocalSegment {
  final int index;
  final int startMs;
  final int endMs;
  final String text;

  /// Optional speaker label like "1" or "2" (from gap-based diarization).
  final String? speaker;

  LocalSegment({
    required this.index,
    required this.startMs,
    required this.endMs,
    required this.text,
    this.speaker,
  });

  Map<String, dynamic> toJson() => {
    'id': index,
    'text': text,
    'start_ms': startMs,
    'end_ms': endMs,
    'speaker': speaker,
  };

  factory LocalSegment.fromJson(Map<String, dynamic> json) => LocalSegment(
    index: (json['id'] as num?)?.toInt() ?? 0,
    startMs: (json['start_ms'] as num?)?.toInt() ?? 0,
    endMs: (json['end_ms'] as num?)?.toInt() ?? 0,
    text: json['text'] as String? ?? '',
    speaker: json['speaker'] as String?,
  );

  String get srtEntry {
    final prefix = speaker == null ? '' : '[$speaker] ';
    return '$index\n${_srtTime(startMs)} --> ${_srtTime(endMs)}\n$prefix$text\n';
  }

  static String _srtTime(int ms) {
    final h = (ms ~/ 3600000).toString().padLeft(2, '0');
    final m = ((ms ~/ 60000) % 60).toString().padLeft(2, '0');
    final s = ((ms ~/ 1000) % 60).toString().padLeft(2, '0');
    final milli = (ms % 1000).toString().padLeft(3, '0');
    return '$h:$m:$s,$milli';
  }

  static String buildSrt(List<LocalSegment> segments) {
    return segments.map((s) => s.srtEntry).join('\n');
  }
}

class LocalTranscriber {
  static const _mediaChannel = MethodChannel(
    'com.videotrans.video_translator/media',
  );

  final Whisper _whisper;

  LocalTranscriber({WhisperModel model = WhisperModel.base})
    : _whisper = Whisper(model: model);

  /// Item 8: pick the whisper_kit model for a quality setting.
  /// 'fast' = base, 'balanced' = small, 'pro' = medium. English-only
  /// (*EnQ8) variants are used for English/auto sources when they exist
  /// in whisper_kit 0.3.1 — there is no smallEnQ8, so 'balanced' always
  /// uses the multilingual small model (works for English too).
  /// Unknown quality values fall back to 'fast'.
  static WhisperModel modelForQuality(String quality, bool isEnglish) {
    switch (quality) {
      case 'pro':
        return isEnglish ? WhisperModel.mediumEnQ8 : WhisperModel.medium;
      case 'balanced':
        return WhisperModel.small;
      default:
        return isEnglish ? WhisperModel.baseEnQ8 : WhisperModel.base;
    }
  }

  /// Threads per quality: base is light (4), small is ~4x base compute
  /// (2 threads: a middle ground for heat), medium is heavy (1 thread
  /// keeps the phone from overheating).
  static int processorsForQuality(String quality) {
    switch (quality) {
      case 'pro':
        return 1;
      case 'balanced':
        return 2;
      default:
        return 4;
    }
  }

  /// Extracts mono 16 kHz PCM WAV from a video using the Android MediaCodec.
  static Future<String> extractAudioWav(String videoPath) async {
    final dir = await getApplicationCacheDirectory();
    final wavPath =
        '${dir.path}/audio_${DateTime.now().millisecondsSinceEpoch}.wav';
    final out = await _mediaChannel.invokeMethod<String>('extractAudio', {
      'videoPath': videoPath,
      'outPath': wavPath,
    });
    if (out == null) throw Exception('فشل استخراج الصوت');
    return out;
  }

  /// Transcribes a WAV file and returns timestamped segments.
  ///
  /// Each whisper segment becomes its own line. A lightweight gap-based
  /// diarization labels segments with a speaker number (1/2) so alternating
  /// dialogue gets separate, labelled lines.
  ///
  /// Honest limit (Item 5): the guess is only a pause heuristic — a long
  /// silence is read as a speaker change, so it is often wrong (pauses
  /// happen mid-sentence, speakers change without a pause, and A-B-A
  /// cannot be recognised). The labels are therefore always correctable
  /// by hand in the subtitle editor, and can be hidden from the
  /// Settings screen. Real acoustic diarization (sherpa-onnx) is a
  /// separate, unproven experiment — not wired in here.
  ///
  /// [shouldStop] is polled every 400 ms while the native call runs: when
  /// it fires, [_TranscribeStopRequested] is thrown so the caller can pause
  /// at once instead of waiting for the whole file. The native Whisper call
  /// itself cannot be cancelled — whisper_kit's [Whisper.transcribe] takes
  /// no cancellation token in 0.3.1 and runs the FFI call inside
  /// `Isolate.run`, which exposes no kill handle — so the abandoned isolate
  /// finishes its current audio on its own and its result is discarded.
  /// That is why callers split audio into short chunks (see
  /// [transcribeChunked]): the wasted work is bounded to one chunk, and
  /// only finished chunks are checkpointed, so the abandoned chunk is
  /// simply re-transcribed on resume.
  Future<List<LocalSegment>> transcribe(
    String wavPath, {
    String language = 'auto',
    int nProcessors = 4,
    void Function(int progress)? onProgress,
    bool Function()? shouldStop,
  }) async {
    final request = TranscribeRequest(
      audio: wavPath,
      language: language,
      isTranslate: false,
      isNoTimestamps: false,
      splitOnWord: false,
      threads: 4, // heat: 8 threads pinned all cores at 100% on Redmi
      nProcessors: nProcessors,
    );

    // Poll the native progress file ("<wav>.progress") written by whisper.cpp's
    // progress_callback while the transcription future runs.
    final progressFile = File('$wavPath.progress');
    var done = false;
    final future = _whisper.transcribe(transcribeRequest: request);
    // Attach the completion flag with an error-swallowing handler: if the
    // caller abandons this future on pause (see the poll loop below), a
    // later native failure must never surface as an unhandled async error.
    // Awaiting [future] at the end still reports its error normally.
    future.then(
      (_) {
        done = true;
      },
      onError: (Object _, StackTrace _) {
        done = true;
      },
    );

    if (onProgress != null || shouldStop != null) {
      while (!done) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
        if (done) break;
        // Pause requested mid-chunk: stop waiting now. The native call
        // keeps running detached until its chunk ends (see the doc comment
        // above); its result is discarded and the chunk is redone on
        // resume, so no partial work is ever checkpointed as done.
        if (shouldStop != null && shouldStop()) {
          throw _TranscribeStopRequested();
        }
        try {
          if (progressFile.existsSync()) {
            final v = int.tryParse((await progressFile.readAsString()).trim());
            if (v != null) onProgress?.call(v);
          }
        } catch (_) {}
      }
    }
    try {
      progressFile.deleteSync();
    } catch (_) {}

    final result = await future;
    final raw = result.segments ?? [];

    List<SpeakerSegment>? speakerSegs;
    try {
      final d = SimpleDiarization.fromTranscription(
        result,
        gapThreshold: const Duration(milliseconds: 1500),
      );
      speakerSegs = d.speakerCount >= 2 ? d.segments : null;
    } catch (_) {
      speakerSegs = null;
    }

    final segments = <LocalSegment>[];
    for (var i = 0; i < raw.length; i++) {
      final s = raw[i];
      final text = s.text.trim();
      if (text.isEmpty) continue;
      final speaker = speakerSegs != null && i < speakerSegs.length
          ? _speakerNumber(speakerSegs[i].speakerId)
          : null;
      segments.add(
        LocalSegment(
          index: segments.length + 1,
          startMs: s.fromTs.inMilliseconds,
          endMs: s.toTs.inMilliseconds,
          text: text,
          speaker: speaker,
        ),
      );
    }
    // Timing correction (see srt_timing.dart): Whisper's segment starts
    // systematically precede the speech, and the first segment is often
    // snapped to 0 even when the audio opens with silence/music — that is
    // why a subtitle used to appear before its audio was heard.
    return _fixTimings(segments, wavPath);
  }

  /// Chunked transcription: the only way to make pause/resume real.
  ///
  /// whisper_kit exposes no streaming/partial API and every transcribe()
  /// call loads the model fresh in its own isolate, so a single call can
  /// neither be paused nor resumed mid-way. This method instead splits the
  /// WAV into [chunkSeconds]-long slices (default 20 s), transcribes one
  /// slice at a time, and reports each finished slice through [onChunkDone]
  /// so the caller can checkpoint it to disk. [shouldStop] is consulted
  /// between slices and every 400 ms inside a slice (see [transcribe]);
  /// when it fires, the in-progress slice is abandoned and a
  /// [ChunkedTranscriptionPaused] carrying all completed segments is
  /// thrown. Resuming passes the saved segments back as [alreadyDone] with
  /// [alreadyDoneUpToMs] and only the remaining slices are transcribed.
  /// The abandoned slice is re-transcribed from scratch on resume: no
  /// partial slice is ever checkpointed as done.
  ///
  /// Honest cost: one model load per slice, and a slice that straddles a
  /// word boundary may split that word across two slices. 20 s slices keep
  /// the worst pause latency to roughly one short slice while keeping the
  /// extra model loads tolerable (60 s slices made a short single-slice
  /// video unpausable during transcription at all). If the WAV is
  /// not 16-bit PCM this falls back to a single whole-file transcribe()
  /// (no chunk resume for that file).
  Future<List<LocalSegment>> transcribeChunked(
    String wavPath, {
    String language = 'auto',
    int nProcessors = 4,
    int chunkSeconds = 20,
    List<LocalSegment> alreadyDone = const [],
    int alreadyDoneUpToMs = 0,
    void Function(int progress)? onProgress,
    void Function(List<LocalSegment> done, int doneUpToMs)? onChunkDone,
    bool Function()? shouldStop,
  }) async {
    final bytes = await File(wavPath).readAsBytes();
    final info = WavChunker.parse(bytes);
    if (info == null) {
      // Not PCM16: cannot slice safely — fall back to whole-file.
      // shouldStop is still honoured inside transcribe(), so a pause
      // lands promptly; resume restarts the whole file (nothing was
      // checkpointed mid-file).
      return transcribe(
        wavPath,
        language: language,
        nProcessors: nProcessors,
        onProgress: onProgress,
        shouldStop: shouldStop,
      );
    }
    final chunks = WavChunker.plan(info, chunkSeconds);
    final totalMs = info.durationMs;
    final done = List<LocalSegment>.from(alreadyDone);
    var doneUpToMs = alreadyDoneUpToMs;
    final dir = await getApplicationCacheDirectory();

    Never pause() => throw ChunkedTranscriptionPaused(
      [for (final s in done) s.toJson()],
      doneUpToMs,
    );

    for (final chunk in chunks) {
      if (chunk.endMs <= doneUpToMs) continue;
      if (shouldStop != null && shouldStop()) pause();
      final chunkPath =
          '${dir.path}/chunk_${DateTime.now().millisecondsSinceEpoch}_${chunk.index}.wav';
      await File(
        chunkPath,
      ).writeAsBytes(WavChunker.writeChunk(bytes, info, chunk));
      try {
        final segs = await transcribe(
          chunkPath,
          language: language,
          nProcessors: nProcessors,
          shouldStop: shouldStop,
          onProgress: (p) {
            if (onProgress != null && totalMs > 0) {
              final overall =
                  (chunk.startMs +
                          (chunk.endMs - chunk.startMs) * p ~/ 100) *
                      100 ~/
                      totalMs;
              onProgress(overall.clamp(0, 100));
            }
          },
        );
        for (final s in segs) {
          done.add(
            LocalSegment(
              index: done.length + 1,
              startMs: s.startMs + chunk.startMs,
              endMs: s.endMs + chunk.startMs,
              text: s.text,
              speaker: s.speaker,
            ),
          );
        }
        doneUpToMs = chunk.endMs;
        onChunkDone?.call(List<LocalSegment>.unmodifiable(done), doneUpToMs);
        if (shouldStop != null && shouldStop()) pause();
      } on _TranscribeStopRequested {
        // Pause fired inside the chunk's Whisper call: abandon the slice.
        // Only previously finished chunks are in [done], so the checkpoint
        // stays exact and resume re-transcribes this slice from scratch.
        pause();
      } finally {
        try {
          await File(chunkPath).delete();
        } catch (_) {}
        try {
          await File('$chunkPath.progress').delete();
        } catch (_) {}
      }
    }
    return done;
  }

  /// Correct Whisper segment times against the actual audio:
  /// drop "[Music]"-style markers, clamp the first subtitle to the
  /// detected speech onset, delay every start by 350 ms, and enforce a
  /// minimum duration with no overlaps.
  List<LocalSegment> _fixTimings(
    List<LocalSegment> segments,
    String wavPath,
  ) {
    var onsetMs = 0;
    try {
      onsetMs = detectSpeechOnsetMs(File(wavPath).readAsBytesSync());
    } catch (_) {
      onsetMs = 0; // onset detection is best-effort; never block the job
    }
    final fixed = fixSegmentTimings(
      segments
          .map((s) => TimedText(s.startMs, s.endMs, s.text, s.speaker))
          .toList(),
      speechOnsetMs: onsetMs,
    );
    return [
      for (var i = 0; i < fixed.length; i++)
        LocalSegment(
          index: i + 1,
          startMs: fixed[i].startMs,
          endMs: fixed[i].endMs,
          text: fixed[i].text,
          speaker: fixed[i].speaker,
        ),
    ];
  }

  static String? _speakerNumber(String id) {
    final m = RegExp(r'(\d+)$').firstMatch(id);
    return m?.group(1);
  }

  String get modelName => _whisper.model.modelName;
}

/// Internal pause signal: [LocalTranscriber.transcribe] throws this when
/// its [shouldStop] callback fires mid-chunk. It is caught inside
/// [LocalTranscriber.transcribeChunked] and converted into a
/// [ChunkedTranscriptionPaused] carrying only the finished chunks.
class _TranscribeStopRequested implements Exception {}
