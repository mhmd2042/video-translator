import 'package:flutter/material.dart';

import '../theme.dart';

/// Single-field extra target languages picker for the home screen.
///
/// The user rejected the chips grid as messy, so the picker is now one
/// compact field: tap it and the remaining languages appear in a
/// scrollable bottom sheet — scroll until you find the language you
/// want, tap it to toggle it, then confirm. The field itself stays a
/// single row inside the card and can never overflow (the grid it
/// replaced once overflowed the home screen by 286 px).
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

  /// Called with (language code, now selected) when a language is toggled.
  final void Function(String lang, bool selected) onToggle;

  /// Languages offered as extras, in server order.
  List<MapEntry<String, String>> get _offered => languages.entries
      .where((e) => e.key != 'auto' && e.key != targetLang)
      .toList();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final offered = _offered;
    final pickedNames = offered
        .where((e) => selected.contains(e.key))
        .map((e) => e.value)
        .toList();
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
        InkWell(
          onTap: () => _openSheet(context, offered),
          borderRadius: BorderRadius.circular(12),
          child: Container(
            padding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            decoration: BoxDecoration(
              color: scheme.surface,
              border: Border.all(color: scheme.outline),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    pickedNames.isEmpty
                        ? 'اختر لغات إضافية…'
                        : pickedNames.join('، '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTextStyles.body.copyWith(
                      color: pickedNames.isEmpty
                          ? scheme.onSurfaceVariant
                          : scheme.onSurface,
                    ),
                  ),
                ),
                if (selected.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: scheme.primary,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '${selected.length}',
                      style: AppTextStyles.bodySmall.copyWith(
                        color: scheme.onPrimary,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 4),
                Icon(Icons.keyboard_arrow_down,
                    color: scheme.onSurfaceVariant),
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

  void _openSheet(
      BuildContext context, List<MapEntry<String, String>> offered) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => _ExtraLangsSheet(
        offered: offered,
        selected: selected,
        onToggle: onToggle,
      ),
    );
  }
}

/// Bottom sheet with a search box and a scrollable multi-select list of
/// the remaining languages. Tapping a row toggles that language right
/// away (the parent state is updated through [onToggle] on every tap),
/// and «تم» just closes the sheet.
class _ExtraLangsSheet extends StatefulWidget {
  const _ExtraLangsSheet({
    required this.offered,
    required this.selected,
    required this.onToggle,
  });

  final List<MapEntry<String, String>> offered;
  final Set<String> selected;
  final void Function(String lang, bool selected) onToggle;

  @override
  State<_ExtraLangsSheet> createState() => _ExtraLangsSheetState();
}

class _ExtraLangsSheetState extends State<_ExtraLangsSheet> {
  late final Set<String> _picked = Set.of(widget.selected);
  String _query = '';

  List<MapEntry<String, String>> get _visible {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return widget.offered;
    return widget.offered
        .where((e) =>
            e.value.toLowerCase().contains(q) ||
            e.key.toLowerCase().contains(q))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final visible = _visible;
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.75,
        child: Column(
          children: [
            const SizedBox(height: 8),
            Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: scheme.outline,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'اختر لغات إضافية',
                      style: AppTextStyles.subtitle.copyWith(
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  if (_picked.isNotEmpty)
                    TextButton(
                      onPressed: () {
                        for (final code in _picked.toList()) {
                          widget.onToggle(code, false);
                        }
                        setState(_picked.clear);
                      },
                      child: const Text('مسح الكل'),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                onChanged: (v) => setState(() => _query = v),
                decoration: InputDecoration(
                  hintText: 'ابحث عن لغة…',
                  prefixIcon: const Icon(Icons.search),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 12),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: visible.isEmpty
                  ? const Center(child: Text('لا توجد لغة مطابقة'))
                  : ListView.builder(
                      itemCount: visible.length,
                      itemBuilder: (context, index) {
                        final entry = visible[index];
                        final isPicked = _picked.contains(entry.key);
                        return ListTile(
                          title: Text(entry.value),
                          trailing: isPicked
                              ? Icon(Icons.check_circle,
                                  color: scheme.primary)
                              : Icon(Icons.circle_outlined,
                                  color: scheme.onSurfaceVariant),
                          onTap: () {
                            final now = !isPicked;
                            setState(() {
                              if (now) {
                                _picked.add(entry.key);
                              } else {
                                _picked.remove(entry.key);
                              }
                            });
                            widget.onToggle(entry.key, now);
                          },
                        );
                      },
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(
                    _picked.isEmpty
                        ? 'تم'
                        : 'تم (${_picked.length} ${_picked.length == 1 ? 'لغة' : 'لغات'})',
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
