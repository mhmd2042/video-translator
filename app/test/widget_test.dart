import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:video_translator/theme.dart';

void main() {
  test('AppTheme provides a dark theme with primary color', () {
    final theme = AppTheme.dark;
    expect(theme.brightness, Brightness.dark);
    expect(theme.colorScheme.primary, AppColors.primary);
  });

  test('AppColors constants are defined', () {
    expect(AppColors.bg, const Color(0xFF0F0F1E));
    expect(AppColors.primary, const Color(0xFF7C4DFF));
  });
}
