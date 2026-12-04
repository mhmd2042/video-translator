// Subtitle lines + SRT/VTT/TXT building + in-app editor operations.
//
// Pure Dart: no Flutter imports, so this file is unit-testable with plain
// `dart` / `flutter test` (see test/subtitle_features_test.dart).
//
// A [SubtitleLine] is one subtitle entry: the original (transcribed) text
// plus its translation, with timings. Lines are the editor's working copy
// of a checkpoint's `segments` + `translations` maps; [applyToCheckpoint]
// writes them back (segments, translations, rebuilt SRT) so edits really
// reach the SRT file and the burn step, which both read the checkpoint.

/// One subtitle entry: original text + translation + timings.
class SubtitleLine {
  final int index;
  final int startMs;
  final int endMs;
  final String original;
  final String translated;
  final String? speaker;

  const SubtitleLine({
    required this.index,
    required this.startMs,
    required this.endMs,
    required this.original,
    required this.translated,
    this.speaker,
  });

  SubtitleLine copyWith({
    int? index,
    int? startMs,
    int? endMs,
    String? original,
    String? translated,
    String? speaker,
    // Item 5: copyWith(speaker: null) cannot clear (null means "keep"),
    // so clearing goes through this flag.
    bool clearSpeaker = false,
  }) {
    return SubtitleLine(
      index: index ?? this.index,
      startMs: startMs ?? this.startMs,
      endMs: endMs ?? this.endMs,
      original: original ?? this.original,
      translated: translated ?? this.translated,
      speaker: clearSpeaker ? null : (speaker ?? this.speaker),
    );
  }

  /// The text shown in a cue for the given export mode.
  String displayText({required bool dual, required bool useTranslated}) {
    final main = useTranslated ? translated : original;
    if (!dual) return main;
    if (original.isEmpty) return main;
    if (translated.isEmpty) return original;
    if (original == translated) return main;
    return '$original\n$main';
  }
}

/// Which text a cue carries.
enum SubtitleMode {
  /// Translated text only (the burn default).
  translated,

  /// Original (transcribed) text only.
  original,

  /// Original line above the translated line.
  dual,
}

/// Item 4: shift every cue by [shiftMs] milliseconds (positive = later,
/// negative = earlier). Cues shifted entirely before 0 are dropped; a
/// start clamped to 0 keeps at least 500 ms of display. The segment data
/// itself is never changed — the shift applies at preview / export / burn.
List<SubtitleLine> shiftLines(List<SubtitleLine> lines, int shiftMs) {
  if (shiftMs == 0) return List<SubtitleLine>.from(lines);
  final out = <SubtitleLine>[];
  for (final line in lines) {
    final end = line.endMs + shiftMs;
    if (end <= 0) continue; // shifted entirely before the video starts
    var start = line.startMs + shiftMs;
    if (start < 0) start = 0;
    out.add(
      line.copyWith(
        startMs: start,
        endMs: end > start ? end : start + 500,
      ),
    );
  }
  return out;
}

/// Builds the editor's working lines from checkpoint data.
/// [segments] are the checkpoint segment maps (id/text/start_ms/end_ms/
/// speaker); [translations] maps segment id (as string) -> translated text.
List<SubtitleLine> linesFromCheckpoint(
  List<Map<String, dynamic>> segments,
  Map<String, String> translations,
) {
  final lines = <SubtitleLine>[];
  for (var i = 0; i < segments.length; i++) {
    final m = segments[i];
    final id = (m['id'] as num?)?.toInt() ?? (i + 1);
    lines.add(
      SubtitleLine(
        index: id,
        startMs: (m['start_ms'] as num?)?.toInt() ?? 0,
        endMs: (m['end_ms'] as num?)?.toInt() ?? 0,
        original: m['text'] as String? ?? '',
        translated: translations[id.toString()] ?? '',
        speaker: m['speaker'] as String?,
      ),
    );
  }
  lines.sort((a, b) => a.startMs.compareTo(b.startMs));
  return lines;
}

/// Writes edited [lines] back into checkpoint-shaped data.
/// Returns (segments, translations): the caller assigns them to the
/// checkpoint and rebuilds + saves the SRT. Indexes are renumbered 1..n
/// in time order so the translations map stays aligned with the segments.
({List<Map<String, dynamic>> segments, Map<String, String> translations})
linesToCheckpoint(List<SubtitleLine> lines) {
  final ordered = List<SubtitleLine>.from(lines)
    ..sort((a, b) => a.startMs.compareTo(b.startMs));
  final segments = <Map<String, dynamic>>[];
  final translations = <String, String>{};
  for (var i = 0; i < ordered.length; i++) {
    final l = ordered[i];
    final id = i + 1;
    segments.add({
      'id': id,
      'text': l.original,
      'start_ms': l.startMs,
      'end_ms': l.endMs,
      'speaker': l.speaker,
    });
    if (l.translated.isNotEmpty) translations[id.toString()] = l.translated;
  }
  return (segments: segments, translations: translations);
}

String formatSrtTime(int ms) {
  final h = (ms ~/ 3600000).toString().padLeft(2, '0');
  final m = ((ms ~/ 60000) % 60).toString().padLeft(2, '0');
  final s = ((ms ~/ 1000) % 60).toString().padLeft(2, '0');
  final milli = (ms % 1000).toString().padLeft(3, '0');
  return '$h:$m:$s,$milli';
}

String formatVttTime(int ms) => formatSrtTime(ms).replaceAll(',', '.');

/// Parses "HH:MM:SS,mmm", "HH:MM:SS.mmm", "MM:SS,mmm" or "MM:SS.mmm".
/// Returns null when the text is not a valid time.
int? parseTimeToMs(String raw) {
  final t = raw.trim();
  final m = RegExp(
    r'^(?:(\d+):)?(\d{1,2}):(\d{1,2})[,.](\d{1,3})$',
  ).firstMatch(t);
  if (m == null) return null;
  final h = int.tryParse(m.group(1) ?? '0') ?? 0;
  final min = int.tryParse(m.group(2) ?? '0') ?? 0;
  final sec = int.tryParse(m.group(3) ?? '0') ?? 0;
  final msStr = (m.group(4) ?? '0').padRight(3, '0');
  final ms = int.tryParse(msStr) ?? 0;
  if (min >= 60 || sec >= 60) return null;
  return ((h * 60 + min) * 60 + sec) * 1000 + ms;
}

/// Item 5: human-readable speaker label for the UI ("متحدث 1").
/// The SRT/VTT/TXT files keep the compact `[1]` prefix instead.
String speakerDisplayName(String speaker) => 'متحدث $speaker';

String _cueText(
  SubtitleLine line,
  SubtitleMode mode, {
  bool showSpeakers = true,
}) {
  final prefix = (showSpeakers && line.speaker != null)
      ? '[${line.speaker}] '
      : '';
  switch (mode) {
    case SubtitleMode.translated:
      final t = line.translated.isNotEmpty ? line.translated : line.original;
      return '$prefix$t';
    case SubtitleMode.original:
      return line.original;
    case SubtitleMode.dual:
      final trans =
          line.translated.isNotEmpty ? line.translated : line.original;
      if (line.original.isEmpty) return '$prefix$trans';
      if (trans == line.original) return '$prefix$trans';
      return '${line.original}\n$prefix$trans';
  }
}

/// Builds an SRT document from [lines] in the given [mode].
/// Lines are emitted in time order, numbered 1..n, with no overlaps
/// (a cue that would start before the previous one ends is clamped to
/// the previous end, mirroring the pipeline's timing rules).
/// Item 5: [showSpeakers] (default true) controls the `[1]` speaker
/// prefix; turning it off hides the labels without deleting them.
String buildSrt(
  List<SubtitleLine> lines, {
  SubtitleMode mode = SubtitleMode.translated,
  bool showSpeakers = true,
}) {
  final ordered = List<SubtitleLine>.from(lines)
    ..sort((a, b) => a.startMs.compareTo(b.startMs));
  final buf = StringBuffer();
  var prevEnd = 0;
  var n = 0;
  for (final l in ordered) {
    final text = _cueText(l, mode, showSpeakers: showSpeakers).trim();
    if (text.isEmpty) continue;
    var start = l.startMs;
    var end = l.endMs;
    if (start < prevEnd) start = prevEnd;
    if (end <= start) end = start + 800;
    n++;
    buf.write('$n\n${formatSrtTime(start)} --> ${formatSrtTime(end)}\n$text\n\n');
    prevEnd = end;
  }
  return buf.toString();
}

/// Builds a WebVTT document from [lines] in the given [mode].
String buildVtt(
  List<SubtitleLine> lines, {
  SubtitleMode mode = SubtitleMode.translated,
  bool showSpeakers = true,
}) {
  final ordered = List<SubtitleLine>.from(lines)
    ..sort((a, b) => a.startMs.compareTo(b.startMs));
  final buf = StringBuffer('WEBVTT\n\n');
  var prevEnd = 0;
  for (final l in ordered) {
    final text = _cueText(l, mode, showSpeakers: showSpeakers).trim();
    if (text.isEmpty) continue;
    var start = l.startMs;
    var end = l.endMs;
    if (start < prevEnd) start = prevEnd;
    if (end <= start) end = start + 800;
    buf.write('${formatVttTime(start)} --> ${formatVttTime(end)}\n$text\n\n');
    prevEnd = end;
  }
  return buf.toString();
}

/// Builds a plain-text export: one block per segment. In dual mode each
/// block holds the original line followed by the translated line.
String buildTxt(
  List<SubtitleLine> lines, {
  SubtitleMode mode = SubtitleMode.translated,
  bool showSpeakers = true,
}) {
  final ordered = List<SubtitleLine>.from(lines)
    ..sort((a, b) => a.startMs.compareTo(b.startMs));
  final blocks = <String>[];
  for (final l in ordered) {
    final text = _cueText(l, mode, showSpeakers: showSpeakers).trim();
    if (text.isEmpty) continue;
    blocks.add(text);
  }
  return blocks.join('\n\n');
}

/// File extension + MIME type for an export format.
enum SubtitleExportFormat { srt, vtt, txt }

extension SubtitleExportFormatInfo on SubtitleExportFormat {
  String get extension => switch (this) {
        SubtitleExportFormat.srt => 'srt',
        SubtitleExportFormat.vtt => 'vtt',
        SubtitleExportFormat.txt => 'txt',
      };

  String get mime => switch (this) {
        SubtitleExportFormat.srt => 'application/x-subrip',
        SubtitleExportFormat.vtt => 'text/vtt',
        SubtitleExportFormat.txt => 'text/plain',
      };

  String get label => switch (this) {
        SubtitleExportFormat.srt => 'SRT',
        SubtitleExportFormat.vtt => 'VTT',
        SubtitleExportFormat.txt => 'TXT',
      };
}

String buildExport(
  List<SubtitleLine> lines,
  SubtitleExportFormat format, {
  SubtitleMode mode = SubtitleMode.translated,
  bool showSpeakers = true,
}) {
  return switch (format) {
    SubtitleExportFormat.srt =>
      buildSrt(lines, mode: mode, showSpeakers: showSpeakers),
    SubtitleExportFormat.vtt =>
      buildVtt(lines, mode: mode, showSpeakers: showSpeakers),
    SubtitleExportFormat.txt =>
      buildTxt(lines, mode: mode, showSpeakers: showSpeakers),
  };
}

/// In-app subtitle editor: edit text/timing, split, merge, delete, with
/// undo/redo. Works on a copy of the lines; nothing touches the
/// checkpoint until the caller writes the lines back (see
/// [linesToCheckpoint]) and saves.
class SubtitleEditor {
  List<SubtitleLine> _lines;
  final List<List<SubtitleLine>> _undoStack = [];
  final List<List<SubtitleLine>> _redoStack = [];

  SubtitleEditor(List<SubtitleLine> lines)
    : _lines = List<SubtitleLine>.from(lines);

  List<SubtitleLine> get lines => List<SubtitleLine>.unmodifiable(_lines);
  bool get canUndo => _undoStack.isNotEmpty;
  bool get canRedo => _redoStack.isNotEmpty;

  void _pushUndo() {
    _undoStack.add(List<SubtitleLine>.from(_lines));
    if (_undoStack.length > 50) _undoStack.removeAt(0);
    _redoStack.clear();
  }

  void _renumber() {
    _lines = [
      for (var i = 0; i < _lines.length; i++)
        _lines[i].copyWith(index: i + 1),
    ];
  }

  /// Records the current lines as one undo step. Text fields call this
  /// once when they gain focus, so a whole typing session undoes as one
  /// step instead of one snapshot per keystroke.
  void snapshot() => _pushUndo();

  bool undo() {
    if (_undoStack.isEmpty) return false;
    _redoStack.add(List<SubtitleLine>.from(_lines));
    _lines = _undoStack.removeLast();
    return true;
  }

  bool redo() {
    if (_redoStack.isEmpty) return false;
    _undoStack.add(List<SubtitleLine>.from(_lines));
    _lines = _redoStack.removeLast();
    return true;
  }

  bool _validPos(int pos) => pos >= 0 && pos < _lines.length;

  /// Edits the text of the line at [pos] (either side may be left null
  /// to keep it). Returns false when the position is invalid.
  /// [recordUndo] is false for per-keystroke updates: the screen records
  /// one snapshot when the field gains focus instead.
  bool editText(
    int pos, {
    String? original,
    String? translated,
    bool recordUndo = true,
  }) {
    if (!_validPos(pos)) return false;
    if (recordUndo) _pushUndo();
    _lines[pos] = _lines[pos].copyWith(
      original: original,
      translated: translated,
    );
    return true;
  }

  /// Edits the timing of the line at [pos]. The start is clamped to the
  /// previous line's end and the end to the next line's start, so the
  /// result can never overlap a neighbour. Returns false when the
  /// position is invalid or start >= end after clamping.
  bool editTiming(int pos, {int? startMs, int? endMs}) {
    if (!_validPos(pos)) return false;
    var start = startMs ?? _lines[pos].startMs;
    var end = endMs ?? _lines[pos].endMs;
    if (start < 0) start = 0;
    if (pos > 0 && start < _lines[pos - 1].endMs) {
      start = _lines[pos - 1].endMs;
    }
    if (pos + 1 < _lines.length && end > _lines[pos + 1].startMs) {
      end = _lines[pos + 1].startMs;
    }
    if (end <= start) return false;
    _pushUndo();
    _lines[pos] = _lines[pos].copyWith(startMs: start, endMs: end);
    return true;
  }

  /// Item 5: manual speaker tagging. The automatic labels come from a
  /// gap-based guess (whisper_kit's SimpleDiarization: a long pause is
  /// read as a speaker change), which is often wrong — so every label
  /// can be fixed by hand here. [speaker] is '1' / '2' / '3' or null
  /// for "no speaker". All four operations are undoable.
  bool setSpeaker(int pos, String? speaker) {
    if (!_validPos(pos)) return false;
    if (_lines[pos].speaker == speaker) return true;
    _pushUndo();
    _lines[pos] = speaker == null
        ? _lines[pos].copyWith(clearSpeaker: true)
        : _lines[pos].copyWith(speaker: speaker);
    return true;
  }

  /// Set the speaker for this line and every line after it — for a long
  /// stretch by one speaker without tapping every row.
  bool setSpeakerFrom(int pos, String? speaker) {
    if (!_validPos(pos)) return false;
    _pushUndo();
    for (var i = pos; i < _lines.length; i++) {
      _lines[i] = speaker == null
          ? _lines[i].copyWith(clearSpeaker: true)
          : _lines[i].copyWith(speaker: speaker);
    }
    return true;
  }

  /// Swap two speaker labels across all lines (default '1' <-> '2'):
  /// for when the guess got the two voices the wrong way round.
  bool swapSpeakers([String a = '1', String b = '2']) {
    if (!_lines.any((l) => l.speaker == a || l.speaker == b)) return false;
    _pushUndo();
    _lines = [
      for (final l in _lines)
        if (l.speaker == a)
          l.copyWith(speaker: b)
        else if (l.speaker == b)
          l.copyWith(speaker: a)
        else
          l,
    ];
    return true;
  }

  /// Remove every speaker label (the lines themselves stay untouched).
  bool clearSpeakers() {
    if (!_lines.any((l) => l.speaker != null)) return false;
    _pushUndo();
    _lines = [
      for (final l in _lines) l.copyWith(clearSpeaker: true),
    ];
    return true;
  }

  /// Splits the line at [pos] into two at its time midpoint. Each side's
  /// text is split at its middle word boundary, so both halves stay
  /// readable. Returns false when the position is invalid or the line
  /// cannot be split (too short / single word).
  bool split(int pos) {
    if (!_validPos(pos)) return false;
    final line = _lines[pos];
    if (line.endMs - line.startMs < 1600) return false;
    final origParts = _splitTextAtWord(line.original);
    final transParts = _splitTextAtWord(line.translated);
    if (origParts == null && transParts == null) return false;
    final mid = (line.startMs + line.endMs) ~/ 2;
    final first = line.copyWith(
      endMs: mid,
      original: origParts?.$1 ?? line.original,
      translated: transParts?.$1 ?? line.translated,
    );
    final second = line.copyWith(
      startMs: mid,
      endMs: line.endMs,
      original: origParts?.$2 ?? '',
      translated: transParts?.$2 ?? '',
    );
    if (second.original.isEmpty && second.translated.isEmpty) return false;
    _pushUndo();
    _lines = [..._lines.sublist(0, pos), first, second, ..._lines.sublist(pos + 1)];
    _renumber();
    return true;
  }

  /// Merges the line at [pos] with the next one. Returns false when
  /// there is no next line.
  bool mergeWithNext(int pos) {
    if (!_validPos(pos) || pos + 1 >= _lines.length) return false;
    final a = _lines[pos];
    final b = _lines[pos + 1];
    String join(String x, String y) {
      if (x.isEmpty) return y;
      if (y.isEmpty) return x;
      return '$x $y';
    }

    _pushUndo();
    _lines[pos] = a.copyWith(
      endMs: b.endMs,
      original: join(a.original, b.original),
      translated: join(a.translated, b.translated),
    );
    _lines.removeAt(pos + 1);
    _renumber();
    return true;
  }

  /// Deletes the line at [pos]. Returns false when invalid.
  bool delete(int pos) {
    if (!_validPos(pos)) return false;
    _pushUndo();
    _lines.removeAt(pos);
    _renumber();
    return true;
  }

  /// Case-insensitive search over original + translated text. Returns
  /// the positions of matching lines.
  List<int> search(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return [];
    final hits = <int>[];
    for (var i = 0; i < _lines.length; i++) {
      if (_lines[i].original.toLowerCase().contains(q) ||
          _lines[i].translated.toLowerCase().contains(q)) {
        hits.add(i);
      }
    }
    return hits;
  }

  /// Splits [text] into two halves at the word boundary nearest the
  /// middle. Returns null when there is no usable boundary.
  static (String, String)? _splitTextAtWord(String text) {
    final words = text.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    if (words.length < 2) return null;
    final mid = words.length ~/ 2;
    final first = words.sublist(0, mid).join(' ');
    final second = words.sublist(mid).join(' ');
    return (first, second);
  }
}

/// Finds the line active at [positionMs] (start <= pos < end), or null.
SubtitleLine? activeLineAt(List<SubtitleLine> lines, int positionMs) {
  for (final l in lines) {
    if (positionMs >= l.startMs && positionMs < l.endMs) return l;
  }
  return null;
}
