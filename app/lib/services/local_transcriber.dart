import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:whisper_kit/whisper_kit.dart';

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
  Future<List<LocalSegment>> transcribe(
    String wavPath, {
    String language = 'auto',
    int nProcessors = 4,
    void Function(int progress)? onProgress,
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
    final future = _whisper
        .transcribe(transcribeRequest: request)
        .whenComplete(() => done = true);

    if (onProgress != null) {
      while (!done) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
        if (done) break;
        try {
          if (progressFile.existsSync()) {
            final v = int.tryParse((await progressFile.readAsString()).trim());
            if (v != null) onProgress(v);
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
