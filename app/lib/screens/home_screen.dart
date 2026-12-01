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
import '../widgets/app_logo.dart';
import '../widgets/empty_state.dart';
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
    // C2: RelayServer is OFF by default. It used to start automatically and
    // listen on all interfaces (0.0.0.0:8899) with no authentication. It is
    // only started manually now, on loopback, when the operator explicitly
    // needs the phone-relay translation path.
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
        'mp4',
        'mkv',
        'mov',
        'avi',
        'webm',
        'm4v',
        'flv',
        'wmv',
        'mpg',
        'mpeg',
        '3gp',
        'ts',
        'm2ts',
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
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('تعذر رفع الفيديوهات: $e')));
      }
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Future<void> _processLocally(File file) async {
    final id = DateTime.now().millisecondsSinceEpoch.toString();
    // English-only (*EnQ8) models are faster and more accurate for English,
    // but they cannot transcribe other languages: an explicitly non-English
    // source must use the multilingual model with the real language, or the
    // transcript (and therefore the translation) is garbage.
    final isEnglish = _sourceLang == 'en' || _sourceLang == 'auto';
    final model = isEnglish
        ? (_quality == 'pro' ? WhisperModel.mediumEnQ8 : WhisperModel.baseEnQ8)
        : (_quality == 'pro' ? WhisperModel.medium : WhisperModel.base);
    final whisperLang = _sourceLang == 'auto' ? 'en' : _sourceLang;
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
      ref
          .read(videoJobsProvider.notifier)
          .updateJob(
            id,
            (j) => j.copyWith(
              status: status,
              progress: progress,
              stageMessage: msg,
              outputUrl: outputUrl,
              error: error,
            ),
          );
    }

    try {
      void checkCancel() {
        if (_cancelRequests.contains(id)) throw Exception('canceled');
      }

      checkCancel();
      update(progress: 2, msg: 'استخراج الصوت من الفيديو...');
      final wavPath = await LocalTranscriber.extractAudioWav(file.path);

      checkCancel();
      update(progress: 5, msg: 'تحميل النموذج وتفريغ الكلام...');
      final transcriber = LocalTranscriber(model: model);
      final isPro = _quality == 'pro';
      final segments = await transcriber.transcribe(
        wavPath,
        language: whisperLang,
        nProcessors: isPro ? 1 : 4,
        onProgress: (p) {
          // Transcription is the first ~30% of the whole pipeline.
          final mapped = 5 + (p * 25 ~/ 100);
          update(
            progress: mapped,
            msg: 'تفريغ الكلام... $p%',
          );
        },
      );
      if (segments.isEmpty) throw Exception('لم يُعثر على كلام في الفيديو');

      // When the source was 'auto', detect it from the transcript script so
      // the server translates from the real language instead of 'auto'
      // (DeepL used to silently map auto -> English).
      final detectedLang = _sourceLang == 'auto'
          ? _detectLangFromText(segments.map((s) => s.text).join(' '))
          : _sourceLang;

      checkCancel();
      update(
        status: 'translating',
        progress: 30,
        msg: 'ترجمة ${segments.length} مقطع...',
      );
      final api = ref.read(apiServiceProvider);
      final map = await api.translateBatch(
        segments: segments.map((s) => s.toJson()).toList(),
        sourceLang: detectedLang,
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
      update(progress: 55, msg: 'بناء ملف الترجمة...');
      update(status: 'burning', progress: 70, msg: 'حرق الترجمة على الخادم...');
      await api.startBurn(
        jobId: id,
        video: file,
        srtText: srt,
        targetLang: _targetLang,
        sourceLang: detectedLang,
      );
      // Burn accepted; the server job (same id) will flip this card to
      // 'done' with the download link via SSE/poll. Until then show real
      // progress instead of freezing at 70%.
      update(progress: 90, msg: 'جارٍ تجهيز الفيديو المترجم...');
    } catch (e) {
      if (e.toString().contains('canceled')) {
        update(status: 'canceled', msg: 'أُلغيت المعالجة');
      } else {
        update(status: 'failed', msg: 'فشل: $e', error: e.toString());
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('فشلت معالجة ${file.uri.pathSegments.last}: $e'),
              duration: const Duration(seconds: 5),
            ),
          );
        }
      }
    } finally {
      _cancelRequests.remove(id);
    }
  }

  /// Best-effort source-language detection from transcript text, by script.
  /// Returns 'auto' when nothing conclusive is found.
  String _detectLangFromText(String text) {
    var cjk = 0, arabic = 0, cyrillic = 0, latin = 0, other = 0;
    var hasHiraganaKatakana = false, hasHangul = false;
    for (final cp in text.runes) {
      if ((cp >= 0x3040 && cp <= 0x30FF) || (cp >= 0x31F0 && cp <= 0x31FF)) {
        hasHiraganaKatakana = true;
      } else if (cp >= 0xAC00 && cp <= 0xD7AF) {
        hasHangul = true;
      } else if ((cp >= 0x4E00 && cp <= 0x9FFF) ||
          (cp >= 0x3400 && cp <= 0x4DBF)) {
        cjk++;
      } else if (cp >= 0x0600 && cp <= 0x06FF) {
        arabic++;
      } else if (cp >= 0x0400 && cp <= 0x04FF) {
        cyrillic++;
      } else if ((cp >= 0x0041 && cp <= 0x005A) ||
          (cp >= 0x0061 && cp <= 0x007A)) {
        latin++;
      } else if (cp > 0x7F) {
        other++;
      }
    }
    if (hasHiraganaKatakana) return 'ja';
    if (hasHangul) return 'ko';
    if (cjk > 0 && cjk >= latin) return 'zh';
    if (arabic > 0 && arabic >= latin) return 'ar';
    if (cyrillic > 0 && cyrillic >= latin) return 'ru';
    if (latin > 0 && latin >= (cjk + arabic + cyrillic + other)) return 'en';
    return 'auto';
  }

  static const _mediaChannel = MethodChannel(
    'com.videotrans.video_translator/media',
  );

  Future<void> _downloadVideo(VideoJob job) async {
    final outUrl = job.outputUrl;
    if (outUrl == null) throw Exception('لا يوجد ملف جاهز للتحميل');
    final api = ref.read(apiServiceProvider);
    final res = await http.get(
      Uri.parse('${api.baseUrl}$outUrl'),
      headers: api.authHeaders,
    );
    if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');

    final base = job.filename.split('.');
    final name = '${base.first}_translated.mp4';
    final dir = await getApplicationDocumentsDirectory();
    final temp = File('${dir.path}/$name');
    await temp.writeAsBytes(res.bodyBytes);

    String savedPath;
    String? savedTo;
    try {
      savedPath =
          await _mediaChannel.invokeMethod<String>('saveVideo', {
            'path': temp.path,
            'displayName': name,
          }) ??
          temp.path;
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
    ref.listen(connectionProvider, (prev, next) {
      final wasConnected = prev?.value == ConnectionStatus.connected;
      final nowConnected = next.value == ConnectionStatus.connected;
      if (prev != null && !wasConnected && nowConnected) {
        ref.invalidate(languagesProvider);
      }
    });
    final jobsState = ref.watch(videoJobsProvider);
    final languages = ref.watch(languagesProvider);
    final langs = languages.valueOrNull ?? ApiService.fallbackLanguages;
    final connStatus =
        ref.watch(connectionProvider).valueOrNull ??
        ConnectionStatus.connecting;

    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            _buildHeader(connStatus),
            _buildSettingsCard(langs),
            _buildSectionTitle(jobsState),
            Expanded(child: _buildJobsList(jobsState, langs)),
            _buildUploadButton(jobsState),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(ConnectionStatus connStatus) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Row(
        children: [
          const AppLogo(size: 36),
          const SizedBox(width: AppSpacing.s3),
          Expanded(
            child: Text(
              'مترجم الفيديو',
              style: AppTextStyles.title.copyWith(fontSize: 18),
            ),
          ),
          _docButton(),
          const SizedBox(width: AppSpacing.s2),
          _serverStatus(connStatus),
        ],
      ),
    );
  }

  Widget _docButton() {
    return IconButton(
      onPressed: () => Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => const DocScreen()),
      ),
      icon: const Icon(Icons.auto_stories, size: 22),
      tooltip: 'روايات ومانجا',
      color: AppColors.textSecondary,
    );
  }

  Widget _serverStatus(ConnectionStatus connStatus) {
    final (icon, color, tooltip) = switch (connStatus) {
      ConnectionStatus.connected => (
        Icons.cloud_done,
        AppColors.success,
        'متصل بالخادم',
      ),
      ConnectionStatus.connecting => (
        Icons.cloud_sync,
        AppColors.warning,
        'جارٍ التحقق...',
      ),
      ConnectionStatus.offline => (
        Icons.cloud_off,
        AppColors.danger,
        'غير متصل — جارٍ البحث التلقائي؛ اضغط لتغيير العنوان',
      ),
      ConnectionStatus.error => (
        Icons.cloud_off,
        AppColors.danger,
        'خطأ — جارٍ البحث التلقائي؛ اضغط لتغيير العنوان',
      ),
    };
    return IconButton(
      onPressed: _showServerDialog,
      icon: Icon(icon, size: 22),
      tooltip: tooltip,
      color: color,
    );
  }

  Future<void> _showServerDialog() async {
    final api = ref.read(apiServiceProvider);
    final controller = TextEditingController(text: api.baseUrl);
    final tokenController = TextEditingController(text: api.configuredAuthToken ?? '');
    bool testing = false;
    bool testedOk = false;
    String? error;

    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          backgroundColor: AppColors.surface,
          title: const Text(
            'عنوان الخادم',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'أدخل عنوان الخادم الذي يعمل عليه الباك-إند.',
                style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: controller,
                keyboardType: TextInputType.url,
                textDirection: TextDirection.ltr,
                decoration: const InputDecoration(
                  hintText: 'http://<ip>:8001',
                  prefixIcon: Icon(Icons.dns, size: 20),
                ),
                onChanged: (_) => setDialogState(() {
                  testedOk = false;
                  error = null;
                }),
                onSubmitted: (_) async {
                  setDialogState(() => testing = true);
                  final url = _normalizeUrl(controller.text);
                  final ok = await ApiService.testServerUrl(url);
                  setDialogState(() {
                    testing = false;
                    testedOk = ok;
                    error = ok
                        ? null
                        : 'تعذر الاتصال. تأكد من العنوان والشبكة.';
                  });
                },
              ),
              if (error != null) ...[
                const SizedBox(height: 8),
                Text(
                  error!,
                  style: AppTextStyles.caption.copyWith(
                    color: AppColors.danger,
                  ),
                ),
              ],
              const SizedBox(height: 16),
              TextField(
                controller: tokenController,
                obscureText: true,
                textDirection: TextDirection.ltr,
                decoration: const InputDecoration(
                  labelText: 'مفتاح الوصول (اختياري)',
                  hintText: 'X-Auth-Token',
                  prefixIcon: Icon(Icons.key, size: 20),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'هو مفتاح الحماية الذي يطلبه الخادم. يُحفظ على الجهاز فقط ولا يُضمَّن في التطبيق.',
                style: AppTextStyles.caption.copyWith(
                  color: AppColors.textSecondary,
                ),
              ),
              if (testedOk) ...[
                const SizedBox(height: 8),
                Row(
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
            ],
          ),
          actions: [
            TextButton(
              onPressed: testing
                  ? null
                  : () async {
                      setDialogState(() => testing = true);
                      final url = _normalizeUrl(controller.text);
                      final ok = await ApiService.testServerUrl(url);
                      setDialogState(() {
                        testing = false;
                        testedOk = ok;
                        error = ok
                            ? null
                            : 'تعذر الاتصال. تأكد من العنوان والشبكة.';
                      });
                    },
              child: testing
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('اختبار'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إلغاء'),
            ),
            ElevatedButton(
              onPressed: testedOk
                  ? () => Navigator.pop(ctx, controller.text)
                  : null,
              child: const Text('حفظ'),
            ),
          ],
        ),
      ),
    );

    if (result == null || result.isEmpty) return;
    final url = _normalizeUrl(result);
    if (!mounted) return;
    await api.setAuthToken(tokenController.text);
    await api.reconnect(url);
    await api.setDiscoveryAnchor(url);
    ref.read(videoJobsProvider.notifier).refresh();
    ref.invalidate(languagesProvider);
    controller.dispose();
    tokenController.dispose();
  }

  String _normalizeUrl(String raw) {
    var url = raw.trim().replaceAll(RegExp(r'/$'), '');
    if (url.isNotEmpty && !url.startsWith('http')) url = 'http://$url';
    // C6: an explicit https:// scheme is NEVER downgraded to http://.
    return url;
  }

  Widget _buildSettingsCard(Map<String, String> langs) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Container(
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
                    label: 'لغة الفيديو',
                    value: _sourceLang,
                    languages: langs,
                    onChanged: (v) => setState(() => _sourceLang = v),
                    allowAuto: true,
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
                    languages: langs,
                    onChanged: (v) => setState(() => _targetLang = v),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.s2),
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'fast', label: Text('سريع')),
                ButtonSegment(value: 'pro', label: Text('احترافي')),
              ],
              selected: {_quality},
              onSelectionChanged: (s) => setState(() => _quality = s.first),
              style: ButtonStyle(
                visualDensity: VisualDensity.compact,
                foregroundColor: WidgetStatePropertyAll(AppColors.textPrimary),
                backgroundColor: WidgetStatePropertyAll(AppColors.surface),
                side: WidgetStatePropertyAll(
                  BorderSide(color: AppColors.border),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSectionTitle(VideoJobsState jobsState) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: Row(
        children: [
          Text('فيديوهاتي', style: AppTextStyles.subtitle),
          if (jobsState.jobs.isNotEmpty) ...[
            const SizedBox(width: 6),
            Text(
              '${jobsState.jobs.length}',
              style: AppTextStyles.caption.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
          ],
          const Spacer(),
          if (jobsState.activeCount > 0)
            Text(
              'نشطة: ${jobsState.activeCount}',
              style: AppTextStyles.caption.copyWith(color: AppColors.primary),
            ),
        ],
      ),
    );
  }

  Widget _buildJobsList(VideoJobsState jobsState, Map<String, String> langs) {
    if (jobsState.loading) {
      return const Center(
        child: CircularProgressIndicator(color: AppColors.primary),
      );
    }
    if (jobsState.jobs.isEmpty && jobsState.error != null) {
      return _buildJobsError(jobsState.error!);
    }
    if (jobsState.jobs.isEmpty) {
      return const EmptyState(
        icon: Icons.video_library_outlined,
        message: 'لا توجد فيديوهات بعد\nاضغط زر الإضافة لبدء الترجمة',
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      itemCount: jobsState.jobs.length,
      itemBuilder: (context, i) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Dismissible(
          key: ValueKey(jobsState.jobs[i].id),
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
              size: 24,
            ),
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
                    title: const Text('حذف المهمة'),
                    content: const Text('هل تريد حذف هذه المهمة؟'),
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

  Widget _buildJobsError(String message) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.s5),
        child: Container(
          padding: const EdgeInsets.all(AppSpacing.s4),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: AppRadius.rMd,
            border: Border.all(color: AppColors.border),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.cloud_off,
                color: AppColors.danger,
                size: 40,
              ),
              const SizedBox(height: AppSpacing.s3),
              Text(
                message,
                textAlign: TextAlign.center,
                style: AppTextStyles.body.copyWith(
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.s3),
              OutlinedButton.icon(
                onPressed: () {
                  ref.read(videoJobsProvider.notifier).refresh();
                  ref.invalidate(languagesProvider);
                },
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('إعادة المحاولة'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildUploadButton(VideoJobsState jobsState) {
    // Show the live stage + real percentage of the active job on the button
    // itself, so progress is visible from the moment a video is picked even
    // while its card is still being laid out.
    final active = jobsState.jobs.where((j) => j.isActive).toList();
    final current = active.isNotEmpty ? active.first : null;
    final busy = _uploading || current != null;
    final label = current != null
        ? '${current.stageMessage} ${current.progress}%'
        : (_uploading ? 'جارٍ الرفع...' : 'إضافة فيديو');
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: ElevatedButton.icon(
        onPressed: busy ? null : _pickAndUpload,
        style: ElevatedButton.styleFrom(
          backgroundColor: AppColors.primary,
          minimumSize: const Size.fromHeight(44),
        ),
        icon: busy
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              )
            : const Icon(Icons.add, size: 20),
        label: Text(label, style: AppTextStyles.subtitle),
      ),
    );
  }
}
