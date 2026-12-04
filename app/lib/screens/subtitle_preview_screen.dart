// Preview before burn + subtitle-file export.
//
// Plays the original video inside the app with the subtitles overlaid
// exactly as they will appear (same text, same style settings), so the
// user can check timing and wording before burning. The subtitle file
// itself (SRT / VTT / TXT, original-only / translated-only / bilingual)
// can also be saved to Downloads/VideoTranslator without burning.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

import '../services/job_checkpoint.dart';
import '../services/subtitle_format.dart';
import '../services/subtitle_style.dart';
import '../theme.dart';

class SubtitlePreviewScreen extends StatefulWidget {
  const SubtitlePreviewScreen({
    super.key,
    required this.checkpoint,
    required this.style,
    required this.dual,
    this.shiftMs = 0,
    this.showSpeakers = true,
  });

  final JobCheckpoint checkpoint;
  final SubtitleStyle style;

  /// Default dual-language mode (from settings).
  final bool dual;

  /// Item 4: global timing shift (ms) applied to the previewed/exported
  /// lines so the preview matches the burn.
  final int shiftMs;

  /// Item 5: whether the `[1]` speaker prefix is exported and the
  /// speaker tag is shown over the preview.
  final bool showSpeakers;

  @override
  State<SubtitlePreviewScreen> createState() => _SubtitlePreviewScreenState();
}

class _SubtitlePreviewScreenState extends State<SubtitlePreviewScreen> {
  static const _mediaChannel = MethodChannel(
    'com.videotrans.video_translator/media',
  );

  late List<SubtitleLine> _lines;
  late SubtitleMode _mode;

  /// Item 3: language shown in the preview/export. Defaults to the primary
  /// target language; extra languages come from translationsByLang.
  late String _previewLang;

  List<String> get _availableLangs => [
    widget.checkpoint.targetLang,
    ...widget.checkpoint.translationsByLang.keys,
  ];

  void _rebuildLines() {
    final translations = _previewLang == widget.checkpoint.targetLang
        ? widget.checkpoint.translations
        : (widget.checkpoint.translationsByLang[_previewLang] ??
              <String, String>{});
    _lines = shiftLines(
      linesFromCheckpoint(
        widget.checkpoint.segments,
        translations,
      ),
      widget.shiftMs,
    );
    _activeLine = null;
  }

  VideoPlayerController? _controller;
  bool _videoMissing = false;
  bool _initializing = true;
  bool _exporting = false;

  int _positionMs = 0;
  SubtitleLine? _activeLine;
  Timer? _positionTimer;

  @override
  void initState() {
    super.initState();
    _previewLang = widget.checkpoint.targetLang;
    _lines = shiftLines(
      linesFromCheckpoint(
        widget.checkpoint.segments,
        widget.checkpoint.translations,
      ),
      widget.shiftMs,
    );
    _mode = widget.dual ? SubtitleMode.dual : SubtitleMode.translated;
    _initVideo();
  }

  Future<void> _initVideo() async {
    final file = File(widget.checkpoint.filePath);
    if (!file.existsSync()) {
      setState(() {
        _videoMissing = true;
        _initializing = false;
      });
      return;
    }
    final controller = VideoPlayerController.file(file);
    _controller = controller;
    controller.addListener(_onVideoUpdate);
    try {
      await controller.initialize();
      _positionTimer = Timer.periodic(
        const Duration(milliseconds: 300),
        (_) {
          if (!mounted) return;
          setState(
            () => _positionMs = controller.value.position.inMilliseconds,
          );
        },
      );
    } catch (_) {
      // Video cannot be played (corrupt/unsupported): export still works.
      _videoMissing = true;
    }
    if (mounted) setState(() => _initializing = false);
  }

  void _onVideoUpdate() {
    final c = _controller;
    if (c == null || !mounted) return;
    final pos = c.value.position.inMilliseconds;
    final line = activeLineAt(_lines, pos);
    if (line != _activeLine) {
      setState(() => _activeLine = line);
    }
  }

  @override
  void dispose() {
    _positionTimer?.cancel();
    _controller?.removeListener(_onVideoUpdate);
    _controller?.dispose();
    super.dispose();
  }

  void _showSnack(String message, {int seconds = 4}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: Duration(seconds: seconds)),
    );
  }

  String get _baseName {
    final name = widget.checkpoint.filename;
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  String _exportFileName(SubtitleExportFormat format) {
    final suffix = switch (_mode) {
      SubtitleMode.translated => 'translated',
      SubtitleMode.original => 'original',
      SubtitleMode.dual => 'dual',
    };
    return '${_baseName}_${_previewLang}_$suffix.${format.extension}';
  }

  Future<void> _export(SubtitleExportFormat format) async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final content = buildExport(
        _lines,
        format,
        mode: _mode,
        showSpeakers: widget.showSpeakers,
      );
      if (content.trim().isEmpty) {
        _showSnack('لا توجد ترجمة لتصديرها');
        return;
      }
      final fileName = _exportFileName(format);
      final dir = await getApplicationDocumentsDirectory();
      final temp = File('${dir.path}/$fileName');
      await temp.writeAsString(content);
      String savedPath;
      try {
        savedPath =
            await _mediaChannel.invokeMethod<String>('saveFile', {
              'path': temp.path,
              'displayName': fileName,
              'mime': format.mime,
            }) ??
            temp.path;
      } on PlatformException {
        savedPath = temp.path;
      }
      _showSnack('تم حفظ ملف الترجمة في: $savedPath');
    } catch (e) {
      _showSnack('تعذر تصدير الملف: $e');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Scaffold(
      appBar: AppBar(title: const Text('معاينة قبل الحرق')),
      body: SafeArea(
        child: Column(
          children: [
            _buildVideoArea(controller),
            _buildControls(controller),
            const Divider(height: 1),
            Expanded(child: _buildExportSection()),
          ],
        ),
      ),
    );
  }

  Widget _buildVideoArea(VideoPlayerController? controller) {
    if (_initializing) {
      return const AspectRatio(
        aspectRatio: 16 / 9,
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_videoMissing || controller == null || !controller.value.isInitialized) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(24),
        color: Colors.black,
        child: const Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.video_file_outlined, size: 40, color: Colors.white54),
            SizedBox(height: 8),
            Text(
              'تعذر تشغيل الفيديو الأصلي (الملف غير موجود أو غير مدعوم) — ما زال بإمكانك تصدير ملف الترجمة من الأسفل.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white70, fontSize: 13),
            ),
          ],
        ),
      );
    }
    final size = controller.value.size;
    final aspect = size.width > 0 && size.height > 0
        ? size.width / size.height
        : 16 / 9;
    return AspectRatio(
      aspectRatio: aspect,
      child: Stack(
        alignment: Alignment.center,
        children: [
          VideoPlayer(controller),
          if (_activeLine != null)
            Positioned(
              left: 12,
              right: 12,
              bottom: widget.style.position == 'top' ? null : 12,
              top: widget.style.position == 'top' ? 12 : null,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Item 5: speaker tag over the subtitle.
                  if (widget.showSpeakers && _activeLine!.speaker != null)
                    Container(
                      margin: const EdgeInsets.only(bottom: 4),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.65),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        speakerDisplayName(_activeLine!.speaker!),
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  _buildSubtitleOverlay(_activeLine!),
                ],
              ),
            ),
          if (!controller.value.isPlaying)
            const Icon(Icons.play_circle_filled, size: 56, color: Colors.white70),
        ],
      ),
    );
  }

  Widget _buildSubtitleOverlay(SubtitleLine line) {
    final style = widget.style;
    final text = line.displayText(
      dual: _mode == SubtitleMode.dual,
      useTranslated: _mode != SubtitleMode.original,
    );
    final shadows = <Shadow>[];
    if (style.outline > 0) {
      final o = style.outline.toDouble();
      for (final dx in [-o, 0.0, o]) {
        for (final dy in [-o, 0.0, o]) {
          if (dx == 0 && dy == 0) continue;
          shadows.add(
            Shadow(offset: Offset(dx, dy), blurRadius: 0, color: Colors.black),
          );
        }
      }
    }
    final textWidget = Text(
      text,
      textAlign: TextAlign.center,
      style: TextStyle(
        color: Color(style.flutterColorValue),
        fontSize: style.fontSize.toDouble(),
        fontWeight: style.bold ? FontWeight.w700 : FontWeight.w400,
        shadows: shadows,
      ),
    );
    if (style.background == 'none') return textWidget;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      color: style.background == 'box'
          ? Colors.black
          : Colors.black.withValues(alpha: 0.55),
      child: textWidget,
    );
  }

  Widget _buildControls(VideoPlayerController? controller) {
    final duration = controller?.value.duration.inMilliseconds ?? 0;
    final position = _positionMs.clamp(0, duration);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Column(
        children: [
          Row(
            children: [
              IconButton(
                onPressed: controller == null
                    ? null
                    : () {
                        if (controller.value.isPlaying) {
                          controller.pause();
                        } else {
                          controller.play();
                        }
                        setState(() {});
                      },
                icon: Icon(
                  controller?.value.isPlaying == true
                      ? Icons.pause
                      : Icons.play_arrow,
                ),
                tooltip: 'تشغيل / إيقاف',
              ),
              Expanded(
                child: Slider(
                  value: duration > 0 ? position.toDouble() : 0,
                  max: duration > 0 ? duration.toDouble() : 1,
                  onChanged: controller == null
                      ? null
                      : (v) {
                          controller.seekTo(
                            Duration(milliseconds: v.toInt()),
                          );
                          setState(
                            () => _positionMs = v.toInt(),
                          );
                        },
                ),
              ),
              Text(
                '${_fmtTime(position)} / ${_fmtTime(duration)}',
                style: AppTextStyles.caption.copyWith(
                  color: AppColors.textSecondary,
                ),
              ),
            ],
          ),
          SegmentedButton<SubtitleMode>(
            segments: const [
              ButtonSegment(
                value: SubtitleMode.translated,
                label: Text('المترجمة'),
              ),
              ButtonSegment(
                value: SubtitleMode.original,
                label: Text('الأصلية'),
              ),
              ButtonSegment(
                value: SubtitleMode.dual,
                label: Text('ثنائية'),
              ),
            ],
            selected: {_mode},
            onSelectionChanged: (s) => setState(() => _mode = s.first),
            style: ButtonStyle(
              visualDensity: VisualDensity.compact,
              foregroundColor: const WidgetStatePropertyAll(
                AppColors.textPrimary,
              ),
            ),
          ),
          // Item 3: switch the previewed/exported language when this job
          // was translated into several languages.
          if (_availableLangs.length > 1) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                const Text('لغة العرض: '),
                const SizedBox(width: 8),
                Expanded(
                  child: DropdownButton<String>(
                    value: _previewLang,
                    isExpanded: true,
                    items: [
                      for (final lang in _availableLangs)
                        DropdownMenuItem(
                          value: lang,
                          child: Text(
                            lang == widget.checkpoint.targetLang
                                ? '$lang (الأساسية)'
                                : lang,
                          ),
                        ),
                    ],
                    onChanged: (v) {
                      if (v == null) return;
                      setState(() {
                        _previewLang = v;
                        _rebuildLines();
                      });
                    },
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildExportSection() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      children: [
        Text('تصدير ملف الترجمة وحده (بدون حرق)', style: AppTextStyles.subtitle),
        const SizedBox(height: 4),
        Text(
          'يُحفظ الملف في مجلد التنزيلات (Downloads/VideoTranslator) بصيغة ${_mode == SubtitleMode.dual ? 'ثنائية اللغة' : _mode == SubtitleMode.original ? 'الأصل فقط' : 'المترجمة فقط'} — بدّل العرض أعلاه لتغيير محتوى الملف.',
          style: AppTextStyles.bodySmall.copyWith(
            color: AppColors.textSecondary,
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            for (final format in SubtitleExportFormat.values) ...[
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _exporting ? null : () => _export(format),
                  icon: const Icon(Icons.file_download, size: 18),
                  label: Text(format.label),
                ),
              ),
              if (format != SubtitleExportFormat.values.last)
                const SizedBox(width: 8),
            ],
          ],
        ),
        const SizedBox(height: 12),
        Text(
          'عدد المقاطع: ${_lines.length}',
          style: AppTextStyles.caption.copyWith(
            color: AppColors.textSecondary,
          ),
        ),
      ],
    );
  }

  String _fmtTime(int ms) {
    final m = (ms ~/ 60000).toString().padLeft(2, '0');
    final s = ((ms ~/ 1000) % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }
}
