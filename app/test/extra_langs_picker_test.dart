import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:video_translator/theme.dart';
import 'package:video_translator/widgets/extra_langs_picker.dart';

/// The full language list the server returns (~40 entries). With the
/// old unbounded grid this list overflowed the home screen by 286 px
/// on the Redmi.
const _langs = <String, String>{
  'auto': 'تلقائي (كشف تلقائي)',
  'ar': 'العربية',
  'en': 'English',
  'fr': 'Français',
  'es': 'Español',
  'de': 'Deutsch',
  'pt': 'Português',
  'ru': 'Русский',
  'tr': 'Türkçe',
  'hi': 'हिन्दी',
  'ur': 'اردو',
  'fa': 'فارسی',
  'id': 'Bahasa Indonesia',
  'zh': '中文',
  'ko': '한국어',
  'ja': '日本語',
  'pl': 'Polski',
  'th': 'ไทย',
  'vi': 'Tiếng Việt',
  'el': 'Ελληνικά',
  'he': 'עברית',
  'uk': 'Українська',
  'fi': 'Suomi',
  'no': 'Norsk',
  'da': 'Dansk',
  'sv': 'Svenska',
  'hu': 'Magyar',
  'ro': 'Română',
  'cs': 'Čeština',
  'kk': 'Қазақша',
  'az': 'Azərbaycanca',
  'bg': 'Български',
  'ms': 'Bahasa Melayu',
  'bn': 'বাংলা',
  'ta': 'தமிழ்',
  'lv': 'Latviešu',
  'sq': 'Shqip',
  'is': 'Íslenska',
  'fil': 'Filipino',
  'lt': 'Lietuvių',
};

void main() {
  Future<void> pumpPicker(
    WidgetTester tester, {
    required Set<String> selected,
    required void Function(String lang, bool on) onToggle,
    ThemeData? theme,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: theme ?? AppTheme.dark,
        home: Scaffold(
          // Tight box: the old unbounded grid overflowed it, the
          // fixed-height scrollable grid must fit.
          body: SizedBox(
            width: 392,
            height: 300,
            child: ExtraLangsPicker(
              languages: _langs,
              targetLang: 'ar',
              selected: selected,
              onToggle: onToggle,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('extra languages grid never overflows its bounds (dark)',
      (tester) async {
    final selected = <String>{};
    await pumpPicker(
      tester,
      selected: selected,
      onToggle: (lang, on) =>
          on ? selected.add(lang) : selected.remove(lang),
    );
    // Flutter reports a layout overflow as an exception during pump.
    expect(tester.takeException(), isNull);

    // Chips are present and tappable; selection behaviour is unchanged.
    expect(find.text('Français'), findsOneWidget);
    await tester.tap(find.text('Français'));
    expect(selected, contains('fr'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('extra languages grid never overflows its bounds (light)',
      (tester) async {
    await pumpPicker(
      tester,
      selected: const {'en', 'fr'},
      onToggle: (_, _) {},
      theme: ThemeData.light(),
    );
    expect(tester.takeException(), isNull);
    expect(find.textContaining('ستُترجم إلى 2 لغات إضافية'), findsOneWidget);
  });
}
