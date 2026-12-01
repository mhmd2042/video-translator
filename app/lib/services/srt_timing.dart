// Pure-Dart timing correction for Whisper segments.
//
// Why this exists (diagnosed from the code; whisper_kit 0.3.1 exposes no
// VAD and no word timestamps):
//  * whisper.cpp segment timestamps are taken verbatim by the app, but the
//    model systematically starts a segment *before* the speech it contains:
//    the first timestamp of a segment is the start of the detected speech
//    window, and the very first segment is often snapped to 0:00.000 even
//    when the audio opens with seconds of silence or an instrumental intro.
//    The result: a subtitle appears before its audio is heard.
//  * There is no VAD and no leading-silence trimming anywhere in the
//    pipeline (extractAudio keeps all audio from 0, and normalizeLoudness
//    even amplifies quiet intros by up to 3x), so nothing stops an early
//    subtitle.
//  * The SRT builder writes the raw timestamps with no minimum duration
//    and no overlap guard.
//
// The correction applied here (all in this file, so it is unit-testable
// without Flutter):
//  1. Drop bracketed non-speech markers ("[Music]", "(applause)") — Whisper
//     uses brackets for sounds, not speech; translating them produces
//     subtitles that appear over music/silence.
//  2. Delay every segment start by [startDelayMs] (default 350 ms): a
//     subtitle may appear a fraction late, never early.
//  3. Clamp the first segment's start to the detected speech onset when the
//     audio starts with true silence (energy-based onset detection on the
//     16 kHz mono WAV the app itself produces).
//  4. Enforce a minimum on-screen duration and non-overlapping segments.
//
// This file has no Flutter imports so it can be tested with plain `dart`.
import 'dart:math' as math;
import 'dart:typed_data';

/// A minimal (start, end, text, speaker) triple, so the timing logic can be
/// tested without the Flutter-dependent LocalSegment type.
class TimedText {
  final int startMs;
  final int endMs;
  final String text;
  final String? speaker;

  const TimedText(this.startMs, this.endMs, this.text, [this.speaker]);
}

/// Whisper marks non-speech sounds with brackets, e.g. "[Music]".
bool isNonSpeechMarker(String text) {
  final t = text.trim();
  if (t.length < 2) return false;
  return (t.startsWith('[') && t.endsWith(']')) ||
      (t.startsWith('(') && t.endsWith(')'));
}

/// Detect the first speech onset in a 16 kHz mono PCM16 WAV (the exact
/// format LocalTranscriber.extractAudioWav produces).
/// Returns the onset in milliseconds, or 0 when no leading silence is
/// detected (uniformly loud audio, or an unparsable file).
int detectSpeechOnsetMs(Uint8List wavBytes) {
  // Minimal WAV validation: RIFF/WAVE + 44-byte header, PCM16 mono.
  if (wavBytes.length < 44) return 0;
  if (String.fromCharCodes(wavBytes.sublist(0, 4)) != 'RIFF' ||
      String.fromCharCodes(wavBytes.sublist(8, 12)) != 'WAVE') {
    return 0;
  }
  final data = wavBytes.sublist(44);
  final sampleCount = data.length ~/ 2;
  const windowSamples = 1600; // 100 ms @ 16 kHz
  final windowCount = sampleCount ~/ windowSamples;
  if (windowCount < 5) return 0;

  final rms = <double>[];
  var peak = 0.0;
  for (var w = 0; w < windowCount; w++) {
    var sumSq = 0.0;
    for (var i = 0; i < windowSamples; i++) {
      final idx = (w * windowSamples + i) * 2;
      var v = data[idx] | (data[idx + 1] << 8);
      if (v >= 32768) v -= 65536;
      final n = v / 32768.0;
      sumSq += n * n;
    }
    final r = math.sqrt(sumSq / windowSamples);
    rms.add(r);
    if (r > peak) peak = r;
  }
  if (peak < 1e-4) return 0; // (near-)silent file: nothing to detect.
  final threshold = math.max(0.01, 0.10 * peak);
  // First window at/above threshold, sustained for 2 windows.
  for (var i = 0; i + 1 < rms.length; i++) {
    if (rms[i] >= threshold && rms[i + 1] >= threshold) {
      // Require the lead-in to be genuinely quiet, otherwise the "onset"
      // is just a loudness swell inside continuous audio.
      var quietLeadIn = true;
      for (var j = 0; j < i; j++) {
        if (rms[j] >= 0.05 * peak) {
          quietLeadIn = false;
          break;
        }
      }
      if (!quietLeadIn) return 0;
      return i * 100;
    }
  }
  return 0;
}

/// Apply the timing correction to Whisper segments, in order.
/// [speechOnsetMs] is the value from [detectSpeechOnsetMs] (0 = none).
List<TimedText> fixSegmentTimings(
  List<TimedText> segments, {
  int speechOnsetMs = 0,
  int startDelayMs = 350,
  int minDurationMs = 800,
}) {
  final kept = segments
      .where((s) => !isNonSpeechMarker(s.text))
      // A segment that ends entirely before the detected speech onset is
      // Whisper hallucinating in silence/music: drop it outright.
      .where((s) => !(speechOnsetMs > 0 && s.endMs <= speechOnsetMs))
      .toList();
  final out = <TimedText>[];
  var prevEnd = 0;
  for (var i = 0; i < kept.length; i++) {
    var start = kept[i].startMs + startDelayMs;
    var end = kept[i].endMs;
    // First segment: never show it before the audio actually starts.
    if (i == 0 && speechOnsetMs > start && speechOnsetMs < end) {
      start = speechOnsetMs;
    }
    if (start < prevEnd) start = prevEnd; // never overlap the previous one
    if (end < start + minDurationMs) end = start + minDurationMs;
    if (start < 0) start = 0;
    out.add(TimedText(start, end, kept[i].text, kept[i].speaker));
    prevEnd = end;
  }
  return out;
}
