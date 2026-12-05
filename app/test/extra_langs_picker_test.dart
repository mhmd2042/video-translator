import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:video_translator/theme.dart';
import 'package:video_translator/widgets/extra_langs_picker.dart';

/// The full language list the server returns (~40 entries). With the
/// old unbounded chips grid this list overflowed the home screen by
/// 286 px on the Redmi; the grid was then replaced by a single field
/// that opens a scrollable bottom sheet.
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
          // single field must fit.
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

  testWidgets('single field never overflows its bounds (dark)',
      (tester) async {
    await pumpPicker(
      tester,
      selected: const {},
      onToggle: (_, _) {},
    );
    // Flutter reports a layout overflow as an exception during pump.
    expect(tester.takeException(), isNull);
    // One compact field, no chips grid on the home screen.
    expect(find.text('اختر لغات إضافية…'), findsOneWidget);
    expect(find.text('Français'), findsNothing);
  });

  testWidgets('tap the field opens the sheet, pick a language, confirm',
      (tester) async {
    final selected = <String>{};
    await pumpPicker(
      tester,
      selected: selected,
      onToggle: (lang, on) =>
          on ? selected.add(lang) : selected.remove(lang),
    );

    await tester.tap(find.text('اختر لغات إضافية…'));
    await tester.pumpAndSettle();
    expect(find.text('اختر لغات إضافية'), findsOneWidget);
    expect(find.text('Français'), findsOneWidget);
    expect(find.text('Español'), findsOneWidget);

    await tester.tap(find.text('Français'));
    await tester.pumpAndSettle();
    expect(selected, contains('fr'));

    // Confirm button shows the count, then closes the sheet.
    await tester.tap(find.text('تم (1 لغة)'));
    await tester.pumpAndSettle();
    expect(find.text('اختر لغات إضافية'), findsNothing);

    // Re-pump with the new selection: the field now names it.
    await pumpPicker(
      tester,
      selected: selected,
      onToggle: (_, _) {},
    );
    expect(find.text('Français'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('search inside the sheet filters the list', (tester) async {
    await pumpPicker(
      tester,
      selected: const {},
      onToggle: (_, _) {},
    );
    await tester.tap(find.text('اختر لغات إضافية…'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'fra');
    await tester.pumpAndSettle();
    expect(find.text('Français'), findsOneWidget);
    expect(find.text('Español'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('picked languages show in the field (light)', (tester) async {
    await pumpPicker(
      tester,
      selected: const {'en', 'fr'},
      onToggle: (_, _) {},
      theme: ThemeData.light(),
    );
    expect(tester.takeException(), isNull);
    expect(find.text('English، Français'), findsOneWidget);
    expect(find.textContaining('ستُترجم إلى 2 لغات إضافية'), findsOneWidget);
  });
}
