// Filler-word removal (Item 7).
//
// Hesitation sounds ("um", "uh", "إممم"...) are stripped from the
// transcript right after transcription, before translation — so they
// never reach the subtitles. Only pure hesitation sounds are removed
// by default: discourse markers that often carry meaning ("like",
// "you know", "يعني", "طيب") are intentionally NOT in the lists.
//
// The lists are data, not magic: add a word to a language's list and
// it is removed from that language's transcripts. Matching is by whole
// token (punctuation at the edges is ignored), so "umbrella" never
// matches "um" and "أممي" never matches "أمم".
import 'local_transcriber.dart';

/// Hesitation sounds per transcript language code ('auto' falls back to
/// the union of the Latin + Arabic sounds).
const Map<String, List<String>> fillerWordsByLang = {
  'en': [
    'um', 'umm', 'uh', 'uhh', 'uhm', 'erm', 'er', 'hmm', 'mm', 'mmm',
  ],
  'ar': [
    'إممم', 'اممم', 'أمم', 'امم', 'همم', 'هممم', 'آه', 'اه', 'هاه',
    'ممم', 'مم', 'أوه', 'اوه',
  ],
  'fr': ['euh', 'hum', 'ben'],
  'de': ['äh', 'ähm', 'hm'],
  'es': ['eh', 'mmm', 'este'],
};

const _latinFillers = [
  'um', 'umm', 'uh', 'uhh', 'uhm', 'erm', 'er', 'hmm', 'mm', 'mmm',
];

const _arabicFillers = [
  'إممم', 'اممم', 'أمم', 'امم', 'همم', 'هممم', 'آه', 'اه', 'هاه',
  'م مم', 'ممم', 'مم', 'أوه', 'اوه',
];

/// Fillers used when the transcript language is unknown ('auto').
Set<String> get _autoFillers => {
  ..._latinFillers,
  ..._arabicFillers,
};

/// Leading/trailing characters that do not belong to a word (Latin +
/// Arabic punctuation).
const _edgePunct = ',.!?;:"()[]«»"''…،؛؟۔';

String _coreOf(String token) {
  var t = token;
  while (t.isNotEmpty && _edgePunct.contains(t[0])) {
    t = t.substring(1);
  }
  while (t.isNotEmpty && _edgePunct.contains(t[t.length - 1])) {
    t = t.substring(0, t.length - 1);
  }
  return t;
}

/// Punctuation that trails a token after its core word, e.g. "," in
/// "um," — kept so it can be re-attached to the previous word.
String _trailingPunct(String token) {
  var i = token.length;
  while (i > 0 && _edgePunct.contains(token[i - 1])) {
    i--;
  }
  return token.substring(i);
}

bool _isFiller(String token, Set<String> fillers) {
  final core = _coreOf(token);
  if (core.isEmpty) return false;
  // Latin fillers match case-insensitively; Arabic has no case.
  return fillers.contains(core) || fillers.contains(core.toLowerCase());
}

/// Remove filler words from one line of transcript text. Punctuation
/// left behind by a removal is tidied (", ," -> ",", leading/trailing
/// commas dropped, double spaces collapsed).
String removeFillers(String text, String lang) {
  final fillers = lang == 'auto'
      ? _autoFillers
      : (fillerWordsByLang[lang] ?? _autoFillers).toSet();
  final tokens = text.split(RegExp(r'\s+'));
  final kept = <String>[];
  for (final token in tokens) {
    if (token.isEmpty) continue;
    if (_isFiller(token, fillers)) {
      // A filler that carried trailing punctuation ("um,") hands that
      // punctuation to the previous word so "Well um, this" stays
      // "Well, this" instead of losing the comma.
      final trail = _trailingPunct(token);
      if (trail.isNotEmpty &&
          kept.isNotEmpty &&
          !_edgePunct.contains(kept.last[kept.last.length - 1])) {
        kept[kept.length - 1] = kept.last + trail;
      }
      continue;
    }
    kept.add(token);
  }
  var out = kept.join(' ');
  out = out.replaceAll(RegExp(r'\s*,\s*,'), ',');
  out = out.replaceAll(RegExp(r'^\s*,\s*'), '');
  out = out.replaceAll(RegExp(r'\s*,\s*$'), '');
  out = out.replaceAll(RegExp(r'\s+([,.!?;:])'), r'$1');
  out = out.replaceAll(RegExp(r'\s{2,}'), ' ');
  return out.trim();
}

/// Clean a whole transcription: drop filler words from every segment and
/// drop segments that become empty, renumbering the rest 1..n.
List<LocalSegment> cleanFillerSegments(
  List<LocalSegment> segments,
  String lang,
) {
  final out = <LocalSegment>[];
  for (final s in segments) {
    final cleaned = removeFillers(s.text, lang);
    if (cleaned.isEmpty) continue;
    out.add(
      LocalSegment(
        index: out.length + 1,
        startMs: s.startMs,
        endMs: s.endMs,
        text: cleaned,
        speaker: s.speaker,
      ),
    );
  }
  return out;
}
