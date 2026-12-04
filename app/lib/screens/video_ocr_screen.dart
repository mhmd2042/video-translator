// Video OCR (Item 6): read burned-in on-screen text (captions, titles,
// lower-thirds) with the server's Tesseract, then merge the chosen lines
// into the job's subtitles and translate them.
//
// The OCR text is in the video's own language, so the merged lines are
// translated with the same translate-batch call as the rest of the job.
// OCR is approximate (small or stylised text misreads) — merged lines can
// be fixed afterwards in the subtitle editor like any other line.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/providers.dart';
import '../services/api_service.dart';
import '../services/job_checkpoint.dart';
import '../services/local_transcriber.dart';
import '../services/subtitle_format.dart';
import '../services/subtitle_settings.dart';
import '../theme.dart';

/// App language code -> tesseract code. Only languages whose traineddata
/// the S8 actually has are listed; anything else falls back to English.
const _tessLangs = <String, String>{
  'ar': 'ara',
  'en': 'eng',
  'fr': 'fra',
  'de': 'deu',
  'es': 'spa',
  'pt': 'por',
  'it': 'ita',
  'ru': 'rus',
  'hi': 'hin',
  'tr': 'tur',
  'ja': 'jpn',
  'ko': 'kor',
  'zh': 'chi_sim',
};

class VideoOcrScreen extends ConsumerStatefulWidget {
  const VideoOcrScreen({
    super.key,
    required this.checkpoint,
    required this.checkpointDir,
  });

  final JobCheckpoint checkpoint;
  final Directory checkpointDir;

  @override
  ConsumerState<VideoOcrScreen> createState() => _VideoOcrScreenState();
}

class _VideoOcrScreenState extends ConsumerState<VideoOcrScreen> {
  bool _running = false;
  bool _merging = false;
  List<OcrLine> _lines = [];
  final Set<int> _selected = {};
  String? _error;
  double _intervalSec = 3;

  String get _ocrLangs {
    final src = widget.checkpoint.detectedLang.isNotEmpty
        ? widget.checkpoint.detectedLang
        : widget.checkpoint.sourceLang;
    final tess = _tessLangs[src] ?? 'eng';
    return tess == 'eng' ? 'eng' : '$tess+eng';
  }

  String _fmtTime(int ms) {
    final m = (ms ~/ 60000).toString().padLeft(2, '0');
    final s = ((ms ~/ 1000) % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  void _showSnack(String message, {int seconds = 4}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: Duration(seconds: seconds)),
    );
  }

  Future<void> _runOcr() async {
    final file = File(widget.checkpoint.filePath);
    if (!file.existsSync()) {
      setState(() => _error = 'الملف الأصلي غير موجود على الجهاز');
      return;
    }
    setState(() {
      _running = true;
      _error = null;
      _lines = [];
      _selected.clear();
    });
    try {
      final api = ref.read(apiServiceProvider);
      final lines = await api.videoOcr(
        video: file,
        langs: _ocrLangs,
        intervalSec: _intervalSec,
      );
      if (!mounted) return;
      setState(() {
        _lines = lines;
        _selected.addAll([for (var i = 0; i < lines.length; i++) i]);
      });
      if (lines.isEmpty) {
        _showSnack('لم يُعثر على نصوص ظاهرة في الفيديو بهذا الفاصل الزمني');
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = 'فشلت قراءة النصوص: $e');
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  /// Merge the selected OCR lines into the checkpoint as new segments,
  /// translate just those lines, rebuild the SRT and save.
  Future<void> _mergeSelected() async {
    if (_selected.isEmpty || _merging) return;
    setState(() => _merging = true);
    try {
      final cp = widget.checkpoint;
      final chosen = [
        for (var i = 0; i < _lines.length; i++)
          if (_selected.contains(i)) _lines[i],
      ];
      var nextId = 0;
      for (final m in cp.segments) {
        final id = (m['id'] as num?)?.toInt() ?? 0;
        if (id > nextId) nextId = id;
      }
      final newSegs = <LocalSegment>[];
      for (final line in chosen) {
        nextId++;
        final seg = LocalSegment(
          index: nextId,
          startMs: line.startMs,
          endMs: line.endMs,
          text: line.text,
        );
        newSegs.add(seg);
        cp.segments.add(seg.toJson());
      }
      cp.segments.sort(
        (a, b) =>
            ((a['start_ms'] as num?)?.toInt() ?? 0).compareTo(
              (b['start_ms'] as num?)?.toInt() ?? 0,
            ),
      );
      // Translate only the new lines (the rest is already translated).
      final srcLang = cp.detectedLang.isNotEmpty
          ? cp.detectedLang
          : cp.sourceLang;
      final api = ref.read(apiServiceProvider);
      final map = await api.translateBatch(
        segments: [for (final s in newSegs) s.toJson()],
        sourceLang: srcLang,
        targetLang: cp.targetLang,
      );
      for (final e in map.entries) {
        cp.translations[e.key.toString()] = e.value;
      }
      // Rebuild the SRT from the merged lines (same rules as the pipeline:
      // timing shift + speaker-label setting).
      final dual = await SubtitleSettingsStore.loadDual();
      final shiftMs = await SubtitleSettingsStore.loadShiftMs();
      final showSpeakers = await SubtitleSettingsStore.loadShowSpeakers();
      final lines = shiftLines(
        linesFromCheckpoint(cp.segments, cp.translations),
        shiftMs,
      );
      cp.srt = buildSrt(
        lines,
        mode: dual ? SubtitleMode.dual : SubtitleMode.translated,
        showSpeakers: showSpeakers,
      );
      await cp.save(widget.checkpointDir);
      if (!mounted) return;
      Navigator.pop(context, cp);
    } catch (e) {
      if (!mounted) return;
      _showSnack('تعذرت إضافة الأسطر: $e');
    } finally {
      if (mounted) setState(() => _merging = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('نصوص الشاشة (OCR)')),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Text(
                'يقرأ الخادم النصوص المحروقة داخل الفيديو (عناوين، شريط أخبار، أسماء) باستخدام Tesseract، ثم تُضاف الأسطر التي تختارها إلى الترجمة وتُترجم. القراءة تقريبية — صحّح أي سطر من محرر الترجمة بعد إضافته. قد تستغرق عدة دقائق على الهاتف الخادم.',
                style: AppTextStyles.bodySmall.copyWith(
                  color: AppColors.textSecondary,
                ),
              ),
            ),
            if (_lines.isEmpty) _buildStartPanel() else _buildResults(),
          ],
        ),
      ),
    );
  }

  Widget _buildStartPanel() {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('الفاصل بين الإطارات', style: AppTextStyles.label),
          const SizedBox(height: 4),
          SegmentedButton<double>(
            segments: const [
              ButtonSegment(value: 2, label: Text('كل ثانيتين')),
              ButtonSegment(value: 3, label: Text('كل 3 ثوانٍ')),
              ButtonSegment(value: 5, label: Text('كل 5 ثوانٍ')),
            ],
            selected: {_intervalSec},
            onSelectionChanged: (s) =>
                setState(() => _intervalSec = s.first),
          ),
          const SizedBox(height: 4),
          Text(
            'فاصل أقصر يلتقط نصوصاً عابرة أكثر لكنه أبطأ. اللغات: $_ocrLangs.',
            style: AppTextStyles.bodySmall.copyWith(
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(height: 16),
          if (_running)
            const Row(
              children: [
                SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                SizedBox(width: 12),
                Expanded(
                  child: Text('جارٍ قراءة النصوص من الفيديو...'),
                ),
              ],
            )
          else
            FilledButton.icon(
              onPressed: _runOcr,
              icon: const Icon(Icons.text_fields),
              label: const Text('تشغيل قراءة النصوص'),
            ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(_error!, style: const TextStyle(color: AppColors.danger)),
          ],
        ],
      ),
    );
  }

  Widget _buildResults() {
    return Expanded(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Text(
                  '${_lines.length} سطراً — ${_selected.length} محدداً',
                  style: AppTextStyles.subtitle,
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => setState(
                    () => _selected.length == _lines.length
                        ? _selected.clear()
                        : _selected.addAll(
                            [for (var i = 0; i < _lines.length; i++) i],
                          ),
                  ),
                  child: Text(
                    _selected.length == _lines.length
                        ? 'إلغاء تحديد الكل'
                        : 'تحديد الكل',
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              itemCount: _lines.length,
              itemBuilder: (context, i) {
                final line = _lines[i];
                final checked = _selected.contains(i);
                return Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: CheckboxListTile(
                    value: checked,
                    onChanged: (v) => setState(
                      () => v == true
                          ? _selected.add(i)
                          : _selected.remove(i),
                    ),
                    title: Text(line.text, textDirection: TextDirection.ltr),
                    subtitle: Text(
                      '${_fmtTime(line.startMs)} ← ${_fmtTime(line.endMs)}',
                      textDirection: TextDirection.ltr,
                    ),
                    controlAffinity: ListTileControlAffinity.leading,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 8,
                    ),
                  ),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _selected.isEmpty || _merging
                    ? null
                    : _mergeSelected,
                icon: _merging
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.add),
                label: Text(
                  'إضافة المحدد (${_selected.length}) إلى الترجمة وترجمتها',
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
