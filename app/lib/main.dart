import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'providers/providers.dart';
import 'screens/home_screen.dart';
import 'screens/setup_screen.dart';
import 'theme.dart';

void main() {
  runApp(const ProviderScope(child: VideoTranslatorApp()));
}

class VideoTranslatorApp extends StatelessWidget {
  const VideoTranslatorApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'مترجم الفيديو',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.dark,
      locale: const Locale('ar'),
      supportedLocales: const [Locale('ar'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: const _ServerGate(),
    );
  }
}

/// Decides whether to show [SetupScreen] or [HomeScreen] based on whether
/// a server address has been previously configured.
class _ServerGate extends ConsumerWidget {
  const _ServerGate();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ready = ref.watch(serverReadyProvider);
    return ready.when(
      loading: () => const Scaffold(
        body: Center(
          child: CircularProgressIndicator(color: AppColors.primary),
        ),
      ),
      error: (_, _) => const SetupScreen(),
      data: (configured) =>
          configured ? const HomeScreen() : const SetupScreen(),
    );
  }
}
