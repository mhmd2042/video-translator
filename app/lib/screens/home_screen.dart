import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/video_job.dart';
import '../providers/providers.dart';
import '../services/api_service.dart';
import '../services/filler_words.dart';
import '../services/foreground_service.dart';
import '../services/glossary.dart';
import '../services/job_checkpoint.dart';
import '../services/local_transcriber.dart';
import '../services/relay_server.dart';
import '../services/subtitle_format.dart';
import '../services/subtitle_settings.dart';
import '../services/subtitle_style.dart';
import '../theme.dart';
import '../widgets/app_logo.dart';
import '../widgets/empty_state.dart';
import '../widgets/job_card.dart';
import '../widgets/language_picker.dart';
import 'doc_screen.dart';
import 'glossary_screen.dart';
import 'subtitle_editor_screen.dart';
import 'subtitle_preview_screen.dart';
import 'subtitle_settings_screen.dart';
import 'video_ocr_screen.dart';

/// Outcome of one [_runJob] execution, decided by the queue pump.
enum _JobOutcome { done, failed, canceled, paused, networkPaused }

/// Internal control-flow signal: pause was requested (by the user, between
/// stages / transcription chunks). Carries no data; the checkpoint already
/// holds the saved progress.
class _PausedSignal implements Exception {}

/// One entry of the waiting queue: the picked file plus the settings it was
/// picked with (languages/quality are snapshotted at pick time, so changing
/// the settings later does not affect videos already queued).
class _QueueItem {
  final String jobId;
  final String filePath;
  final String sourceLang;
  final String targetLang;

  /// Item 3: all languages to translate into, primary ([targetLang]) first.
  final List<String> targetLangs;

  final String quality;

  /// Resume from the saved checkpoint instead of starting over.
  bool resumeFromCheckpoint;

  _QueueItem({
    required this.jobId,
    required this.filePath,
    required this.sourceLang,
    required this.targetLang,
    required this.quality,
    List<String>? targetLangs,
    this.resumeFromCheckpoint = false,
  }) : targetLangs = targetLangs ?? [targetLang];
}

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> {
  String _sourceLang = 'auto';
  String _targetLang = 'ar';
  String _quality = 'fast';

  /// Item 3: extra target languages (besides [_targetLang]) picked for the
  /// next videos. They are translated from the same transcription, so
  /// adding a language costs translation time only — never re-transcription.
  final Set<String> _extraLangs = {};

  /// Waiting queue, head first. Processed strictly one at a time by
  /// [_pumpQueue]; the add button never blocks on it.
  final List<_QueueItem> _queue = [];

  /// True while [_pumpQueue] is running.
  bool _processing = false;

  /// A pump run was requested while [_pumpQueue] was already running.
  /// The pump honours it in its `finally` block, so a resume that lands
  /// while the pump is busy finishing another job can never be swallowed
  /// (previously the resume's `_pumpQueue()` call returned at once on
  /// `if (_processing) return` and nothing ever re-ran the pump, leaving
  /// the job stuck in 'queued' forever).
  bool _pumpPending = false;

  /// Jobs with a pause request that has not landed yet: the job is still
  /// running its current chunk/stage. A resume for one of these must wait
  /// until the pause has actually taken effect (see [_resumePending]).
  final Set<String> _pausingJobs = {};

  /// Resume requests that arrived while the job was still pausing. They
  /// are honoured by the `_PausedSignal` handler once the job is really
  /// paused, instead of racing the pause.
  final Set<String> _resumePending = {};

  /// Id of the job whose pipeline is currently executing (null between
  /// jobs). Used to decide whether a pause request can still land.
  String? _currentJobId;

  final Set<String> _cancelRequests = {};
  final Set<String> _pauseRequests = {};

  /// Jobs auto-paused by a network drop; resumed automatically when the
  /// connection comes back (see [_autoResumeNetworkPaused]).
  final Set<String> _networkPaused = {};

  /// Guard against double auto-resume of the same job.
  final Set<String> _autoResuming = {};

  /// In-memory checkpoints, mirrored on disk (see [_checkpointDir]).
  final Map<String, JobCheckpoint> _checkpoints = {};

  /// Subtitle appearance + dual-language + glossary, loaded from the
  /// device at startup and reloaded after the settings screens close.
  SubtitleStyle _subtitleStyle = SubtitleStyle.defaults;
  bool _dualSubtitles = false;

  /// Item 4: global timing shift (ms) applied at preview / export / burn.
  int _timingShiftMs = 0;

  /// Item 5: whether the `[1]` speaker prefix is shown in preview /
  /// export / burn.
  bool _showSpeakers = true;

  /// Item 7: strip hesitation sounds from the transcript before
  /// translation (toggleable in the subtitle settings).
  bool _removeFillers = true;
  Glossary _glossary = const Glossary();

  /// Job ids whose checkpoint holds segments, i.e. jobs whose subtitles
  /// can be edited / previewed / exported. Populated at startup from
  /// the checkpoint dir and kept up to date as checkpoints are saved.
  final Set<String> _editableJobIds = {};

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void dispose() {
    unawaited(ForegroundService.stop());
    super.dispose();
  }

  Future<void> _init() async {
    // C2: RelayServer is OFF by default. It used to start automatically and
    // listen on all interfaces (0.0.0.0:8899) with no authentication. It is
    // only started manually now, on loopback, when the operator explicitly
    // needs the phone-relay translation path.
    unawaited(_registerRelayLoop());
    unawaited(_loadSubtitleSettings());
  }

  /// Loads the saved subtitle style, dual-language toggle and glossary,
  /// and scans the checkpoint dir for jobs whose subtitles can be edited.
  Future<void> _loadSubtitleSettings() async {
    _subtitleStyle = await SubtitleSettingsStore.loadStyle();
    _dualSubtitles = await SubtitleSettingsStore.loadDual();
    _showSpeakers = await SubtitleSettingsStore.loadShowSpeakers();
    _removeFillers = await SubtitleSettingsStore.loadRemoveFillers();
    _timingShiftMs = await SubtitleSettingsStore.loadShiftMs();
    _glossary = await SubtitleSettingsStore.loadGlossary();
    try {
      final cps = await JobCheckpoint.loadAll(await _checkpointDir());
      _editableJobIds
        ..clear()
        ..addAll([
          for (final cp in cps)
            if (cp.segments.isNotEmpty) cp.jobId,
        ]);
    } catch (_) {}
    if (mounted) setState(() {});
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

  Future<Directory> _checkpointDir() async {
    final dir = await getApplicationCacheDirectory();
    final c = Directory('${dir.path}/checkpoints');
    if (!c.existsSync()) c.createSync(recursive: true);
    return c;
  }

  /// Asks once (at the first processing run) to exempt the app from
  /// battery optimizations, so Doze / App Standby does not kill the
  /// foreground service in the background. The dialog also explains the
  /// manual MIUI "Autostart" step, which no app can enable itself.
  Future<void> _maybeAskBatteryExemption() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool('battery_exemption_asked') == true) return;
      await prefs.setBool('battery_exemption_asked', true);
      if (!mounted) return;
      if (await ForegroundService.isIgnoringBatteryOptimizations) return;
      if (!mounted) return;
      final open = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: AppColors.surface,
          title: const Text(
            'العمل في الخلفية',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          content: const Text(
            'ليستمر التطبيق في ترجمة الفيديو عند الخروج منه أو إطفاء الشاشة، اسمح له بتجاهل تحسين البطارية.\n\nملاحظة مهمة لأجهزة شاومي / ريدمي (MIUI): قد تحتاج أيضاً تفعيل «التشغيل التلقائي» يدوياً من إعدادات الجوال: الإعدادات ← التطبيقات ← مترجم الفيديو ← التشغيل التلقائي.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('لاحقاً'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('فتح الإعدادات'),
            ),
          ],
        ),
      );
      if (open == true) {
        await ForegroundService.requestIgnoreBatteryOptimizations();
      }
    } catch (_) {}
  }

  void _showSnack(String message, {int seconds = 4}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: Duration(seconds: seconds)),
    );
  }

  // ---------------------------------------------------------------- queue

  /// Picks videos and appends them to the waiting queue. The button stays
  /// enabled while another video is processing: picked videos simply wait
  /// their turn. Each video gets its card (and its place in the counter)
  /// immediately, before any processing starts.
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

    final notifier = ref.read(videoJobsProvider.notifier);
    for (final f in files) {
      // Millisecond ids must stay unique within one batch: ids double as
      // the "local job" marker in VideoJobsNotifier.cancelJob.
      await Future<void>.delayed(const Duration(milliseconds: 2));
      final id = DateTime.now().millisecondsSinceEpoch.toString();
      final job = VideoJob(
        id: id,
        filename: f.uri.pathSegments.last,
        sourceLang: _sourceLang,
        targetLang: _targetLang,
        quality: _quality,
        status: 'queued',
        progress: 0,
        stageMessage: 'في انتظار دورك في القائمة',
        createdAt: DateTime.now().toIso8601String(),
        filePath: f.path,
      );
      notifier.addJob(job);
      notifier.enqueueOrder(id);
      _queue.add(
        _QueueItem(
          jobId: id,
          filePath: f.path,
          sourceLang: _sourceLang,
          targetLang: _targetLang,
          targetLangs: [_targetLang, ..._extraLangs],
          quality: _quality,
        ),
      );
    }
    _requestPump();
  }

  /// Request a pump run. If a pump is already running the request is
  /// remembered in [_pumpPending] and honoured when that pump finishes,
  /// so a resume (or a newly picked video) can never be lost to the
  /// `if (_processing) return` early-out.
  void _requestPump() {
    if (_processing) {
      _pumpPending = true;
      return;
    }
    unawaited(_pumpQueue());
  }

  /// Runs the queue strictly one job at a time. A paused / network-paused
  /// job stays at the head and stops the pump until it is resumed (by the
  /// user, or automatically on reconnect); finished / failed / cancelled
  /// jobs are dropped and the next one starts.
  Future<void> _pumpQueue() async {
    if (_processing) {
      _pumpPending = true;
      return;
    }
    _processing = true;
    // Ask once about ignoring battery optimizations, so background
    // processing is not killed by Doze; the dialog also explains the
    // manual MIUI Autostart step.
    unawaited(_maybeAskBatteryExemption());
    try {
      while (_queue.isNotEmpty) {
        final item = _queue.first;
        final outcome = await _runJob(item);
        if (outcome == _JobOutcome.paused ||
            outcome == _JobOutcome.networkPaused) {
          break;
        }
        // Remove by id, not by index: a resume/retry may have inserted
        // another job at the head while this one was running, and
        // removeAt(0) would then drop the newly inserted job instead of
        // the finished one, leaving it stuck in 'queued' forever.
        _queue.removeWhere((q) => q.jobId == item.jobId);
        // A deferred resume for a finished job can never land now.
        _resumePending.remove(item.jobId);
        ref.read(videoJobsProvider.notifier).dequeueOrder(item.jobId);
      }
    } finally {
      _processing = false;
      // A resume that arrived while the pump was still unwinding the
      // paused job — after the `_PausedSignal` handler had already run,
      // so it could not honour it — is honoured here instead: the paused
      // job is still at the head, so the pump must run again. (Note:
      // [_runJob]'s `finally` deliberately does NOT clear
      // [_resumePending], or this check would never see the request.)
      if (_queue.isNotEmpty &&
          _resumePending.remove(_queue.first.jobId)) {
        _pumpPending = true;
      }
      if (_pumpPending) {
        _pumpPending = false;
        unawaited(_pumpQueue());
      } else {
        // Nothing is running any more: drop the foreground service so
        // the notification disappears.
        unawaited(ForegroundService.stop());
      }
    }
  }

  // ------------------------------------------------------------- pipeline

  /// Runs one queued job through extract -> transcribe (chunked) ->
  /// translate -> SRT -> burn, skipping every stage the checkpoint says is
  /// already done. Returns how the run ended so the pump knows whether to
  /// continue with the next video.
  Future<_JobOutcome> _runJob(_QueueItem item) async {
    final id = item.jobId;
    _currentJobId = id;
    final notifier = ref.read(videoJobsProvider.notifier);

    JobCheckpoint? cp = _checkpoints[id];
    if (cp == null) {
      try {
        cp = await JobCheckpoint.load(await _checkpointDir(), id);
      } catch (_) {
        cp = null;
      }
      if (cp != null) _checkpoints[id] = cp;
    }
    cp ??= JobCheckpoint(
      jobId: id,
      filePath: item.filePath,
      filename: item.filePath.split('/').last,
      sourceLang: item.sourceLang,
      targetLang: item.targetLang,
      targetLangs: item.targetLangs,
      quality: item.quality,
    );
    final checkpoint = cp;

    final file = File(checkpoint.filePath);
    if (!file.existsSync()) {
      _updateJob(
        id,
        status: 'failed',
        msg: 'فشل: الملف الأصلي غير موجود على الجهاز',
        error: 'الملف الأصلي غير موجود: ${checkpoint.filePath}',
      );
      return _JobOutcome.failed;
    }

    Future<void> saveCp() async {
      try {
        await checkpoint.save(await _checkpointDir());
      } catch (_) {}
      _checkpoints[id] = checkpoint;
      if (checkpoint.segments.isNotEmpty) _editableJobIds.add(id);
    }

    // Last progress shown in the foreground-service notification, so
    // updates that carry only a new message do not reset the bar.
    var fgProgress = checkpoint.progress;

    void update({
      String? status,
      int? progress,
      String? msg,
      String? outputUrl,
      String? error,
    }) {
      if (!mounted) return;
      notifier.updateJob(
        id,
        (j) => j.copyWith(
          status: status,
          progress: progress,
          stageMessage: msg,
          outputUrl: outputUrl,
          error: error,
        ),
      );
      if (progress != null) fgProgress = progress;
      unawaited(
        ForegroundService.update(
          title: checkpoint.filename,
          text: msg ?? 'جارٍ ترجمة الفيديو...',
          progress: fgProgress,
        ),
      );
    }

    void checkCancel() {
      if (_cancelRequests.contains(id)) throw Exception('canceled');
    }

    void checkPause() {
      if (_pauseRequests.contains(id)) throw _PausedSignal();
    }

    /// Pauses the job because the network dropped mid-stage, keeping the
    /// checkpoint so the auto-resume on reconnect continues from the same
    /// stage instead of starting over.
    Future<_JobOutcome> networkPause(String reason) async {
      _networkPaused.add(id);
      await saveCp();
      update(
        status: 'paused',
        msg: 'انقطع الاتصال — سيُستأنف تلقائياً عند عودة النت',
        error: reason,
      );
      _showSnack(
        'انقطع الاتصال بالخادم — أُوقفت «${checkpoint.filename}» مؤقتاً وستُستأنف تلقائياً عند عودة الاتصال',
        seconds: 5,
      );
      return _JobOutcome.networkPaused;
    }

    try {
      // Keep the process alive in the background while this job runs:
      // the foreground service (with its progress notification) starts
      // here and stops when the pump empties (see _pumpQueue finally).
      unawaited(
        ForegroundService.start(
          title: checkpoint.filename,
          text: 'جارٍ ترجمة الفيديو...',
          progress: checkpoint.progress,
        ),
      );

      // A checkpoint stuck at 'burning' means the burn already reached
      // the server: there is nothing to run locally. Surface the
      // server's truth instead of silently returning 'done' with a
      // stale card (or leaving the card stuck if the server lost it).
      if (checkpoint.stage == 'burning') {
        update(
          status: 'burning',
          progress: 90,
          msg: 'جارٍ التحقق من نتيجة الحرق على الخادم...',
        );
        try {
          final serverJobs = await ref.read(apiServiceProvider).fetchJobs();
          VideoJob? server;
          for (final j in serverJobs) {
            if (j.id == id) {
              server = j;
              break;
            }
          }
          if (server == null) {
            // The server no longer knows this job (expired / deleted):
            // fall through and re-burn from the saved SRT instead of
            // leaving a stuck card.
            checkpoint.stage = 'translated';
            await saveCp();
          } else if (server.isDone) {
            update(
              status: 'done',
              progress: 100,
              msg: 'اكتملت الترجمة',
              outputUrl: server.outputUrl,
            );
            return _JobOutcome.done;
          } else if (server.isFailed) {
            update(
              status: 'failed',
              msg: 'فشل الحرق على الخادم',
              error: server.error,
            );
            return _JobOutcome.failed;
          } else {
            // Still burning on the server: SSE / poll will flip the
            // card when it finishes.
            return _JobOutcome.done;
          }
        } catch (_) {
          // Offline: leave the card resumable and let the server
          // refresh on reconnect sync the real state.
          update(
            status: 'paused',
            msg: 'تعذر التحقق من نتيجة الحرق — استأنف عند عودة الاتصال',
          );
          return _JobOutcome.failed;
        }
      }

      // -- Stage 1: extract audio (skipped when already extracted) ------
      if (checkpoint.stage == 'start' ||
          checkpoint.wavPath == null ||
          !File(checkpoint.wavPath!).existsSync()) {
        checkCancel();
        checkPause();
        update(
          status: 'transcribing',
          progress: 2,
          msg: 'استخراج الصوت من الفيديو...',
        );
        checkpoint.wavPath = await LocalTranscriber.extractAudioWav(
          file.path,
        );
        checkpoint.stage = 'extracted';
        await saveCp();
      }

      // -- Stage 2: transcribe in 20 s chunks, checkpoint after each ----
      if (checkpoint.stage == 'extracted') {
        checkCancel();
        checkPause();
        update(progress: 5, msg: 'تحميل النموذج وتفريغ الكلام...');
        // English-only (*EnQ8) models are faster and more accurate for English,
        // but they cannot transcribe other languages: an explicitly non-English
        // source must use the multilingual model with the real language, or the
        // transcript (and therefore the translation) is garbage.
        final isEnglish =
            checkpoint.sourceLang == 'en' || checkpoint.sourceLang == 'auto';
        final model = LocalTranscriber.modelForQuality(
          checkpoint.quality,
          isEnglish,
        );
        final whisperLang = checkpoint.sourceLang == 'auto'
            ? 'en'
            : checkpoint.sourceLang;
        final transcriber = LocalTranscriber(model: model);
        final already = [
          for (final m in checkpoint.segments) LocalSegment.fromJson(m),
        ];
        List<LocalSegment> segments;
        try {
          segments = await transcriber.transcribeChunked(
            checkpoint.wavPath!,
            language: whisperLang,
            nProcessors: LocalTranscriber.processorsForQuality(
              checkpoint.quality,
            ),
            alreadyDone: already,
            alreadyDoneUpToMs: checkpoint.transcribedUpToMs,
            onProgress: (p) {
              // Transcription is the first ~30% of the whole pipeline.
              final mapped = 5 + (p * 25 ~/ 100);
              update(progress: mapped, msg: 'تفريغ الكلام... $p%');
            },
            onChunkDone: (done, upTo) {
              checkpoint.segments = [
                for (final s in done) s.toJson(),
              ];
              checkpoint.transcribedUpToMs = upTo;
              unawaited(saveCp());
            },
            shouldStop: () => _pauseRequests.contains(id),
          );
        } on ChunkedTranscriptionPaused catch (p) {
          checkpoint.segments = p.partialSegments;
          checkpoint.transcribedUpToMs = p.doneUpToMs;
          await saveCp();
          throw _PausedSignal();
        }
        if (segments.isEmpty) {
          throw Exception('لم يُعثر على كلام في الفيديو');
        }
        // Item 7: strip hesitation sounds from the transcript before
        // translation (toggleable in the subtitle settings; new
        // transcriptions only — already-saved checkpoints keep their text).
        if (_removeFillers) {
          final cleaned = cleanFillerSegments(
            segments,
            checkpoint.sourceLang,
          );
          if (cleaned.isNotEmpty) segments = cleaned;
        }
        checkpoint.segments = [for (final s in segments) s.toJson()];
        checkpoint.stage = 'transcribed';
        await saveCp();
      }

      final segments = [
        for (final m in checkpoint.segments) LocalSegment.fromJson(m),
      ];

      // When the source was 'auto', detect it from the transcript script so
      // the server translates from the real language instead of 'auto'
      // (DeepL used to silently map auto -> English).
      final detectedLang = checkpoint.sourceLang == 'auto'
          ? (checkpoint.detectedLang.isNotEmpty
                ? checkpoint.detectedLang
                : _detectLangFromText(segments.map((s) => s.text).join(' ')))
          : checkpoint.sourceLang;
      checkpoint.detectedLang = detectedLang;

      // -- Stage 3: translate (skipped when already translated) ---------
      if (checkpoint.stage == 'transcribed') {
        checkCancel();
        checkPause();
        update(
          status: 'translating',
          progress: 30,
          msg: 'ترجمة ${segments.length} مقطع...',
        );
        final api = ref.read(apiServiceProvider);
        try {
          // Glossary (feature 5): shield fixed terms with placeholders
          // before sending, restore the fixed translations afterwards.
          // The checkpoint segments themselves are never modified — only
          // the text sent to the server is protected. Skipped entirely
          // when the glossary is empty (zero risk to normal translation).
          final protector = GlossaryProtector(_glossary);
          final sendSegments = _glossary.isEmpty
              ? segments
              : [
                  for (final s in segments)
                    LocalSegment(
                      index: s.index,
                      startMs: s.startMs,
                      endMs: s.endMs,
                      text: protector.protect(s.text),
                      speaker: s.speaker,
                    ),
                ];
          // Item 3: several target languages are translated from the same
          // transcription in one batch request (no re-transcription).
          // A single language keeps the original translateBatch path.
          if (checkpoint.targetLangs.length > 1) {
            final byLang = await api.translateBatchMulti(
              segments: sendSegments.map((s) => s.toJson()).toList(),
              sourceLang: detectedLang,
              targetLangs: checkpoint.targetLangs,
            );
            final primary =
                byLang[checkpoint.targetLang] ?? <int, String>{};
            checkpoint.translations = {
              for (final e in primary.entries)
                e.key.toString(): protector.restore(e.value),
            };
            checkpoint.translationsByLang = {
              for (final lang in checkpoint.targetLangs)
                if (lang != checkpoint.targetLang)
                  lang: {
                    for (final e in (byLang[lang] ?? <int, String>{}).entries)
                      e.key.toString(): protector.restore(e.value),
                  },
            };
          } else {
            final map = await api.translateBatch(
              segments: sendSegments.map((s) => s.toJson()).toList(),
              sourceLang: detectedLang,
              targetLang: checkpoint.targetLang,
            );
            checkpoint.translations = {
              for (final e in map.entries)
                e.key.toString(): protector.restore(e.value),
            };
          }
        } catch (e) {
          if (_isNetworkError(e)) {
            return await networkPause('انقطع الاتصال أثناء الترجمة: $e');
          }
          rethrow;
        }
        checkpoint.stage = 'translated';
        await saveCp();
      }

      // -- Stage 4: build SRT -------------------------------------------
      // Always rebuilt (not only when missing): the user may have edited
      // the segments in the subtitle editor, or toggled dual-language,
      // after the SRT was first built. Rebuilding is deterministic from
      // segments + translations + the current dual setting, so a resume
      // can never burn a stale SRT.
      if (checkpoint.stage == 'translated') {
        checkCancel();
        checkPause();
        checkpoint.srt = _buildSrtFromCheckpoint(checkpoint);
        await saveCp();
      }

      // -- Stage 5: burn (re-uploaded on resume; earlier stages are not
      //    repeated because the SRT and segments are already saved) ------
      if (checkpoint.stage == 'translated') {
        checkCancel();
        checkPause();
        update(progress: 55, msg: 'بناء ملف الترجمة...');
        update(
          status: 'burning',
          progress: 70,
          msg: 'حرق الترجمة على الخادم...',
        );
        final api = ref.read(apiServiceProvider);
        try {
          await api.startBurn(
            jobId: id,
            video: file,
            srtText: checkpoint.srt!,
            targetLang: checkpoint.targetLang,
            sourceLang: detectedLang,
            subtitleStyle: _subtitleStyle,
          );
        } catch (e) {
          if (_isNetworkError(e)) {
            return await networkPause('انقطع الاتصال أثناء الحرق: $e');
          }
          rethrow;
        }
        checkpoint.stage = 'burning';
        await saveCp();
        // Burn accepted; the server job (same id) will flip this card to
        // 'done' with the download link via SSE/poll. Until then show real
        // progress instead of freezing at 70%.
        update(progress: 90, msg: 'جارٍ تجهيز الفيديو المترجم...');
      }
      return _JobOutcome.done;
    } on _PausedSignal {
      _pauseRequests.remove(id);
      await saveCp();
      update(
        status: 'paused',
        msg: 'متوقف مؤقتاً — اضغط استئناف للمتابعة من حيث توقفت',
      );
      _showSnack(
        'تم الإيقاف المؤقت — التقدم محفوظ وسيُستأنف من آخر مقطع مكتمل',
      );
      if (_resumePending.remove(id)) {
        // A resume arrived while this pause was still landing: the job is
        // already at the head of the queue, so just run the pump again
        // instead of leaving it paused with a lost resume behind it.
        // (_requestPump remembers the request if the pump is still busy
        // finishing this very job.)
        _requestPump();
      }
      return _JobOutcome.paused;
    } catch (e) {
      if (e.toString().contains('canceled')) {
        update(status: 'canceled', msg: 'أُلغيت المعالجة');
        return _JobOutcome.canceled;
      } else {
        update(status: 'failed', msg: 'فشل: $e', error: e.toString());
        _showSnack(
          'فشلت معالجة ${checkpoint.filename}: $e',
          seconds: 5,
        );
        return _JobOutcome.failed;
      }
    } finally {
      _cancelRequests.remove(id);
      _pauseRequests.remove(id);
      _pausingJobs.remove(id);
      if (_currentJobId == id) _currentJobId = null;
    }
  }

  void _updateJob(
    String id, {
    String? status,
    String? msg,
    String? error,
  }) {
    if (!mounted) return;
    ref.read(videoJobsProvider.notifier).updateJob(
      id,
      (j) => j.copyWith(status: status, stageMessage: msg, error: error),
    );
  }

  /// Network errors (socket / timeout / connection reset...) vs. real
  /// failures (HTTP 4xx/5xx, empty transcript...). Only the former pause
  /// the job for auto-resume; the latter fail it for manual retry.
  bool _isNetworkError(Object e) {
    if (e is SocketException ||
        e is HttpException ||
        e is TimeoutException ||
        e is http.ClientException) {
      return true;
    }
    final s = e.toString().toLowerCase();
    return s.contains('socketexception') ||
        s.contains('failed host lookup') ||
        s.contains('network is unreachable') ||
        s.contains('connection refused') ||
        s.contains('connection reset') ||
        s.contains('connection closed') ||
        s.contains('broken pipe') ||
        s.contains('software caused connection abort');
  }

  /// Auto-resume after the connection comes back: every job that was
  /// auto-paused by a network drop restarts from its checkpoint, and the
  /// user is told it resumed. Triggered from the connection listener in
  /// [build].
  void _autoResumeNetworkPaused() {
    if (_networkPaused.isEmpty || !mounted) return;
    final ids = _networkPaused.toList();
    _networkPaused.clear();
    for (final id in ids) {
      if (_autoResuming.contains(id)) continue;
      final jobs = ref.read(videoJobsProvider).jobs;
      VideoJob? job;
      for (final j in jobs) {
        if (j.id == id) {
          job = j;
          break;
        }
      }
      if (job == null || !job.isPaused) continue;
      _autoResuming.add(id);
      final name = job.filename;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _showSnack('عاد الاتصال — استئناف «$name» تلقائياً من حيث توقف');
      });
      unawaited(
        _resumeJob(job).whenComplete(() => _autoResuming.remove(id)),
      );
    }
  }

  // ------------------------------------------------------- user actions

  /// Pause the currently running job. Takes effect within ~400 ms inside
  /// transcription: the pause request is checked in the progress polling
  /// of the current 20 s chunk and the wait is abandoned at once (the
  /// native Whisper call itself cannot be cancelled, so its isolate
  /// finishes that one short chunk on its own; only finished chunks are
  /// checkpointed, so the abandoned chunk is redone on resume). At a
  /// stage boundary it takes effect at the next `checkPause()`. A job
  /// whose burn already reached the server cannot be paused (the server
  /// finishes it); cancel it instead if needed.
  Future<void> _pauseJob(VideoJob job) async {
    if (job.id == _currentJobId) {
      _pauseRequests.add(job.id);
      _pausingJobs.add(job.id);
      ref.read(videoJobsProvider.notifier).updateJob(
        job.id,
        (j) => j.copyWith(stageMessage: 'جارٍ الإيقاف المؤقت...'),
      );
    } else if (job.status == 'burning') {
      _showSnack(
        'الحرق يعمل على الخادم الآن ولا يمكن إيقافه مؤقتاً — سيكمل، ويمكنك إلغاؤه من بطاقته إن أردت',
        seconds: 5,
      );
    } else {
      _showSnack('لا يمكن الإيقاف المؤقت الآن');
    }
  }

  /// Resume a paused job, or retry a failed / cancelled one, from its
  /// checkpoint — without asking the user to pick the file again. The job
  /// goes to the head of the queue.
  ///
  /// The status shown is honest about what happens next: when the job is
  /// at the head and the pump is free it restarts at once, so it is shown
  /// as running right away (with the stage it resumes from); 'queued' is
  /// only shown when another job is genuinely running ahead of it.
  Future<void> _resumeJob(VideoJob job) async {
    // Resume racing a pause that has not landed yet: the job is still
    // running and its pause will flip it to 'paused' in a moment. Do not
    // touch the queue or the status now; the `_PausedSignal` handler
    // honours the deferred resume as soon as the pause takes effect.
    if (_pausingJobs.contains(job.id)) {
      _resumePending.add(job.id);
      _showSnack(
        'جارٍ إيقاف «${job.filename}» مؤقتاً — سيُستأنف تلقائياً فور اكتمال الإيقاف',
        seconds: 4,
      );
      return;
    }
    final existing = _queue.indexWhere((q) => q.jobId == job.id);
    if (existing >= 0) {
      final item = _queue.removeAt(existing);
      item.resumeFromCheckpoint = true;
      _queue.insert(0, item);
    } else {
      String? filePath = job.filePath ?? _checkpoints[job.id]?.filePath;
      List<String>? resumeLangs = _checkpoints[job.id]?.targetLangs;
      if (filePath == null) {
        try {
          final cp = await JobCheckpoint.load(
            await _checkpointDir(),
            job.id,
          );
          filePath = cp?.filePath;
          resumeLangs = cp?.targetLangs;
          if (cp != null) _checkpoints[job.id] = cp;
        } catch (_) {}
      }
      if (filePath == null || !File(filePath).existsSync()) {
        _showSnack(
          'تعذرت إعادة «${job.filename}»: الملف الأصلي غير موجود — أضف الفيديو من جديد',
          seconds: 5,
        );
        return;
      }
      _queue.insert(
        0,
        _QueueItem(
          jobId: job.id,
          filePath: filePath,
          sourceLang: job.sourceLang,
          targetLang: job.targetLang,
          targetLangs: resumeLangs ?? [job.targetLang],
          quality: job.quality,
          resumeFromCheckpoint: true,
        ),
      );
      final notifier = ref.read(videoJobsProvider.notifier);
      notifier.enqueueOrder(job.id);
    }
    _networkPaused.remove(job.id);
    // Head of the queue with a free pump: the job restarts immediately,
    // so show it running now — never 'queued' with "waiting your turn"
    // while nothing else is running. Otherwise it really is waiting
    // behind the job currently running.
    final isHead = _queue.isNotEmpty && _queue.first.jobId == job.id;
    if (isHead && !_processing) {
      final (status, msg) = _resumeRunningStatus(job.id);
      ref.read(videoJobsProvider.notifier).updateJob(
        job.id,
        (j) => j.copyWith(status: status, stageMessage: msg, error: null),
      );
    } else {
      ref.read(videoJobsProvider.notifier).updateJob(
        job.id,
        (j) => j.copyWith(
          status: 'queued',
          stageMessage: 'في انتظار دورك في القائمة',
          error: null,
        ),
      );
    }
    // _requestPump (not a bare _pumpQueue call): if the pump is still
    // busy finishing a job, the request is remembered and honoured when
    // it exits instead of being silently dropped.
    _requestPump();
  }

  /// Running status + message to show the moment a resumed job restarts
  /// at once, derived from its checkpoint stage so the card never claims
  /// e.g. "transcribing" for a job that is about to burn. [_runJob]
  /// overwrites both within milliseconds with the real stage.
  (String, String) _resumeRunningStatus(String jobId) {
    switch (_checkpoints[jobId]?.stage) {
      case 'translated':
        return ('burning', 'جارٍ الاستئناف — حرق الترجمة على الفيديو...');
      case 'burning':
        return ('burning', 'جارٍ الاستئناف — انتظار تجهيز الفيديو...');
      case 'transcribed':
        return ('translating', 'جارٍ الاستئناف — ترجمة المقاطع...');
      default:
        return ('transcribing', 'جارٍ الاستئناف من حيث توقفت...');
    }
  }

  /// Move a queued job one step earlier / later in the waiting queue.
  Future<void> _moveQueued(VideoJob job, {required bool earlier}) async {
    final i = _queue.indexWhere((q) => q.jobId == job.id);
    if (i >= 0) {
      final j = earlier ? i - 1 : i + 1;
      if (j < 0 || j >= _queue.length) return;
      final item = _queue.removeAt(i);
      _queue.insert(j, item);
    }
    ref.read(videoJobsProvider.notifier).moveQueued(job.id, earlier: earlier);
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

  /// Builds the SRT for a checkpoint from its segments + translations,
  /// honouring the current dual-language setting. Shared by the pipeline
  /// (stage 4) and the editor's save path, so both produce the same file.
  /// Item 3: [lang] builds the SRT for an extra language instead of the
  /// primary one (its translations come from translationsByLang).
  String _buildSrtFromCheckpoint(JobCheckpoint checkpoint, {String? lang}) {
    final translations = (lang != null && lang != checkpoint.targetLang)
        ? (checkpoint.translationsByLang[lang] ?? <String, String>{})
        : checkpoint.translations;
    final lines = shiftLines(
      linesFromCheckpoint(
        checkpoint.segments,
        translations,
      ),
      _timingShiftMs,
    );
    return buildSrt(
      lines,
      mode: _dualSubtitles ? SubtitleMode.dual : SubtitleMode.translated,
      showSpeakers: _showSpeakers,
    );
  }

  /// Loads a job's checkpoint (memory first, then disk), or null when
  /// there is none saved.
  Future<JobCheckpoint?> _loadCheckpoint(String jobId) async {
    final inMemory = _checkpoints[jobId];
    if (inMemory != null) return inMemory;
    try {
      final cp = await JobCheckpoint.load(await _checkpointDir(), jobId);
      if (cp != null) _checkpoints[jobId] = cp;
      return cp;
    } catch (_) {
      return null;
    }
  }

  /// Opens the in-app subtitle editor for [job]. After saving, the
  /// in-memory checkpoint is refreshed so a later resume burns the
  /// edited SRT (the pipeline rebuilds it again at stage 4 anyway).
  Future<void> _openSubtitleEditor(VideoJob job) async {
    final cp = await _loadCheckpoint(job.id);
    if (cp == null || cp.segments.isEmpty) {
      _showSnack('لا توجد ترجمة قابلة للتحرير لهذه المهمة بعد');
      return;
    }
    final dir = await _checkpointDir();
    if (!mounted) return;
    final updated = await Navigator.push<JobCheckpoint>(
      context,
      MaterialPageRoute(
        builder: (_) => SubtitleEditorScreen(
          checkpoint: cp,
          checkpointDir: dir,
          dual: _dualSubtitles,
          showSpeakers: _showSpeakers,
          alreadyBurned: job.isDone,
        ),
      ),
    );
    if (updated != null) {
      _checkpoints[job.id] = updated;
      _editableJobIds.add(job.id);
      if (mounted) setState(() {});
      _showSnack('تم حفظ التعديلات في ملف الترجمة');
    }
  }

  /// Opens the pre-burn preview + subtitle export for [job].
  Future<void> _openSubtitlePreview(VideoJob job) async {
    final cp = await _loadCheckpoint(job.id);
    if (cp == null || cp.segments.isEmpty) {
      _showSnack('لا توجد ترجمة لمعاينتها لهذه المهمة بعد');
      return;
    }
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => SubtitlePreviewScreen(
          checkpoint: cp,
          style: _subtitleStyle,
          dual: _dualSubtitles,
          shiftMs: _timingShiftMs,
          showSpeakers: _showSpeakers,
        ),
      ),
    );
  }

  /// Opens the video-OCR screen for [job] (reads burned-in on-screen
  /// text and merges it into the subtitles). After merging, the
  /// in-memory checkpoint is refreshed like the editor's save path.
  Future<void> _openVideoOcr(VideoJob job) async {
    final cp = await _loadCheckpoint(job.id);
    if (cp == null || cp.segments.isEmpty) {
      _showSnack('لا توجد ترجمة بعد — أكمل تفريغ الفيديو أولاً');
      return;
    }
    if (!File(cp.filePath).existsSync()) {
      _showSnack('الملف الأصلي غير موجود على الجهاز');
      return;
    }
    if (!mounted) return;
    final dir = await _checkpointDir();
    if (!mounted) return;
    final updated = await Navigator.push<JobCheckpoint>(
      context,
      MaterialPageRoute(
        builder: (_) => VideoOcrScreen(
          checkpoint: cp,
          checkpointDir: dir,
        ),
      ),
    );
    if (updated != null) {
      _checkpoints[job.id] = updated;
      _editableJobIds.add(job.id);
      if (mounted) setState(() {});
      _showSnack('تمت إضافة أسطر نصوص الشاشة وترجمتها');
    }
  }

  /// Opens the subtitle appearance settings; reloads them on return.
  Future<void> _openSubtitleSettings() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const SubtitleSettingsScreen()),
    );
    _subtitleStyle = await SubtitleSettingsStore.loadStyle();
    _dualSubtitles = await SubtitleSettingsStore.loadDual();
    _showSpeakers = await SubtitleSettingsStore.loadShowSpeakers();
    _removeFillers = await SubtitleSettingsStore.loadRemoveFillers();
    _timingShiftMs = await SubtitleSettingsStore.loadShiftMs();
    if (mounted) setState(() {});
  }

  /// Opens the glossary editor; reloads the glossary on return.
  Future<void> _openGlossary() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const GlossaryScreen()),
    );
    _glossary = await SubtitleSettingsStore.loadGlossary();
    if (mounted) setState(() {});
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
    _queue.removeWhere((q) => q.jobId == job.id);
    _networkPaused.remove(job.id);
    _checkpoints.remove(job.id);
    _editableJobIds.remove(job.id);
    try {
      await JobCheckpoint.delete(await _checkpointDir(), job.id);
    } catch (_) {}
    ref.read(videoJobsProvider.notifier).deleteJob(job);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(connectionProvider, (prev, next) {
      final wasConnected = prev?.value == ConnectionStatus.connected;
      final nowConnected = next.value == ConnectionStatus.connected;
      if (prev != null && !wasConnected && nowConnected) {
        ref.invalidate(languagesProvider);
        // Connection is back: auto-resume jobs paused by the drop.
        _autoResumeNetworkPaused();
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
          IconButton(
            onPressed: _openSubtitleSettings,
            icon: const Icon(Icons.subtitles_outlined, size: 22),
            tooltip: 'إعدادات الترجمة (الشكل والمزدوجة)',
            color: AppColors.textSecondary,
          ),
          IconButton(
            onPressed: _openGlossary,
            icon: const Icon(Icons.menu_book_outlined, size: 22),
            tooltip: 'قاموس المصطلحات',
            color: AppColors.textSecondary,
          ),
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
                ButtonSegment(value: 'balanced', label: Text('متوازن')),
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
            if (_quality == 'balanced')
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  'متوازن: دقة أعلى من السريع وأسرع وأبرد من الاحترافي. النموذج الوسط (~466 م.ب) يُنزَّل مرة واحدة عند أول استخدام إن لم يكن موجوداً.',
                  style: AppTextStyles.bodySmall.copyWith(
                    color: AppColors.textSecondary,
                  ),
                ),
              ),
            // Item 3: extra target languages — translated from the same
            // transcription, so they cost translation time only.
            const SizedBox(height: AppSpacing.s2),
            Text(
              'لغات ترجمة إضافية (من نفس التفريغ)',
              style: AppTextStyles.label.copyWith(
                color: AppTextStyles.label.color ?? AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 2,
              children: [
                for (final entry in langs.entries)
                  if (entry.key != 'auto' && entry.key != _targetLang)
                    FilterChip(
                      label: Text(entry.value),
                      selected: _extraLangs.contains(entry.key),
                      onSelected: (on) => setState(
                        () => on
                            ? _extraLangs.add(entry.key)
                            : _extraLangs.remove(entry.key),
                      ),
                    ),
              ],
            ),
            if (_extraLangs.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  'ستُترجم إلى ${_extraLangs.length} ${_extraLangs.length == 1 ? 'لغة إضافية' : 'لغات إضافية'} إضافة إلى ${langs[_targetLang] ?? _targetLang} — المعاينة والتصدير متاحان لكل لغة.',
                  style: AppTextStyles.bodySmall.copyWith(
                    color: AppColors.textSecondary,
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
          if (jobsState.queuedCount > 0)
            Text(
              'في الانتظار: ${jobsState.queuedCount}',
              style: AppTextStyles.caption.copyWith(color: AppColors.primary),
            ),
          if (jobsState.queuedCount > 0 && jobsState.activeCount > 0)
            const SizedBox(width: 8),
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
            if (job.isActive && !job.isQueued) {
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
            onPause: _pauseJob,
            onResume: _resumeJob,
            onRetry: _resumeJob,
            onEditSubtitles: _editableJobIds.contains(jobsState.jobs[i].id)
                ? _openSubtitleEditor
                : null,
            onPreview: _editableJobIds.contains(jobsState.jobs[i].id)
                ? _openSubtitlePreview
                : null,
            onVideoOcr: _editableJobIds.contains(jobsState.jobs[i].id)
                ? _openVideoOcr
                : null,
            onMoveEarlier: (job) => _moveQueued(job, earlier: true),
            onMoveLater: (job) => _moveQueued(job, earlier: false),
            queuePosition: jobsState.queuePosition(jobsState.jobs[i].id),
            queueLength: jobsState.queueOrder.length,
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
    // The add button is NEVER disabled while a job is running: picked
    // videos join the waiting queue instead. The live stage + percentage
    // of the running job is shown on the button itself, so progress is
    // visible from the moment a video is picked.
    final active = jobsState.jobs
        .where((j) => j.isActive && !j.isQueued)
        .toList();
    final current = active.isNotEmpty ? active.first : null;
    final queued = jobsState.queuedCount;
    final label = current != null
        ? '${current.stageMessage} ${current.progress}%'
        : (queued > 0 ? 'إضافة فيديو ($queued في الانتظار)' : 'إضافة فيديو');
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: ElevatedButton.icon(
        onPressed: _pickAndUpload,
        style: ElevatedButton.styleFrom(
          backgroundColor: AppColors.primary,
          minimumSize: const Size.fromHeight(44),
        ),
        icon: current != null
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
