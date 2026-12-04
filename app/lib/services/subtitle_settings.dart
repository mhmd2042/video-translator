// Persistence for the subtitle features: appearance style, the
// dual-language toggle and the user glossary. All three live in
// SharedPreferences on the device (no server round trip, no token).
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'glossary.dart';
import 'subtitle_style.dart';

class SubtitleSettingsStore {
  static const _styleKey = 'subtitle_style';
  static const _dualKey = 'dual_subtitles';
  static const _glossaryKey = 'glossary';

  /// Item 4: global subtitle timing shift in milliseconds, applied at
  /// preview / export / burn time. Range -30000..+30000 (clamped).
  static const _shiftKey = 'subtitle_timing_shift_ms';
  static const int maxShiftMs = 30000;

  static Future<int> loadShiftMs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final v = prefs.getInt(_shiftKey) ?? 0;
      return v.clamp(-maxShiftMs, maxShiftMs);
    } catch (_) {
      return 0;
    }
  }

  static Future<void> saveShiftMs(int ms) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_shiftKey, ms.clamp(-maxShiftMs, maxShiftMs));
  }

  static Future<SubtitleStyle> loadStyle() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_styleKey);
      if (raw == null || raw.isEmpty) return SubtitleStyle.defaults;
      final json = jsonDecode(raw);
      if (json is Map<String, dynamic>) {
        return SubtitleStyle.fromJson(json);
      }
      return SubtitleStyle.defaults;
    } catch (_) {
      return SubtitleStyle.defaults;
    }
  }

  static Future<void> saveStyle(SubtitleStyle style) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_styleKey, jsonEncode(style.toJson()));
  }

  /// Whether subtitles show original + translation together (dual mode).
  static Future<bool> loadDual() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_dualKey) ?? false;
  }

  static Future<void> saveDual(bool dual) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_dualKey, dual);
  }

  /// Item 5: whether the `[1]` speaker prefix is shown in preview /
  /// export / burn. Off hides the labels without deleting them (they can
  /// still be fixed in the editor).
  static const _showSpeakersKey = 'show_speaker_labels';

  static Future<bool> loadShowSpeakers() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_showSpeakersKey) ?? true;
  }

  static Future<void> saveShowSpeakers(bool show) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_showSpeakersKey, show);
  }

  /// Item 7: strip hesitation sounds ("um", "إممم"...) from the transcript
  /// before translation. On by default; applies to new transcriptions.
  static const _removeFillersKey = 'remove_filler_words';

  static Future<bool> loadRemoveFillers() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_removeFillersKey) ?? true;
  }

  static Future<void> saveRemoveFillers(bool remove) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_removeFillersKey, remove);
  }

  static Future<Glossary> loadGlossary() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_glossaryKey);
      if (raw == null || raw.isEmpty) return const Glossary();
      return Glossary.fromJson(jsonDecode(raw));
    } catch (_) {
      return const Glossary();
    }
  }

  static Future<void> saveGlossary(Glossary glossary) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_glossaryKey, jsonEncode(glossary.toJson()));
  }
}
