// User glossary: terms that must always translate to one fixed
// translation (names, brands, technical words). Saved on the device and
// applied during translation via placeholder protection (see
// services/glossary.dart): the term is shielded before the text is sent
// to the server and restored with its fixed translation afterwards.
import 'package:flutter/material.dart';

import '../services/glossary.dart';
import '../services/subtitle_settings.dart';
import '../theme.dart';

class GlossaryScreen extends StatefulWidget {
  const GlossaryScreen({super.key});

  @override
  State<GlossaryScreen> createState() => _GlossaryScreenState();
}

class _GlossaryScreenState extends State<GlossaryScreen> {
  Glossary _glossary = const Glossary();
  bool _loading = true;
  final _termController = TextEditingController();
  final _replacementController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _termController.dispose();
    _replacementController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final g = await SubtitleSettingsStore.loadGlossary();
    if (!mounted) return;
    setState(() {
      _glossary = g;
      _loading = false;
    });
  }

  Future<void> _save(Glossary g) async {
    setState(() => _glossary = g);
    await SubtitleSettingsStore.saveGlossary(g);
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 3)),
    );
  }

  Future<void> _add() async {
    final term = _termController.text.trim();
    final replacement = _replacementController.text.trim();
    if (term.isEmpty || replacement.isEmpty) {
      _showSnack('اكتب المصطلح وترجمته الثابتة');
      return;
    }
    if (_glossary.entries.any(
      (e) => e.term.toLowerCase() == term.toLowerCase(),
    )) {
      _showSnack('هذا المصطلح موجود بالفعل — عدّله من القائمة');
      return;
    }
    await _save(
      Glossary([
        ..._glossary.entries,
        GlossaryEntry(term: term, replacement: replacement),
      ]),
    );
    _termController.clear();
    _replacementController.clear();
    _showSnack('أُضيف «$term» إلى القاموس');
  }

  Future<void> _edit(int index) async {
    final entry = _glossary.entries[index];
    final termController = TextEditingController(text: entry.term);
    final replacementController = TextEditingController(
      text: entry.replacement,
    );
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text('تعديل المصطلح'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: termController,
              decoration: const InputDecoration(labelText: 'المصطلح'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: replacementController,
              decoration: const InputDecoration(labelText: 'الترجمة الثابتة'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('حفظ'),
          ),
        ],
      ),
    );
    final term = termController.text.trim();
    final replacement = replacementController.text.trim();
    termController.dispose();
    replacementController.dispose();
    if (saved != true) return;
    if (term.isEmpty || replacement.isEmpty) {
      _showSnack('المصطلح وترجمته لا يمكن أن يكونا فارغين');
      return;
    }
    final entries = List<GlossaryEntry>.from(_glossary.entries);
    entries[index] = GlossaryEntry(term: term, replacement: replacement);
    await _save(Glossary(entries));
  }

  Future<void> _delete(int index) async {
    final entry = _glossary.entries[index];
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text('حذف المصطلح؟'),
        content: Text('سيُحذف «${entry.term}» من القاموس.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text(
              'حذف',
              style: TextStyle(color: AppColors.danger),
            ),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final entries = List<GlossaryEntry>.from(_glossary.entries)
      ..removeAt(index);
    await _save(Glossary(entries));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('قاموس المصطلحات')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : SafeArea(
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                    child: Text(
                      'كلمات تُترجم دائماً بنفس الترجمة الثابتة (أسماء أشخاص، علامات، مصطلحات تقنية). تُطبق أثناء الترجمة على الفيديوهات الجديدة.',
                      style: AppTextStyles.bodySmall.copyWith(
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _termController,
                            decoration: const InputDecoration(
                              labelText: 'المصطلح',
                              hintText: 'مثال: Mohammed',
                            ),
                          ),
                        ),
                        const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 6),
                          child: Icon(
                            Icons.arrow_forward,
                            color: AppColors.textSecondary,
                            size: 16,
                          ),
                        ),
                        Expanded(
                          child: TextField(
                            controller: _replacementController,
                            decoration: const InputDecoration(
                              labelText: 'الترجمة الثابتة',
                              hintText: 'مثال: محمد',
                            ),
                            onSubmitted: (_) => _add(),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton.filled(
                          onPressed: _add,
                          icon: const Icon(Icons.add),
                          tooltip: 'إضافة',
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  Expanded(
                    child: _glossary.entries.isEmpty
                        ? Center(
                            child: Text(
                              'القاموس فارغ — أضف أول مصطلح من الأعلى',
                              style: AppTextStyles.body.copyWith(
                                color: AppColors.textSecondary,
                              ),
                            ),
                          )
                        : ListView.builder(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            itemCount: _glossary.entries.length,
                            itemBuilder: (context, i) {
                              final e = _glossary.entries[i];
                              return Card(
                                margin: const EdgeInsets.only(bottom: 6),
                                child: ListTile(
                                  title: Text(e.term),
                                  subtitle: Text('← ${e.replacement}'),
                                  trailing: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      IconButton(
                                        onPressed: () => _edit(i),
                                        icon: const Icon(Icons.edit, size: 20),
                                        tooltip: 'تعديل',
                                      ),
                                      IconButton(
                                        onPressed: () => _delete(i),
                                        icon: const Icon(
                                          Icons.delete_outline,
                                          size: 20,
                                        ),
                                        color: AppColors.danger,
                                        tooltip: 'حذف',
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
    );
  }
}
