import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:whisper_kit/whisper_kit.dart';

class LocalSegment {
  final int index;
  final int startMs;
  final int endMs;
  final String text;

  LocalSegment({
    required this.index,
    required this.startMs,
    required this.endMs,
    required this.text,
  });

  Map<String, dynamic> toJson() =>
      {'id': index, 'text': text, 'start_ms': startMs, 'end_ms': endMs};

  String get srtEntry {
    return '$index\n${_srtTime(startMs)} --> ${_srtTime(endMs)}\n$text\n';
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
  static const _mediaChannel =
      MethodChannel('com.videotrans.video_translator/media');

  final Whisper _whisper;

  LocalTranscriber({WhisperModel model = WhisperModel.base})
      : _whisper = Whisper(model: model);

  /// Extracts mono 16 kHz PCM WAV from a video using the Android MediaCodec.
  static Future<String> extractAudioWav(String videoPath) async {
    final dir = await getApplicationCacheDirectory();
    final wavPath =
        '${dir.path}/audio_${DateTime.now().millisecondsSinceEpoch}.wav';
    final out = await _mediaChannel.invokeMethod<String>(
      'extractAudio',
      {'videoPath': videoPath, 'outPath': wavPath},
    );
    if (out == null) throw Exception('فشل استخراج الصوت');
    return out;
  }

  /// Transcribes a WAV file and returns timestamped segments.
  Future<List<LocalSegment>> transcribe(
    String wavPath, {
    String language = 'auto',
  }) async {
    final request = TranscribeRequest(
      audio: wavPath,
      language: language,
      isTranslate: false,
      isNoTimestamps: false,
      splitOnWord: false,
      threads: 8,
      nProcessors: 4,
    );
    final result = await _whisper.transcribe(transcribeRequest: request);
    final segments = <LocalSegment>[];
    final raw = result.segments ?? [];
    for (final s in raw) {
      final text = s.text.trim();
      if (text.isEmpty) continue;
      segments.add(LocalSegment(
        index: segments.length + 1,
        startMs: s.fromTs.inMilliseconds,
        endMs: s.toTs.inMilliseconds,
        text: text,
      ));
    }
    return segments;
  }

  String get modelName => _whisper.model.modelName;
}
