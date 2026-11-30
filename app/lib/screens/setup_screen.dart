import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/providers.dart';
import '../services/api_service.dart';
import '../theme.dart';
import '../widgets/app_logo.dart';

class SetupScreen extends ConsumerStatefulWidget {
  const SetupScreen({super.key});

  @override
  ConsumerState<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends ConsumerState<SetupScreen> {
  final _controller = TextEditingController();
  bool _testing = false;
  bool _testedOk = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _normalize() {
    var url = _controller.text.trim();
    url = url.replaceAll(RegExp(r'/$'), '');
    if (url.isNotEmpty && !url.startsWith('http')) url = 'http://$url';
    final uri = Uri.tryParse(url);
    if (uri != null &&
        uri.scheme == 'https' &&
        RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(uri.host)) {
      url = url.replaceFirst('https://', 'http://');
    }
    _controller.text = url;
  }

  Future<void> _testConnection() async {
    _normalize();
    final url = _controller.text.trim();
    if (url.isEmpty) {
      setState(() => _error = 'أدخل عنوان الخادم');
      return;
    }
    setState(() {
      _testing = true;
      _testedOk = false;
      _error = null;
    });
    final ok = await ApiService.testServerUrl(url);
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testedOk = ok;
      _error = ok ? null : 'تعذر الاتصال بالخادم. تأكد من العنوان والشبكة.';
    });
  }

  Future<void> _save() async {
    _normalize();
    final url = _controller.text.trim();
    if (url.isEmpty || !_testedOk) return;
    final api = ref.read(apiServiceProvider);
    await api.reconnect(url);
    await api.setDiscoveryAnchor(url);
    if (!mounted) return;
    ref.invalidate(serverReadyProvider);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            children: [
              const Spacer(flex: 2),
              const AppLogo(size: 56),
              const SizedBox(height: AppSpacing.s4),
              Text(
                'مترجم الفيديو',
                style: AppTextStyles.title.copyWith(fontSize: 22),
              ),
              const SizedBox(height: AppSpacing.s2),
              Text(
                'للمتابعة، أدخل عنوان سيرفر الترجمة',
                style: AppTextStyles.body.copyWith(
                  color: AppColors.textSecondary,
                ),
              ),
              const Spacer(flex: 1),
              TextField(
                controller: _controller,
                keyboardType: TextInputType.url,
                textAlign: TextAlign.center,
                textDirection: TextDirection.ltr,
                decoration: const InputDecoration(
                  hintText: 'http://192.168.1.15:8080',
                  prefixIcon: Icon(Icons.dns, size: 20),
                ),
                onChanged: (_) => setState(() {
                  _testedOk = false;
                  _error = null;
                }),
                onSubmitted: (_) => _testConnection(),
              ),
              if (_error != null) ...[
                const SizedBox(height: AppSpacing.s2),
                Text(
                  _error!,
                  style: AppTextStyles.caption.copyWith(
                    color: AppColors.danger,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
              if (_testedOk) ...[
                const SizedBox(height: AppSpacing.s2),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(
                      Icons.check_circle,
                      color: AppColors.success,
                      size: 16,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      'تم الاتصال بنجاح',
                      style: AppTextStyles.caption.copyWith(
                        color: AppColors.success,
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: AppSpacing.s4),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton(
                  onPressed: _testing ? null : _testConnection,
                  child: _testing
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('اختبار الاتصال'),
                ),
              ),
              const SizedBox(height: AppSpacing.s2),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: _testedOk ? _save : null,
                  child: const Text('حفظ والمتابعة'),
                ),
              ),
              const SizedBox(height: AppSpacing.s3),
              Text(
                'السيرفر يعمل على جهاز منفصل (Termux أو سيرفر لينوكس)',
                style: AppTextStyles.caption.copyWith(
                  color: AppColors.textDisabled,
                ),
                textAlign: TextAlign.center,
              ),
              const Spacer(flex: 2),
            ],
          ),
        ),
      ),
    );
  }
}
