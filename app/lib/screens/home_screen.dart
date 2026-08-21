import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:whisper_kit/whisper_kit.dart';

import '../models/video_job.dart';
import '../providers/providers.dart';
import '../services/api_service.dart';
import '../services/local_transcriber.dart';
import '../services/relay_server.dart';
import '../theme.dart';
import '../widgets/animated_background.dart';
import '../widgets/entrance.dart';
import '../widgets/job_card.dart';
import '../widgets/language_picker.dart';
import 'doc_screen.dart';

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> {
  String _sourceLang = 'auto';
  String _targetLang = 'ar';
  String _quality = 'fast';
  bool _uploading = false;
  final Set<String> _cancelRequests = {};

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    try {
      await RelayServer.instance.start();
    } catch (_) {}
    unawaited(_registerRelayLoop());
  }

  Future<void> _registerRelayLoop() async {
    while (mounted) {
      try {
        if (RelayServer.instance.isRunning) {
          final hosts = await RelayServer.instance.localIpv4s();
          if (hosts.isNotEmpty) {
            final api = ref.read(apiServiceProvider);
            await api.registerRelay(
              hosts: hosts,
              port: RelayServer.instance.port,
            );
          }
        }
        await Future<void>.delayed(const Duration(seconds: 10));
      } catch (_) {
        await Future<void>.delayed(const Duration(seconds: 5));
      }
    }
  }

  Future<void> _pickAndUpload() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: [
        'mp4', 'mkv', 'mov', 'avi', 'webm', 'm4v',
        'flv', 'wmv', 'mpg', 'mpeg', '3gp', 'ts', 'm2ts',
      ],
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

  Future<void> _processLocally(File file) async {
    final id = DateTime.now().millisecondsSinceEpoch.toString();
    final model = _quality == 'pro' ? WhisperModel.mediumEnQ8 : WhisperModel.baseEnQ8;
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
    ref.read(videoJobsProvider.notifier).addJob(job);

    void update({
      String? status,
      int? progress,
      String? msg,
      String? outputUrl,
      String? error,
    }) {
      if (!mounted) return;
      ref.read(videoJobsProvider.notifier).updateJob(id, (j) => j.copyWith(
            status: status,
            progress: progress,
            stageMessage: msg,
            outputUrl: outputUrl,
            error: error,
          ));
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
      final isPro = _quality == 'pro';
      final segments = await transcriber.transcribe(
        wavPath,
        language: _sourceLang == 'auto' ? 'en' : _sourceLang,
        nProcessors: isPro ? 1 : 4,
        onProgress: (p) {
          update(
            progress: p < 5 ? 5 : p,
            msg: 'تفريغ الكلام... ${p < 100 ? '$p%' : ''}',
          );
        },
      );
      if (segments.isEmpty) {
        throw Exception('لم يُعثر على كلام في الفيديو');
      }

      checkCancel();
      update(status: 'translating', progress: 30, msg: 'ترجمة ${segments.length} مقطع...');
      final api = ref.read(apiServiceProvider);
      final map = await api.translateBatch(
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
            speaker: s.speaker,
          ),
      ]);

      checkCancel();
      update(status: 'burning', progress: 70, msg: 'حرق الترجمة على الخادم...');
      await api.startBurn(
        jobId: id,
        video: file,
        srtText: srt,
        targetLang: _targetLang,
        sourceLang: _sourceLang,
      );
    } catch (e) {
      if (e.toString().contains('canceled')) {
        update(status: 'canceled', msg: 'أُلغيت المعالجة');
      } else {
        update(status: 'failed', msg: 'فشل: $e', error: e.toString());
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
    final api = ref.read(apiServiceProvider);
    final res = await http.get(
      Uri.parse('${api.baseUrl}$outUrl'),
      headers: ApiService.authHeaders,
    );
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
    ref.read(videoJobsProvider.notifier).incrementDownload(job.id);
    final msg = savedTo != null
        ? 'تم الحفظ في: $savedTo (يظهر في معرض الصور)'
        : 'تم الحفظ في: ${temp.path}';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 4)),
    );
  }

  Future<void> _cancelJob(VideoJob job) async {
    _cancelRequests.add(job.id);
    ref.read(videoJobsProvider.notifier).cancelJob(job);
  }

  Future<void> _deleteJob(VideoJob job) async {
    ref.read(videoJobsProvider.notifier).deleteJob(job);
  }

  @override
  Widget build(BuildContext context) {
    final jobsState = ref.watch(videoJobsProvider);
    final languages = ref.watch(languagesProvider);
    final langs = languages.valueOrNull ?? ApiService.fallbackLanguages;
    final connected = ref.watch(apiServiceProvider).baseUrl.isNotEmpty;

    return Scaffold(
      body: Stack(
        children: [
          _buildBackground(),
          SafeArea(
            child: RefreshIndicator(
              color: AppColors.primary,
              onRefresh: () async {
                await ref.read(videoJobsProvider.notifier).refresh();
              },
              child: CustomScrollView(
                slivers: [
                  SliverToBoxAdapter(child: _buildHeader(connected)),
                  SliverToBoxAdapter(child: _buildSettingsCard(langs)),
                  SliverToBoxAdapter(child: _buildSectionTitle(jobsState)),
                  SliverPadding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    sliver: _buildJobsList(jobsState, langs),
                  ),
                  const SliverToBoxAdapter(child: SizedBox(height: 120)),
                ],
              ),
            ),
          ),
          _buildFloatingUploadButton(),
        ],
      ),
    );
  }

  Widget _buildBackground() {
    return const AnimatedBackground();
  }

  Widget _buildHeader(bool connected) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Entrance(
                child: AppLogo(size: 46),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Text(
                          'مترجم الفيديو',
                          style: TextStyle(
                            fontSize: 26,
                            fontWeight: FontWeight.w900,
                            color: AppColors.textPrimary,
                          ),
                        ),
                        const SizedBox(width: 8),
                        ShaderMask(
                          shaderCallback: (bounds) => LinearGradient(
                            colors: [
                              AppColors.primary,
                              AppColors.secondary,
                            ],
                          ).createShader(bounds),
                          child: const Icon(
                            Icons.auto_awesome,
                            size: 18,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      'ترجم وحرّق الترجمة على فيديوهاتك بالذكاء الاصطناعي',
                      style: TextStyle(color: AppColors.textSecondary),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              _docButton(),
              const SizedBox(width: 10),
              _serverStatus(connected),
            ],
          ),
          const SizedBox(height: 20),
          Entrance(
            delay: const Duration(milliseconds: 120),
            child: _buildStatsRow(),
          ),
        ],
      ),
    );
  }

  Widget _docButton() {
    return Tooltip(
      message: 'ترجمة روايات ومانجا',
      child: InkWell(
        onTap: () => Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const DocScreen()),
        ),
        borderRadius: BorderRadius.circular(24),
        child: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: AppColors.secondary.withValues(alpha: 0.15),
            shape: BoxShape.circle,
          ),
          child: const Icon(
            Icons.auto_stories,
            color: AppColors.secondary,
            size: 22,
          ),
        ),
      ),
    );
  }

  Widget _serverStatus(bool connected) {
    return Tooltip(
      message: connected
          ? 'متصل بالخادم: ${ref.read(apiServiceProvider).baseUrl}'
          : 'غير متصل — اضغط لتغيير عنوان الخادم',
      child: InkWell(
        onTap: _showServerDialog,
        borderRadius: BorderRadius.circular(24),
        child: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: (connected ? AppColors.success : AppColors.danger)
                .withValues(alpha: 0.15),
            shape: BoxShape.circle,
          ),
          child: Icon(
            connected ? Icons.cloud_done : Icons.cloud_off,
            color: connected ? AppColors.success : AppColors.danger,
            size: 22,
          ),
        ),
      ),
    );
  }

  Future<void> _showServerDialog() async {
    final api = ref.read(apiServiceProvider);
    final controller = TextEditingController(text: api.baseUrl);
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
              final uri = Uri.tryParse(url);
              if (uri != null &&
                  uri.scheme == 'https' &&
                  RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(uri.host)) {
                url = url.replaceFirst('https://', 'http://');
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
    api.baseUrl = result;
    api.disconnect();
    ref.read(videoJobsProvider.notifier).refresh();
  }

  Widget _buildStatsRow() {
    final jobsState = ref.watch(videoJobsProvider);
    return Row(
      children: [
        _statCard(Icons.video_library, jobsState.jobs.length, 'فيديوهات', AppColors.primary),
        const SizedBox(width: 12),
        _statCard(Icons.hourglass_top, jobsState.activeCount, 'قيد المعالجة', AppColors.warning),
        const SizedBox(width: 12),
        _statCard(Icons.check_circle, jobsState.doneCount, 'مكتملة', AppColors.success),
        const SizedBox(width: 12),
        _statCard(Icons.download_done, jobsState.totalDownloads, 'تحميلات', AppColors.secondary),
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

  Widget _buildSettingsCard(Map<String, String> langs) {
    return Entrance(
      delay: const Duration(milliseconds: 200),
      child: Padding(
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
                      languages: langs,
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
                      languages: langs,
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
      ),
    );
  }

  Widget _buildSectionTitle(VideoJobsState jobsState) {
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
          if (jobsState.jobs.isNotEmpty)
            Text(
              '${jobsState.jobs.length} فيديو',
              style: const TextStyle(color: AppColors.textSecondary),
            ),
        ],
      ),
    );
  }

  Widget _buildJobsList(VideoJobsState jobsState, Map<String, String> langs) {
    if (jobsState.loading) {
      return const SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.all(40),
          child: Center(child: CircularProgressIndicator()),
        ),
      );
    }
    if (jobsState.jobs.isEmpty) {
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
      itemCount: jobsState.jobs.length,
      itemBuilder: (context, i) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Dismissible(
          key: ValueKey(jobsState.jobs[i].id),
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
            final job = jobsState.jobs[i];
            if (job.isActive) {
              if (!mounted) return false;
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('لا يمكن حذف مهمة نشطة')),
              );
              return false;
            }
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
          onDismissed: (_) => _deleteJob(jobsState.jobs[i]),
          child: JobCard(
            job: jobsState.jobs[i],
            languages: langs,
            onDownload: _downloadVideo,
            onCancel: _cancelJob,
            onDelete: _deleteJob,
          ),
        ),
      ),
    );
  }

  Widget _buildFloatingUploadButton() {
    return Positioned(
      left: 16,
      right: 16,
      bottom: 16,
      child: Entrance(
        delay: const Duration(milliseconds: 300),
        child: _UploadPulse(
          active: !_uploading,
          child: ElevatedButton.icon(
            onPressed: _uploading ? null : _pickAndUpload,
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.primary,
              minimumSize: const Size.fromHeight(56),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
              ),
            ),
            icon: _uploading
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.add_to_queue),
            label: Text(
              _uploading
                  ? 'جارٍ الرفع...'
                  : 'إضافة فيديوهات (يمكن اختيار عدة فيديوهات)',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
            ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    super.dispose();
  }
}

/// Softly pulses the upload button while idle, drawing attention to it.
class _UploadPulse extends StatefulWidget {
  const _UploadPulse({required this.child, required this.active});

  final Widget child;
  final bool active;

  @override
  State<_UploadPulse> createState() => _UploadPulseState();
}

class _UploadPulseState extends State<_UploadPulse>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1600),
    );
    if (widget.active) _controller.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(covariant _UploadPulse oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active != oldWidget.active) {
      if (widget.active) {
        _controller.repeat(reverse: true);
      } else {
        _controller.stop();
        _controller.value = 0;
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final t = Curves.easeInOut.transform(_controller.value);
        return Transform.scale(scale: 1 + 0.015 * t, child: child);
      },
      child: widget.child,
    );
  }
}
