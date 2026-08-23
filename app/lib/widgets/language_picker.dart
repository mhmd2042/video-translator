import 'package:flutter/material.dart';

import '../theme.dart';

class LanguagePicker extends StatelessWidget {
  const LanguagePicker({
    super.key,
    required this.label,
    required this.value,
    required this.languages,
    required this.onChanged,
    this.allowAuto = false,
  });

  final String label;
  final String value;
  final Map<String, String> languages;
  final ValueChanged<String> onChanged;
  final bool allowAuto;

  @override
  Widget build(BuildContext context) {
    final items = <String, String>{
      if (allowAuto) 'auto': 'تلقائي (كشف تلقائي)',
      ...languages,
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: AppTextStyles.label.copyWith(
            color: AppTextStyles.label.color ?? AppColors.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.s2),
        Container(
          decoration: BoxDecoration(
            color: AppColors.surfaceLight,
            borderRadius: AppRadius.rMd,
            border: Border.all(color: AppColors.border),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: DropdownButton<String>(
            value: items.isEmpty
                ? null
                : (items.containsKey(value) ? value : items.keys.first),
            isExpanded: true,
            underline: const SizedBox.shrink(),
            dropdownColor: AppColors.surfaceLight,
            icon: const Icon(
              Icons.arrow_drop_down,
              color: AppColors.textSecondary,
            ),
            style: AppTextStyles.subtitle.copyWith(
              color: AppColors.textPrimary,
            ),
            items: items.entries
                .map(
                  (e) => DropdownMenuItem(
                    value: e.key,
                    child: Text(e.value, overflow: TextOverflow.ellipsis),
                  ),
                )
                .toList(),
            onChanged: (v) {
              if (v != null) onChanged(v);
            },
          ),
        ),
      ],
    );
  }
}
