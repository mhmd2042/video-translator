import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:whisper_kit/whisper_kit.dart';

import '../models/video_job.dart';
import '../services/api_service.dart';
import '../services/local_transcriber.dart';
import '../theme.dart';
import '../widgets/job_card.dart';
import '../widgets/language_picker.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final ApiService _api = ApiService();

  Map<String, String> _languages = {};
  String _sourceLang = 'auto';
  String _targetLang = 'ar';
  String _quality = 'fast';
  List<VideoJob> _jobs = [];
  final Map<String, int> _downloadCounts = {};
  final Set<String> _cancelRequests = {};
  bool _loadingJobs = true;
  bool _uploading = false;
  bool _connected = false;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    _api.baseUrl = await ApiService.loadBaseUrl();
    await _loadLanguages();
    await _loadJobs();
    _api.connect(onUpdate: _handleUpdate);
    if (mounted) setState(() => _connected = true);
  }

  Future<void> _loadLanguages() async {
    try {
      final langs = await _api.fetchLanguages();
      setState(() => _languages = langs.isEmpty ? _fallbackLanguages : langs);
    } catch (_) {
      setState(() => _languages = _fallbackLanguages);
    }
  }

  static const Map<String, String> _fallbackLanguages = {
    'auto': 'تلقائي (كشف تلقائي)',
    'ar': 'العربية',
    'en': 'English',
    'fr': 'Français',
    'es': 'Español',
    'de': 'Deutsch',
    'pt': 'Português',
    'ru': 'Русский',
    'tr': 'Türkçe',
    'hi': 'हिन्दी',
    'ur': 'اردو',
    'fa': 'فارسی',
    'id': 'Bahasa Indonesia',
  };

  Future<void> _loadJobs() async {
    try {
      final jobs = await _api.fetchJobs();
      setState(() {
        _jobs = jobs;
        _loadingJobs = false;
      });
    } catch (_) {
      setState(() => _loadingJobs = false);
    }
  }

  void _handleUpdate(List<VideoJob> updates) {
    if (!mounted) return;
    setState(() {
      for (final u in updates) {
        final i = _jobs.indexWhere((j) => j.id == u.id);
        if (i >= 0) {
          _jobs[i] = u;
        } else {
          _jobs.insert(0, u);
        }
      }
      // keep newest first
      _jobs.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    });
  }

  Future<void> _pickAndUpload() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['mp4', 'mkv', 'mov', 'avi', 'webm', 'm4v'],
      allowMultiple: true,
    );
    if (result == null || result.files.isEmpty) return;

    final files = result.files
        .map((f) => File(f.path!))
        .where((f) => f.existsSync())
        .toList();
    if (files.isEmpty) return;

    setState(() => _uploading = true);
    try {
      for (final f in files) {
        await _processLocally(f);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر رفع الفيديوهات: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  /// Processes a video fully on-device: extract audio → transcribe (whisper_kit)
  /// → translate (server) → burn subtitles (server VAAPI).
  Future<void> _processLocally(File file) async {
    final id = DateTime.now().millisecondsSinceEpoch.toString();
    final model = _quality == 'pro' ? WhisperModel.medium : WhisperModel.base;
    final job = VideoJob(
      id: id,
      filename: file.uri.pathSegments.last,
      sourceLang: _sourceLang,
      targetLang: _targetLang,
      quality: _quality,
      status: 'transcribing',
      progress: 0,
      stageMessage: 'استخراج الصوت...',
      createdAt: DateTime.now().toIso8601String(),
    );
    setState(() => _jobs.insert(0, job));

    void update({
      String? status,
      int? progress,
      String? msg,
      String? outputUrl,
    }) {
      if (!mounted) return;
      setState(() {
        final i = _jobs.indexWhere((j) => j.id == id);
        if (i >= 0) {
          _jobs[i] = _jobs[i].copyWith(
            status: status,
            progress: progress,
            stageMessage: msg,
            outputUrl: outputUrl,
          );
        }
      });
    }

    try {
      void checkCancel() {
        if (_cancelRequests.contains(id)) {
          throw Exception('canceled');
        }
      }

      checkCancel();
      update(msg: 'استخراج الصوت من الفيديو...');
      final wavPath = await LocalTranscriber.extractAudioWav(file.path);

      checkCancel();
      update(msg: 'تحميل النموذج وتفريغ الكلام...');
      final transcriber = LocalTranscriber(model: model);
      final segments = await transcriber.transcribe(
        wavPath,
        language: _sourceLang == 'auto' ? 'auto' : _sourceLang,
      );
      if (segments.isEmpty) {
        throw Exception('لم يُعثر على كلام في الفيديو');
      }

      checkCancel();
      update(status: 'translating', progress: 30, msg: 'ترجمة ${segments.length} مقطع...');
      final map = await _api.translateBatch(
        segments: segments.map((s) => s.toJson()).toList(),
        sourceLang: _sourceLang,
        targetLang: _targetLang,
      );

      checkCancel();
      final srt = LocalSegment.buildSrt([
        for (final s in segments)
          LocalSegment(
            index: s.index,
            startMs: s.startMs,
            endMs: s.endMs,
            text: map[s.index] ?? s.text,
          ),
      ]);

      checkCancel();
      update(status: 'burning', progress: 60, msg: 'حرق الترجمة على الخادم...');
      final url = await _api.burnVideo(
        video: file,
        srtText: srt,
        targetLang: _targetLang,
      );

      update(
        status: 'done',
        progress: 100,
        msg: 'اكتملت الترجمة',
        outputUrl: url,
      );
    } catch (e) {
      if (e.toString().contains('canceled')) {
        update(status: 'canceled', msg: 'أُلغيت المعالجة');
      } else {
        update(status: 'failed', msg: 'فشل: $e');
      }
    }
  }

  static const _mediaChannel =
      MethodChannel('com.videotrans.video_translator/media');

  Future<void> _downloadVideo(VideoJob job) async {
    final outUrl = job.outputUrl;
    if (outUrl == null) {
      throw Exception('لا يوجد ملف جاهز للتحميل');
    }
    final res = await http.get(Uri.parse('${_api.baseUrl}$outUrl'));
    if (res.statusCode != 200) {
      throw Exception('HTTP ${res.statusCode}');
    }

    final base = job.filename.split('.');
    final name = '${base.first}_translated.mp4';
    final dir = await getApplicationDocumentsDirectory();
    final temp = File('${dir.path}/$name');
    await temp.writeAsBytes(res.bodyBytes);

    String savedPath;
    String? savedTo;
    try {
      savedPath = await _mediaChannel.invokeMethod<String>(
        'saveVideo',
        {'path': temp.path, 'displayName': name},
      ) ?? temp.path;
      if (savedPath != temp.path) savedTo = savedPath;
    } on PlatformException {
      savedPath = temp.path;
    }

    if (!mounted) return;
    setState(() {
      _downloadCounts[job.id] = (_downloadCounts[job.id] ?? 0) + 1;
    });
    final msg = savedTo != null
        ? 'تم الحفظ في: $savedTo (يظهر في معرض الصور)'
        : 'تم الحفظ في: ${temp.path}';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 4)),
    );
  }

  /// Requests cancellation of an active job (local or server-side).
  Future<void> _cancelJob(VideoJob job) async {
    final isLocal = int.tryParse(job.id) != null && job.id.length == 13;
    _cancelRequests.add(job.id);
    if (!isLocal) {
      try {
        await _api.cancelJob(job.id);
      } catch (_) {}
    }
    _updateJobById(job.id, (j) => j.copyWith(
          status: 'canceling',
          stageMessage: 'جارٍ إيقاف المعالجة...',
        ));
  }

  /// Deletes a job (removes local entry and server files).
  Future<void> _deleteJob(VideoJob job) async {
    try {
      await _api.deleteJob(job.id);
    } catch (_) {
      // server job may already be gone; local removal below still applies
    }
    if (!mounted) return;
    setState(() => _jobs.removeWhere((j) => j.id == job.id));
  }

  void _updateJobById(
    String id,
    VideoJob Function(VideoJob) transform,
  ) {
    if (!mounted) return;
    setState(() {
      final i = _jobs.indexWhere((j) => j.id == id);
      if (i >= 0) _jobs[i] = transform(_jobs[i]);
    });
  }

  int get _activeCount => _jobs.where((j) => j.isActive).length;
  int get _doneCount => _jobs.where((j) => j.isDone).length;
  int get _totalDownloads => _downloadCounts.values.fold(0, (a, b) => a + b);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          _buildBackground(),
          SafeArea(
            child: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(child: _buildHeader()),
                SliverToBoxAdapter(child: _buildSettingsCard()),
                SliverToBoxAdapter(child: _buildSectionTitle()),
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  sliver: _buildJobsList(),
                ),
                const SliverToBoxAdapter(child: SizedBox(height: 120)),
              ],
            ),
          ),
          _buildFloatingUploadButton(),
        ],
      ),
    );
  }

  Widget _buildBackground() {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFF1B1040), AppColors.bg, AppColors.bg],
        ),
      ),
    );
  }

  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'مترجم الفيديو',
                      style: TextStyle(
                        fontSize: 26,
                        fontWeight: FontWeight.w900,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    SizedBox(height: 4),
                    Text(
                      'ترجم وحرّق الترجمة على فيديوهاتك بالذكاء الاصطناعي',
                      style: TextStyle(color: AppColors.textSecondary),
                    ),
                  ],
                ),
              ),
              _serverStatus(),
            ],
          ),
          const SizedBox(height: 20),
          _buildStatsRow(),
        ],
      ),
    );
  }

  Widget _serverStatus() {
    return Tooltip(
      message: _connected
          ? 'متصل بالخادم: ${_api.baseUrl}'
          : 'غير متصل — اضغط لتغيير عنوان الخادم',
      child: InkWell(
        onTap: _showServerDialog,
        borderRadius: BorderRadius.circular(24),
        child: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: (_connected ? AppColors.success : AppColors.danger)
                .withValues(alpha: 0.15),
            shape: BoxShape.circle,
          ),
          child: Icon(
            _connected ? Icons.cloud_done : Icons.cloud_off,
            color: _connected ? AppColors.success : AppColors.danger,
            size: 22,
          ),
        ),
      ),
    );
  }

  Future<void> _showServerDialog() async {
    final controller = TextEditingController(text: _api.baseUrl);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text(
          'عنوان الخادم',
          style: TextStyle(fontWeight: FontWeight.w800),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'أدخل عنوان الخادم الذي يعمل عليه الباك-إند.\n'
              'مثال للهاتف الحقيقي: http://172.16.1.188:8001',
              style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: controller,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                hintText: 'http://192.168.1.100:8001',
                prefixIcon: Icon(Icons.dns),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('إلغاء'),
          ),
          ElevatedButton(
            onPressed: () async {
              var url = controller.text.trim();
              url = url.replaceAll(RegExp(r'/$'), '');
              if (!url.startsWith('http')) {
                url = 'http://$url';
              }
              Navigator.pop(ctx, url);
            },
            child: const Text('حفظ وإعادة الاتصال'),
          ),
        ],
      ),
    );

    if (result == null || result.isEmpty) return;
    await ApiService.saveBaseUrl(result);
    if (!mounted) return;
    setState(() {
      _api.baseUrl = result;
      _connected = false;
      _loadingJobs = true;
    });
    _api.disconnect();
    _jobs = [];
    await _loadJobs();
    _api.connect(onUpdate: _handleUpdate);
    if (mounted) setState(() => _connected = true);
  }

  Widget _buildStatsRow() {
    return Row(
      children: [
        _statCard(Icons.video_library, _jobs.length, 'فيديوهات', AppColors.primary),
        const SizedBox(width: 12),
        _statCard(Icons.hourglass_top, _activeCount, 'قيد المعالجة', AppColors.warning),
        const SizedBox(width: 12),
        _statCard(Icons.check_circle, _doneCount, 'مكتملة', AppColors.success),
        const SizedBox(width: 12),
        _statCard(Icons.download_done, _totalDownloads, 'تحميلات', AppColors.secondary),
      ],
    );
  }

  Widget _statCard(IconData icon, int value, String label, Color color) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 8),
        decoration: BoxDecoration(
          color: AppColors.surface.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: color.withValues(alpha: 0.25),
          ),
        ),
        child: Column(
          children: [
            Icon(icon, color: color, size: 20),
            const SizedBox(height: 6),
            Text(
              '$value',
              style: const TextStyle(
                color: AppColors.textPrimary,
                fontWeight: FontWeight.w900,
                fontSize: 18,
              ),
            ),
            Text(
              label,
              style: TextStyle(
                color: AppColors.textSecondary,
                fontSize: 10,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSettingsCard() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Container(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: AppColors.primary.withValues(alpha: 0.2)),
          boxShadow: [
            BoxShadow(
              color: AppColors.primary.withValues(alpha: 0.1),
              blurRadius: 30,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.settings_suggest, color: AppColors.primary, size: 20),
                SizedBox(width: 8),
                Text(
                  'إعدادات الترجمة',
                  style: TextStyle(
                    fontWeight: FontWeight.w800,
                    fontSize: 16,
                    color: AppColors.textPrimary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: LanguagePicker(
                    label: 'لغة الفيديو الأصلي',
                    value: _sourceLang,
                    languages: _languages,
                    onChanged: (v) => setState(() => _sourceLang = v),
                    allowAuto: true,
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
            const SizedBox(height: 16),
            Row(
              children: [
                const Icon(Icons.graphic_eq, color: AppColors.primary, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(
                        value: 'fast',
                        label: Text('سريع'),
                        icon: Icon(Icons.bolt),
                      ),
                      ButtonSegment(
                        value: 'pro',
                        label: Text('احترافي'),
                        icon: Icon(Icons.workspace_premium),
                      ),
                    ],
                    selected: {_quality},
                    onSelectionChanged: (s) =>
                        setState(() => _quality = s.first),
                    style: ButtonStyle(
                      visualDensity: VisualDensity.compact,
                      foregroundColor: WidgetStatePropertyAll(
                        AppColors.textPrimary,
                      ),
                      backgroundColor: WidgetStatePropertyAll(
                        AppColors.surface,
                      ),
                      side: WidgetStatePropertyAll(
                        const BorderSide(color: AppColors.primary, width: 1),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            if (_quality == 'pro')
              const Padding(
                padding: EdgeInsets.only(top: 8, right: 28),
                child: Text(
                  'يفرّغ داخل الهاتف بنموذج أكبر (أعلى دقة) — أبطأ قليلاً لكن النتيجة أوضح',
                  style: TextStyle(
                    fontSize: 12,
                    color: AppColors.textSecondary,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildSectionTitle() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
      child: Row(
        children: [
          const Text(
            'فيديوهاتي',
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w900,
              color: AppColors.textPrimary,
            ),
          ),
          const Spacer(),
          if (_jobs.isNotEmpty)
            Text(
              '${_jobs.length} فيديو',
              style: const TextStyle(color: AppColors.textSecondary),
            ),
        ],
      ),
    );
  }

  Widget _buildJobsList() {
    if (_loadingJobs) {
      return const SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.all(40),
          child: Center(child: CircularProgressIndicator()),
        ),
      );
    }
    if (_jobs.isEmpty) {
      return const SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.all(40),
          child: Column(
            children: [
              Icon(Icons.video_library_outlined, size: 80, color: AppColors.textSecondary),
              SizedBox(height: 16),
              Text(
                'لا توجد فيديوهات بعد\nاضغط زر الرفع لبدء الترجمة',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppColors.textSecondary, height: 1.6),
              ),
            ],
          ),
        ),
      );
    }
    return SliverList.builder(
      itemCount: _jobs.length,
      itemBuilder: (context, i) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: JobCard(
          job: _jobs[i],
          languages: _languages,
          onDownload: _downloadVideo,
          onCancel: _cancelJob,
          onDelete: _deleteJob,
        ),
      ),
    );
  }

  Widget _buildFloatingUploadButton() {
    return Positioned(
      left: 16,
      right: 16,
      bottom: 16,
      child: ElevatedButton.icon(
        onPressed: _uploading ? null : _pickAndUpload,
        style: ElevatedButton.styleFrom(
          backgroundColor: AppColors.primary,
          minimumSize: const Size.fromHeight(56),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        ),
        icon: _uploading
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
              )
            : const Icon(Icons.add_to_queue),
        label: Text(
          _uploading ? 'جارٍ الرفع...' : 'إضافة فيديوهات (يمكن اختيار عدة فيديوهات)',
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _api.disconnect();
    super.dispose();
  }
}
