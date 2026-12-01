import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/doc_job.dart';
import '../providers/providers.dart';
import '../services/api_service.dart';
import '../theme.dart';
import '../widgets/doc_job_card.dart';
import '../widgets/empty_state.dart';
import '../widgets/language_picker.dart';

class DocScreen extends ConsumerStatefulWidget {
  const DocScreen({super.key});

  @override
  ConsumerState<DocScreen> createState() => _DocScreenState();
}

class _DocScreenState extends ConsumerState<DocScreen> {
  static const _ocrLangs = {
    'en',
    'ja',
    'ko',
    'zh',
    'fr',
    'de',
    'es',
    'pt',
    'it',
    'ru',
    'ar',
    'hi',
    'tr',
  };

  Map<String, String> _languages = {};
  String _mode = 'novel';
  String _sourceLang = 'auto';
  String _targetLang = 'ar';
  List<DocJob> _jobs = [];
  bool _loading = true;
  bool _submitting = false;
  Timer? _pollTimer;

  /// The centrally-managed [ApiService] singleton (initialized once at app
  /// startup, with its own health polling + SSE/poll subscriptions).
  ApiService get _api => ref.read(apiServiceProvider);

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    await _api.ensureInitialized();
    await _loadLanguages();
    await _refresh();
    _pollTimer = Timer.periodic(const Duration(seconds: 3), (_) => _refresh());
  }

  Future<void> _loadLanguages() async {
    try {
      final langs = await _api.fetchLanguages();
      if (mounted) setState(() => _languages = langs);
    } catch (_) {}
  }

  Map<String, String> get _sourceCandidates {
    final m = Map<String, String>.from(_languages);
    if (_mode == 'manga') {
      m.removeWhere((k, _) => !_ocrLangs.contains(k));
    }
    return m;
  }

  Future<void> _refresh() async {
    try {
      final jobs = await _api.fetchDocJobs();
      if (!mounted) return;
      setState(() {
        _jobs = jobs;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _pickAndSubmit() async {
    if (_mode == 'novel') {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['txt', 'epub'],
        allowMultiple: true,
      );
      if (result == null || result.files.isEmpty) return;
      await _submit(
        files: result.files
            .map((f) => File(f.path!))
            .where((f) => f.existsSync())
            .toList(),
        method: _api.translateNovel,
      );
    } else {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['png', 'jpg', 'jpeg', 'webp', 'bmp', 'zip'],
        allowMultiple: true,
      );
      if (result == null || result.files.isEmpty) return;
      await _submit(
        files: result.files
            .map((f) => File(f.path!))
            .where((f) => f.existsSync())
            .toList(),
        method: _api.translateManga,
      );
    }
  }

  Future<void> _submit({
    required List<File> files,
    required Future<Map<String, dynamic>> Function({
      required List<File> files,
      required String sourceLang,
      required String targetLang,
    })
    method,
  }) async {
    if (files.isEmpty) return;
    setState(() => _submitting = true);
    try {
      await method(
        files: files,
        sourceLang: _sourceLang,
        targetLang: _targetLang,
      );
      await _refresh();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('تعذر الإرسال: $e')));
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  static const _mediaChannel = MethodChannel(
    'com.videotrans.video_translator/media',
  );

  Future<void> _download(DocJob job) async {
    final outUrl = job.outputUrl;
    if (outUrl == null) throw Exception('لا يوجد ملف جاهز للتحميل');
    final io = HttpClient()
      ..connectionTimeout = const Duration(minutes: 2)
      ..idleTimeout = const Duration(minutes: 5);
    final client = IOClient(io);
    http.Response res;
    try {
      res = await client.get(
        Uri.parse('${_api.baseUrl}$outUrl'),
        headers: _api.authHeaders,
      );
    } finally {
      client.close();
    }
    if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');

    final ext = (job.outputName ?? '').contains('.')
        ? '.${(job.outputName ?? '').split('.').last}'
        : (job.type == 'manga' ? '.zip' : '.txt');
    final base = job.filename.split('.').first;
    final name = '$base${job.type == 'manga' ? '_manga' : '_translated'}$ext';
    final mime = ext == '.epub'
        ? 'application/epub+zip'
        : ext == '.zip'
        ? 'application/zip'
        : 'text/plain';

    final dir = await getApplicationDocumentsDirectory();
    final temp = File('${dir.path}/$name');
    await temp.writeAsBytes(res.bodyBytes);

    String savedPath;
    String? savedTo;
    try {
      savedPath =
          await _mediaChannel.invokeMethod<String>('saveFile', {
            'path': temp.path,
            'displayName': name,
            'mime': mime,
          }) ??
          temp.path;
      if (savedPath != temp.path) savedTo = savedPath;
    } on PlatformException {
      savedPath = temp.path;
    }

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          savedTo != null
              ? 'تم الحفظ في: $savedTo'
              : 'تم الحفظ في: ${temp.path}',
        ),
        duration: const Duration(seconds: 4),
      ),
    );
  }

  Future<void> _delete(DocJob job) async {
    try {
      await _api.deleteDocJob(job.id);
    } catch (_) {}
    if (mounted) setState(() => _jobs.removeWhere((j) => j.id == job.id));
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new),
          onPressed: () => Navigator.pop(context),
          color: AppColors.textPrimary,
        ),
        title: Text('الروايات والمانجا', style: AppTextStyles.title),
      ),
      body: SafeArea(
        child: RefreshIndicator(
          color: AppColors.primary,
          onRefresh: () async {
            try {
              final jobs = await _api.fetchDocJobs();
              if (mounted) setState(() => _jobs = jobs);
            } catch (_) {}
          },
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 140),
            children: [
              _buildModeSelector(),
              const SizedBox(height: AppSpacing.s3),
              _buildSettingsCard(),
              const SizedBox(height: AppSpacing.s3),
              _buildSectionTitle(),
              const SizedBox(height: AppSpacing.s2),
              ..._buildJobs(),
            ],
          ),
        ),
      ),
      bottomNavigationBar: _buildSubmitBar(),
    );
  }

  Widget _buildModeSelector() {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: AppRadius.rMd,
        border: Border.all(color: AppColors.border),
      ),
      child: SegmentedButton<String>(
        segments: const [
          ButtonSegment(value: 'novel', label: Text('رواية')),
          ButtonSegment(value: 'manga', label: Text('مانجا')),
        ],
        selected: {_mode},
        onSelectionChanged: (s) => setState(() {
          _mode = s.first;
          // Manga is Japanese by default; forcing 'auto' -> 'en' made the
          // server run English OCR on Japanese pages (garbage output).
          if (_mode == 'manga' && _sourceLang == 'auto') _sourceLang = 'ja';
          if (_mode == 'novel' && _sourceLang == '') _sourceLang = 'auto';
        }),
        style: ButtonStyle(
          foregroundColor: WidgetStatePropertyAll(AppColors.textPrimary),
          backgroundColor: WidgetStatePropertyAll(AppColors.surface),
          side: WidgetStatePropertyAll(BorderSide(color: AppColors.border)),
        ),
      ),
    );
  }

  Widget _buildSettingsCard() {
    return Container(
      padding: const EdgeInsets.all(AppSpacing.s3),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: AppRadius.rMd,
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: LanguagePicker(
                  label: _mode == 'novel' ? 'لغة المصدر' : 'لغة النص في الصور',
                  value: _sourceLang,
                  languages: _sourceCandidates,
                  onChanged: (v) => setState(() => _sourceLang = v),
                  allowAuto: _mode == 'novel',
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
                child: LanguagePicker(
                  label: 'لغة الترجمة',
                  value: _targetLang,
                  languages: _languages,
                  onChanged: (v) => setState(() => _targetLang = v),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.s2),
          Text(
            _mode == 'novel'
                ? 'تُترجم الرواية كاملة مع الحفاظ على تنسيقها الأصلي.'
                : 'تُستخرج الكلمات من الصور (OCR) وتُترجم؛ مدعومة: يابانية، كورية، صينية.',
            style: AppTextStyles.bodySmall.copyWith(
              color: AppColors.textSecondary,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionTitle() {
    return Row(
      children: [
        Text('المهام', style: AppTextStyles.subtitle),
        if (_jobs.isNotEmpty) ...[
          const SizedBox(width: 6),
          Text(
            '${_jobs.length}',
            style: AppTextStyles.caption.copyWith(
              color: AppColors.textSecondary,
            ),
          ),
        ],
        const Spacer(),
        if (_jobs.isNotEmpty)
          Text(
            _mode == 'novel' ? 'كتاب' : 'مجموعة',
            style: AppTextStyles.caption.copyWith(
              color: AppColors.textSecondary,
            ),
          ),
      ],
    );
  }

  List<Widget> _buildJobs() {
    if (_loading) {
      return const [
        Padding(
          padding: EdgeInsets.all(40),
          child: Center(
            child: CircularProgressIndicator(color: AppColors.primary),
          ),
        ),
      ];
    }
    if (_jobs.isEmpty) {
      return [
        Padding(
          padding: const EdgeInsets.all(40),
          child: EmptyState(
            icon: _mode == 'novel'
                ? Icons.menu_book_outlined
                : Icons.image_outlined,
            message: _mode == 'novel'
                ? 'لا توجد روايات بعد\nاختر ملف txt أو epub لبدء الترجمة'
                : 'لا توجد صفحات مانجا بعد\nاختر صوراً أو ملف zip لبدء الترجمة',
          ),
        ),
      ];
    }
    return [
      for (final job in _jobs)
        Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.s2),
          child: Dismissible(
            key: ValueKey(job.id),
            direction: DismissDirection.endToStart,
            background: Container(
              alignment: Alignment.centerLeft,
              padding: const EdgeInsets.only(left: 20),
              decoration: BoxDecoration(
                color: AppColors.danger,
                borderRadius: AppRadius.rMd,
              ),
              child: const Icon(
                Icons.delete_outline,
                color: Colors.white,
                size: 28,
              ),
            ),
            confirmDismiss: (_) async {
              return await showDialog<bool>(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      backgroundColor: AppColors.surface,
                      title: const Text(
                        'حذف المهمة',
                        textDirection: TextDirection.rtl,
                      ),
                      content: const Text(
                        'هل تريد حذف هذه المهمة نهائياً؟',
                        textDirection: TextDirection.rtl,
                      ),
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
                  ) ??
                  false;
            },
            onDismissed: (_) => _delete(job),
            child: DocJobCard(
              job: job,
              languages: _languages,
              onDownload: _download,
              onDelete: _delete,
            ),
          ),
        ),
    ];
  }

  Widget _buildSubmitBar() {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
        child: ElevatedButton.icon(
          onPressed: _submitting ? null : _pickAndSubmit,
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.primary,
            minimumSize: const Size.fromHeight(48),
            shape: RoundedRectangleBorder(borderRadius: AppRadius.rMd),
          ),
          icon: _submitting
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
              : Icon(
                  _mode == 'novel'
                      ? Icons.upload_file
                      : Icons.add_photo_alternate_outlined,
                  size: 20,
                ),
          label: Text(
            _submitting
                ? 'جارٍ الإرسال...'
                : (_mode == 'novel'
                      ? 'إضافة رواية (txt أو epub)'
                      : 'إضافة صور مانجا / ملف zip'),
            style: AppTextStyles.subtitle,
          ),
        ),
      ),
    );
  }
}
