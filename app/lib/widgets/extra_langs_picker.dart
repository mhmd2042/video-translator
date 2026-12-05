import 'package:flutter/material.dart';

import '../theme.dart';

/// Extra target languages picker for the home screen.
///
/// The chips grid is bounded to a fixed height and scrolls inside the
/// card, so it can never overflow the screen however many languages
/// the server lists. Before this, the grid grew unbounded and
/// overflowed the home screen by 286 px on the Redmi (the yellow/black
/// "BOTTOM OVERFLOWED" strip).
class ExtraLangsPicker extends StatelessWidget {
  const ExtraLangsPicker({
    super.key,
    required this.languages,
    required this.targetLang,
    required this.selected,
    required this.onToggle,
  });

  /// All languages the server offers (code -> display name).
  final Map<String, String> languages;

  /// The primary target language — never offered as an extra.
  final String targetLang;

  /// Currently picked extra languages.
  final Set<String> selected;

  /// Called with (language code, now selected) when a chip is tapped.
  final void Function(String lang, bool selected) onToggle;

  /// Visible height of the scrollable chips area: about 4 rows of chips.
  static const double gridHeight = 180;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'لغات ترجمة إضافية (من نفس التفريغ)',
          style: AppTextStyles.label.copyWith(
            color: AppTextStyles.label.color ?? AppColors.textSecondary,
          ),
        ),
        const SizedBox(height: 4),
        SizedBox(
          height: gridHeight,
          child: SingleChildScrollView(
            child: Wrap(
              spacing: 6,
              runSpacing: 2,
              children: [
                for (final entry in languages.entries)
                  if (entry.key != 'auto' && entry.key != targetLang)
                    FilterChip(
                      label: Text(entry.value),
                      selected: selected.contains(entry.key),
                      onSelected: (on) => onToggle(entry.key, on),
                    ),
              ],
            ),
          ),
        ),
        if (selected.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              'ستُترجم إلى ${selected.length} ${selected.length == 1 ? 'لغة إضافية' : 'لغات إضافية'} إضافة إلى ${languages[targetLang] ?? targetLang} — المعاينة والتصدير متاحان لكل لغة.',
              style: AppTextStyles.bodySmall.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
          ),
      ],
    );
  }
}
