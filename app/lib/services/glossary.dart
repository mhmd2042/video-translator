// User glossary: fixed translations for terms/names that machine
// translation keeps getting wrong (e.g. a person's name, a brand, a
// technical term). Pure Dart: no Flutter imports, unit-testable.
//
// How it is applied (see home_screen.dart, translate stage): before the
// segments are sent to POST /translate-batch, every glossary term is
// replaced by a placeholder token (`__GLS0__`, `__GLS1__`, ...). The
// translator sees an opaque token — which it leaves alone — and after
// the translations come back the tokens are swapped for the user's fixed
// translation. The checkpoint's own segments are never modified: only
// the text sent to the server is protected.
//
// Honest limit: a placeholder is a token the translator must preserve.
// The token shape (`__GLS<n>__`: underscores + capitals + digits) is
// what MT systems treat as a code/variable token and normally pass
// through untouched, and [GlossaryProtector.restore] also tolerates a
// space inserted inside the token (`__GLS 0__`). If a provider ever
// mangles a token beyond recognition, the worst case is that the fixed
// term comes back as the raw token — never a silently wrong translation.
class GlossaryEntry {
  final String term;
  final String replacement;

  const GlossaryEntry({required this.term, required this.replacement});

  Map<String, dynamic> toJson() => {
    'term': term,
    'replacement': replacement,
  };

  factory GlossaryEntry.fromJson(Map<String, dynamic> json) {
    return GlossaryEntry(
      term: (json['term'] as String? ?? '').trim(),
      replacement: (json['replacement'] as String? ?? '').trim(),
    );
  }
}

class Glossary {
  final List<GlossaryEntry> entries;

  const Glossary([this.entries = const []]);

  factory Glossary.fromJson(dynamic json) {
    if (json is! List) return const Glossary();
    final out = <GlossaryEntry>[];
    for (final e in json) {
      if (e is Map<String, dynamic>) {
        final entry = GlossaryEntry.fromJson(e);
        if (entry.term.isNotEmpty && entry.replacement.isNotEmpty) {
          out.add(entry);
        }
      } else if (e is Map) {
        final entry = GlossaryEntry.fromJson(
          e.map((k, v) => MapEntry(k.toString(), v)),
        );
        if (entry.term.isNotEmpty && entry.replacement.isNotEmpty) {
          out.add(entry);
        }
      }
    }
    return Glossary(out);
  }

  List<Map<String, dynamic>> toJson() =>
      [for (final e in entries) e.toJson()];

  bool get isEmpty => entries.isEmpty;
  bool get isNotEmpty => entries.isNotEmpty;
}

/// Protects glossary terms in a text with placeholder tokens and restores
/// them afterwards. One instance is used for a whole translate-batch
/// round trip (protect every segment, then restore every result), so
/// placeholder numbering stays stable.
class GlossaryProtector {
  final Glossary glossary;

  /// Number of terms protected by the last [protect] call.
  int lastProtectedCount = 0;

  GlossaryProtector(this.glossary);

  static final _placeholderPattern = RegExp(r'__GLS\s*(\d+)__');

  /// Placeholder token for entry [index]. Kept public for tests.
  static String placeholderFor(int index) => '__GLS${index}__';

  /// Replaces glossary terms in [text] with placeholders. Matching is
  /// word-boundary aware (a term never matches inside a longer word) and
  /// case-insensitive for terms containing Latin letters. Longer terms
  /// are protected first so "New York" wins over "York".
  String protect(String text) {
    lastProtectedCount = 0;
    if (glossary.isEmpty || text.isEmpty) return text;
    final order = List<int>.generate(
      glossary.entries.length,
      (i) => i,
    )..sort(
      (a, b) => glossary.entries[b].term.length.compareTo(
        glossary.entries[a].term.length,
      ),
    );
    var out = text;
    for (final i in order) {
      final term = glossary.entries[i].term;
      if (_placeholderPattern.hasMatch(term)) continue;
      final replaced = _replaceTerm(out, term, placeholderFor(i));
      if (replaced != out) {
        lastProtectedCount++;
        out = replaced;
      }
    }
    return out;
  }

  /// Swaps placeholders back for the user's fixed translations. A
  /// placeholder the translator mangled beyond recognition is left
  /// untouched (never replaced with a wrong guess).
  String restore(String text) {
    if (text.isEmpty) return text;
    return text.replaceAllMapped(_placeholderPattern, (m) {
      final idx = int.tryParse(m.group(1) ?? '');
      if (idx == null || idx < 0 || idx >= glossary.entries.length) {
        return m.group(0)!;
      }
      return glossary.entries[idx].replacement;
    });
  }

  String _replaceTerm(String text, String term, String placeholder) {
    if (term.isEmpty) return text;
    // Case-insensitive search when the term has Latin letters; Arabic
    // and other scripts have no case, so a plain search is exact there.
    final foldAscii = RegExp(r'[A-Za-z]').hasMatch(term);
    final hay = foldAscii ? text.toLowerCase() : text;
    final needle = foldAscii ? term.toLowerCase() : term;
    final buf = StringBuffer();
    var from = 0;
    var at = hay.indexOf(needle, from);
    var changed = false;
    while (at >= 0) {
      final beforeOk = at == 0 || !_isWordChar(text.codeUnitAt(at - 1));
      final after = at + term.length;
      final afterOk =
          after >= text.length || !_isWordChar(text.codeUnitAt(after));
      if (beforeOk && afterOk) {
        buf.write(text.substring(from, at));
        buf.write(placeholder);
        from = after;
        changed = true;
      } else {
        // Boundary check failed (term inside a longer word): emit the
        // text up to this occurrence and skip past it, or the same match
        // would be found again forever and the skipped text lost.
        buf.write(text.substring(from, at + 1));
        from = at + 1;
      }
      at = hay.indexOf(needle, from);
    }
    if (!changed) return text;
    buf.write(text.substring(from));
    return buf.toString();
  }

  /// Word characters for boundary checks: Latin letters/digits/
  /// underscore plus the Arabic-script ranges (Arabic, Arabic
  /// Supplement, Arabic Extended-A, presentation forms).
  static bool _isWordChar(int cp) {
    if (cp >= 0x30 && cp <= 0x39) return true; // 0-9
    if (cp >= 0x41 && cp <= 0x5A) return true; // A-Z
    if (cp == 0x5F) return true; // _
    if (cp >= 0x61 && cp <= 0x7A) return true; // a-z
    if (cp >= 0x0600 && cp <= 0x06FF) return true; // Arabic
    if (cp >= 0x0750 && cp <= 0x077F) return true; // Arabic Supplement
    if (cp >= 0x08A0 && cp <= 0x08FF) return true; // Arabic Extended-A
    if (cp >= 0xFB50 && cp <= 0xFDFF) return true; // presentation A
    if (cp >= 0xFE70 && cp <= 0xFEFF) return true; // presentation B
    if (cp >= 0x00C0 && cp <= 0x024F) return true; // Latin Extended
    return false;
  }
}
