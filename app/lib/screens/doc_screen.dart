import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path_provider/path_provider.dart';

import '../models/doc_job.dart';
import '../services/api_service.dart';
import '../theme.dart';
import '../widgets/language_picker.dart';

class DocScreen extends StatefulWidget {
  const DocScreen({super.key});

  @override
  State<DocScreen> createState() => _DocScreenState();
}

class _DocScreenState extends State<DocScreen> {
  final ApiService _api = ApiService();
  static const _ocrLangs = {'en', 'ja', 'ko', 'zh', 'fr', 'de', 'es', 'pt', 'it', 'ru', 'ar', 'hi', 'tr'};

  Map<String, String> _languages = {};
  String _mode = 'novel'; // novel | manga
  String _sourceLang = 'auto';
  String _targetLang = 'ar';
  List<DocJob> _jobs = [];
  bool _loading = true;
  bool _submitting = false;
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    _api.baseUrl = await ApiService.loadBaseUrl();
    await _loadLanguages();
    await _refresh();
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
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
        files: result.files.map((f) => File(f.path!)).where((f) => f.existsSync()).toList(),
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
        files: result.files.map((f) => File(f.path!)).where((f) => f.existsSync()).toList(),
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
    }) method,
  }) async {
    if (files.isEmpty) return;
    setState(() => _submitting = true);
    try {
      await method(files: files, sourceLang: _sourceLang, targetLang: _targetLang);
      await _refresh();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر الإرسال: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  static const _mediaChannel =
      MethodChannel('com.videotrans.video_translator/media');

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
        headers: const {'X-Auth-Token': ApiService.authToken},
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
      savedPath = await _mediaChannel.invokeMethod<String>(
        'saveFile',
        {'path': temp.path, 'displayName': name, 'mime': mime},
      ) ?? temp.path;
      if (savedPath != temp.path) savedTo = savedPath;
    } on PlatformException {
      savedPath = temp.path;
    }

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(savedTo != null ? 'تم الحفظ في: $savedTo' : 'تم الحفظ في: ${temp.path}'),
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
        title: const Text(
          'الروايات والمانجا',
          style: TextStyle(fontWeight: FontWeight.w800, color: AppColors.textPrimary),
        ),
      ),
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFF2A070C), AppColors.bg, AppColors.bg],
          ),
        ),
        child: SafeArea(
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
                const SizedBox(height: 16),
                _buildSettingsCard(),
                const SizedBox(height: 20),
                _buildSectionTitle(),
                const SizedBox(height: 8),
                ..._buildJobs(),
              ],
            ),
          ),
        ),
      ),
      bottomNavigationBar: _buildSubmitBar(),
    );
  }

  Widget _buildModeSelector() {
    return Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColors.primary.withValues(alpha: 0.2)),
      ),
      child: SegmentedButton<String>(
        segments: const [
          ButtonSegment(
            value: 'novel',
            label: Text('رواية (txt/epub)'),
            icon: Icon(Icons.menu_book),
          ),
          ButtonSegment(
            value: 'manga',
            label: Text('مانجا / مانهاوا (صور)'),
            icon: Icon(Icons.image),
          ),
        ],
        selected: {_mode},
        onSelectionChanged: (s) => setState(() {
          _mode = s.first;
          if (_mode == 'manga' && _sourceLang == 'auto') _sourceLang = 'en';
          if (_mode == 'novel' && _sourceLang == '') _sourceLang = 'auto';
        }),
        style: ButtonStyle(
          foregroundColor: WidgetStatePropertyAll(AppColors.textPrimary),
          backgroundColor: WidgetStatePropertyAll(AppColors.surface),
          side: WidgetStatePropertyAll(const BorderSide(color: AppColors.primary, width: 1)),
        ),
      ),
    );
  }

  Widget _buildSettingsCard() {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppColors.primary.withValues(alpha: 0.2)),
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
                padding: EdgeInsets.symmetric(horizontal: 12),
                child: Icon(Icons.arrow_forward, color: AppColors.primary),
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
          const SizedBox(height: 14),
          Text(
            _mode == 'novel'
                ? 'تُترجم الرواية كاملة مع الحفاظ على تنسيقها الأصلي (فقرات وأسطر فارغة).'
                : 'تُستخرج الكلمات من الصور (OCR) وتُترجم وتُكتب مكانها مع الحفاظ على التصميم؛ المانجا اليابانية والكورية والصينية مدعومة.',
            style: const TextStyle(color: AppColors.textSecondary, fontSize: 12, height: 1.5),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionTitle() {
    return Row(
      children: [
        const Text(
          'المهام',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w900,
            color: AppColors.textPrimary,
          ),
        ),
        const Spacer(),
        if (_jobs.isNotEmpty)
          Text(
            '${_jobs.length} ${_mode == 'novel' ? 'كتاب' : 'مجموعة'}',
            style: const TextStyle(color: AppColors.textSecondary),
          ),
      ],
    );
  }

  List<Widget> _buildJobs() {
    if (_loading) {
      return const [
        Padding(
          padding: EdgeInsets.all(40),
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }
    if (_jobs.isEmpty) {
      return [
        Padding(
          padding: const EdgeInsets.all(40),
          child: Column(
            children: [
              Icon(
                _mode == 'novel' ? Icons.menu_book_outlined : Icons.image_outlined,
                size: 72,
                color: AppColors.textSecondary,
              ),
              const SizedBox(height: 14),
              Text(
                _mode == 'novel'
                    ? 'لا توجد روايات بعد\nاختر ملف txt أو epub لبدء الترجمة'
                    : 'لا توجد صفحات مانجا بعد\nاختر صوراً أو ملف zip لبدء الترجمة',
                textAlign: TextAlign.center,
                style: const TextStyle(color: AppColors.textSecondary, height: 1.6),
              ),
            ],
          ),
        ),
      ];
    }
    return [
      for (final job in _jobs)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Dismissible(
            key: ValueKey(job.id),
            direction: DismissDirection.endToStart,
            background: Container(
              alignment: Alignment.centerLeft,
              padding: const EdgeInsets.only(left: 20),
              decoration: BoxDecoration(
                color: AppColors.danger,
                borderRadius: BorderRadius.circular(16),
              ),
              child: const Icon(Icons.delete_outline, color: Colors.white, size: 28),
            ),
            confirmDismiss: (_) async {
              return await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                  backgroundColor: AppColors.surface,
                  title: const Text('حذف المهمة', textDirection: TextDirection.rtl),
                  content: const Text('هل تريد حذف هذه المهمة نهائياً؟', textDirection: TextDirection.rtl),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('إلغاء')),
                    TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('حذف', style: TextStyle(color: AppColors.danger))),
                  ],
                ),
              ) ?? false;
            },
            onDismissed: (_) => _delete(job),
            child: _DocJobCard(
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
        padding: const EdgeInsets.all(16),
        child: ElevatedButton.icon(
          onPressed: _submitting ? null : _pickAndSubmit,
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.primary,
            minimumSize: const Size.fromHeight(56),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          ),
          icon: _submitting
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                )
              : Icon(_mode == 'novel' ? Icons.upload_file : Icons.add_photo_alternate_outlined),
          label: Text(
            _submitting
                ? 'جارٍ الإرسال...'
                : (_mode == 'novel' ? 'إضافة رواية (txt أو epub)' : 'إضافة صور مانجا / ملف zip'),
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
          ),
        ),
      ),
    );
  }
}

class _DocJobCard extends StatelessWidget {
  const _DocJobCard({
    required this.job,
    required this.languages,
    required this.onDownload,
    required this.onDelete,
  });

  final DocJob job;
  final Map<String, String> languages;
  final Future<void> Function(DocJob) onDownload;
  final Future<void> Function(DocJob) onDelete;

  @override
  Widget build(BuildContext context) {
    final isManga = job.type == 'manga';
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppColors.primary.withValues(alpha: 0.15)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _icon(),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      job.filename,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: AppColors.textPrimary,
                        fontWeight: FontWeight.w700,
                        fontSize: 15,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _langLabel(),
                      style: const TextStyle(color: AppColors.textSecondary, fontSize: 12),
                    ),
                  ],
                ),
              ),
              _badge(),
            ],
          ),
          const SizedBox(height: 12),
          if (job.isActive) ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: LinearProgressIndicator(
                value: job.progress > 0 ? job.progress / 100 : null,
                minHeight: 8,
                backgroundColor: AppColors.surfaceLight,
                color: AppColors.primary,
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    job.stageMessage,
                    style: const TextStyle(color: AppColors.textSecondary, fontSize: 12),
                  ),
                ),
                Text(
                  '${job.progress}%',
                  style: const TextStyle(
                    color: AppColors.primary,
                    fontWeight: FontWeight.w800,
                    fontSize: 13,
                  ),
                ),
              ],
            ),
          ] else if (job.isFailed)
            Text(
              job.error ?? 'حدث خطأ أثناء الترجمة',
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: AppColors.danger, fontSize: 12),
            )
          else if (job.isDone)
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: () => onDownload(job),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.success,
                  foregroundColor: Colors.black87,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                ),
                icon: const Icon(Icons.download_for_offline),
                label: Text(
                  isManga ? 'تحميل الصور المترجمة (zip)' : 'تحميل الرواية المترجمة',
                ),
              ),
            ),
          if (!job.isActive)
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () => onDelete(job),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.danger,
                  side: const BorderSide(color: AppColors.danger),
                  padding: const EdgeInsets.symmetric(vertical: 10),
                ),
                icon: const Icon(Icons.delete_outline, size: 18),
                label: const Text('حذف'),
              ),
            ),
        ],
      ),
    );
  }

  Widget _icon() {
    final isManga = job.type == 'manga';
    final Color color;
    if (job.isFailed) {
      color = AppColors.danger;
    } else if (job.isDone) {
      color = AppColors.success;
    } else if (job.isActive) {
      color = AppColors.warning;
    } else {
      color = AppColors.primary;
    }
    return Container(
      width: 42,
      height: 42,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Icon(
        job.isFailed
            ? Icons.error_outline
            : isManga
                ? Icons.image
                : Icons.menu_book,
        color: color,
        size: 22,
      ),
    );
  }

  Widget _badge() {
    final (label, color) = switch (job.status) {
      'done' => ('مكتمل', AppColors.success),
      'failed' => ('فشل', AppColors.danger),
      'working' => ('معالجة', AppColors.warning),
      'queued' => ('انتظار', AppColors.textSecondary),
      _ => ('انتظار', AppColors.textSecondary),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        label,
        style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w700),
      ),
    );
  }

  String _langLabel() {
    final src = job.sourceLang == 'auto'
        ? 'تلقائي'
        : (languages[job.sourceLang] ?? job.sourceLang);
    final tgt = languages[job.targetLang] ?? job.targetLang;
    final extra = (job.pageCount != null && job.type == 'manga')
        ? ' • ${job.pageCount} صفحة'
        : '';
    return 'من $src إلى $tgt$extra';
  }
}
