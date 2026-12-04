// Subtitle appearance settings: font size, colour, outline, background
// and position, plus the dual-language toggle and the global timing
// shift (Item 4). Everything is saved to the device as soon as it changes
// and applies to the preview and to the next burn (sent to the server as
// the `subtitle_style` burn field; the shift is applied to the SRT lines
// before they are sent).
import 'package:flutter/material.dart';

import '../services/subtitle_settings.dart';
import '../services/subtitle_style.dart';
import '../theme.dart';

class SubtitleSettingsScreen extends StatefulWidget {
  const SubtitleSettingsScreen({super.key});

  @override
  State<SubtitleSettingsScreen> createState() =>
      _SubtitleSettingsScreenState();
}

class _SubtitleSettingsScreenState extends State<SubtitleSettingsScreen> {
  SubtitleStyle _style = SubtitleStyle.defaults;
  bool _dual = false;
  bool _showSpeakers = true;
  bool _removeFillers = true;
  int _shiftMs = 0;
  bool _loading = true;

  static const _colors = <String, String>{
    'أبيض': 'FFFFFF',
    'أصفر': 'FFE600',
    'سماوي': '00E5FF',
    'أخضر': '00E676',
    'برتقالي': 'FF9100',
    'وردي': 'FF4081',
  };

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final style = await SubtitleSettingsStore.loadStyle();
    final dual = await SubtitleSettingsStore.loadDual();
    final showSpeakers = await SubtitleSettingsStore.loadShowSpeakers();
    final removeFillers = await SubtitleSettingsStore.loadRemoveFillers();
    final shiftMs = await SubtitleSettingsStore.loadShiftMs();
    if (!mounted) return;
    setState(() {
      _style = style;
      _dual = dual;
      _showSpeakers = showSpeakers;
      _removeFillers = removeFillers;
      _shiftMs = shiftMs;
      _loading = false;
    });
  }

  Future<void> _updateShowSpeakers(bool show) async {
    setState(() => _showSpeakers = show);
    await SubtitleSettingsStore.saveShowSpeakers(show);
  }

  Future<void> _updateRemoveFillers(bool remove) async {
    setState(() => _removeFillers = remove);
    await SubtitleSettingsStore.saveRemoveFillers(remove);
  }

  Future<void> _updateShift(int ms) async {
    setState(() => _shiftMs = ms);
    await SubtitleSettingsStore.saveShiftMs(ms);
  }

  String get _shiftLabel {
    if (_shiftMs == 0) return 'بدون إزاحة';
    final s = (_shiftMs.abs() / 1000).toStringAsFixed(1);
    return _shiftMs > 0 ? '+$s ثانية (تأخير)' : '-$s ثانية (تقديم)';
  }

  Future<void> _updateStyle(SubtitleStyle style) async {
    setState(() => _style = style);
    await SubtitleSettingsStore.saveStyle(style);
  }

  Future<void> _updateDual(bool dual) async {
    setState(() => _dual = dual);
    await SubtitleSettingsStore.saveDual(dual);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('إعدادات الترجمة')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
              children: [
                _buildPreview(),
                const SizedBox(height: 16),
                SwitchListTile(
                  title: const Text('ترجمة مزدوجة'),
                  subtitle: const Text(
                    'يعرض النص الأصلي فوق الترجمة في المعاينة والحرق والتصدير الثنائي',
                  ),
                  value: _dual,
                  onChanged: _updateDual,
                  contentPadding: EdgeInsets.zero,
                ),
                SwitchListTile(
                  title: const Text('إظهار تسميات المتحدثين'),
                  subtitle: const Text(
                    'يُظهر [1] و[2] قبل أسطر كل متحدث في المعاينة والتصدير والحرق. التسميات التلقائية تخمين مبني على فترات الصمت وقد تخطئ — صحّحها من شاشة تحرير الترجمة.',
                  ),
                  value: _showSpeakers,
                  onChanged: _updateShowSpeakers,
                  contentPadding: EdgeInsets.zero,
                ),
                SwitchListTile(
                  title: const Text('إزالة كلمات الحشو'),
                  subtitle: const Text(
                    'يحذف أصوات التردد مثل um وuh و«إممم» من التفريغ قبل الترجمة، فلا تظهر في الترجمة. يسري على التفريغات الجديدة فقط.',
                  ),
                  value: _removeFillers,
                  onChanged: _updateRemoveFillers,
                  contentPadding: EdgeInsets.zero,
                ),
                const Divider(),
                _sectionTitle('إزاحة التوقيت العامة'),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        _shiftLabel,
                        style: AppTextStyles.bodySmall,
                      ),
                    ),
                    if (_shiftMs != 0)
                      TextButton(
                        onPressed: () => _updateShift(0),
                        child: const Text('إعادة تعيين'),
                      ),
                  ],
                ),
                Slider(
                  value: _shiftMs / 1000,
                  min: -10,
                  max: 10,
                  divisions: 40,
                  label: _shiftLabel,
                  onChanged: (v) => _updateShift((v * 1000).round()),
                ),
                Text(
                  'تُزاح كل الترجمة بهذا المقدار في المعاينة والتصدير والحرق القادم. لا تغيّر المقاطع المحفوظة — يمكنك تعديلها أو إلغاؤها في أي وقت.',
                  style: AppTextStyles.bodySmall.copyWith(
                    color: AppColors.textSecondary,
                  ),
                ),
                const Divider(),
                _sectionTitle('حجم الخط'),
                Slider(
                  value: _style.fontSize.toDouble(),
                  min: 16,
                  max: 40,
                  divisions: 12,
                  label: '${_style.fontSize}',
                  onChanged: (v) =>
                      _updateStyle(_style.copyWith(fontSize: v.toInt())),
                ),
                _sectionTitle('لون الخط'),
                Wrap(
                  spacing: 10,
                  children: [
                    for (final entry in _colors.entries)
                      _colorChoice(entry.key, entry.value),
                  ],
                ),
                const SizedBox(height: 12),
                _sectionTitle('سماكة الحدود'),
                Slider(
                  value: _style.outline.toDouble(),
                  min: 0,
                  max: 4,
                  divisions: 4,
                  label: '${_style.outline}',
                  onChanged: (v) =>
                      _updateStyle(_style.copyWith(outline: v.toInt())),
                ),
                _sectionTitle('الظل'),
                Slider(
                  value: _style.shadow.toDouble(),
                  min: 0,
                  max: 2,
                  divisions: 2,
                  label: '${_style.shadow}',
                  onChanged: (v) =>
                      _updateStyle(_style.copyWith(shadow: v.toInt())),
                ),
                _sectionTitle('الخلفية'),
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'none', label: Text('بدون')),
                    ButtonSegment(value: 'semi', label: Text('شبه شفافة')),
                    ButtonSegment(value: 'box', label: Text('صندوق')),
                  ],
                  selected: {_style.background},
                  onSelectionChanged: (s) =>
                      _updateStyle(_style.copyWith(background: s.first)),
                ),
                const SizedBox(height: 12),
                _sectionTitle('الموقع'),
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'bottom', label: Text('أسفل')),
                    ButtonSegment(value: 'top', label: Text('أعلى')),
                  ],
                  selected: {_style.position},
                  onSelectionChanged: (s) =>
                      _updateStyle(_style.copyWith(position: s.first)),
                ),
                const SizedBox(height: 12),
                SwitchListTile(
                  title: const Text('خط عريض'),
                  value: _style.bold,
                  onChanged: (v) => _updateStyle(_style.copyWith(bold: v)),
                  contentPadding: EdgeInsets.zero,
                ),
                const SizedBox(height: 8),
                Text(
                  'تُحفظ الإعدادات تلقائياً على الجهاز وتُطبق في المعاينة وفي الحرق القادم. الفيديوهات المحروقة سابقاً لا تتغير.',
                  style: AppTextStyles.bodySmall.copyWith(
                    color: AppColors.textSecondary,
                  ),
                ),
              ],
            ),
    );
  }

  Widget _sectionTitle(String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Text(text, style: AppTextStyles.label),
    );
  }

  Widget _colorChoice(String name, String hex) {
    final selected = _style.colorHex == hex;
    return GestureDetector(
      onTap: () => _updateStyle(_style.copyWith(colorHex: hex)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: Color(0xFF000000 | int.parse(hex, radix: 16)),
              shape: BoxShape.circle,
              border: Border.all(
                color: selected ? AppColors.primary : AppColors.border,
                width: selected ? 3 : 1,
              ),
            ),
            child: selected
                ? const Icon(Icons.check, size: 18, color: Colors.black)
                : null,
          ),
          const SizedBox(height: 4),
          Text(name, style: AppTextStyles.caption),
        ],
      ),
    );
  }

  Widget _buildPreview() {
    final shadows = <Shadow>[];
    if (_style.outline > 0) {
      final o = _style.outline.toDouble();
      for (final dx in [-o, 0.0, o]) {
        for (final dy in [-o, 0.0, o]) {
          if (dx == 0 && dy == 0) continue;
          shadows.add(
            Shadow(offset: Offset(dx, dy), blurRadius: 0, color: Colors.black),
          );
        }
      }
    }
    final sample = Text(
      _dual ? 'Hello, how are you?\nمرحباً، كيف حالك؟' : 'مرحباً، كيف حالك؟',
      textAlign: TextAlign.center,
      style: TextStyle(
        color: Color(_style.flutterColorValue),
        fontSize: _style.fontSize.toDouble(),
        fontWeight: _style.bold ? FontWeight.w700 : FontWeight.w400,
        shadows: shadows,
      ),
    );
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 16),
      decoration: BoxDecoration(
        color: Colors.black,
        borderRadius: AppRadius.rMd,
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        children: [
          if (_style.position == 'top') ...[
            _previewBox(sample),
            const SizedBox(height: 60),
            const Text(
              'معاينة الشكل',
              style: TextStyle(color: Colors.white38, fontSize: 12),
            ),
          ] else ...[
            const Text(
              'معاينة الشكل',
              style: TextStyle(color: Colors.white38, fontSize: 12),
            ),
            const SizedBox(height: 60),
            _previewBox(sample),
          ],
        ],
      ),
    );
  }

  Widget _previewBox(Widget sample) {
    if (_style.background == 'none') return sample;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      color: _style.background == 'box'
          ? Colors.black
          : Colors.black.withValues(alpha: 0.55),
      child: sample,
    );
  }
}
