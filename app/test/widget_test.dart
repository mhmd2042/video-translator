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
    expect(AppColors.bg, const Color(0xFF09090D));
    expect(AppColors.primary, const Color(0xFF1E88E5));
  });
}
