// In-app subtitle editor: the translated segments of one job as a list.
// Edit any line's text or timings, split a line, merge two lines, delete
// a line, search the text, undo/redo. Saving writes the edits back into
// the job's checkpoint (segments + translations + rebuilt SRT) and saves
// it to disk, so the edits really reach the SRT file and the burn step —
// the checkpoint is the single source of truth for both.
import 'dart:io';

import 'package:flutter/material.dart';

import '../services/job_checkpoint.dart';
import '../services/subtitle_format.dart';
import '../theme.dart';

class SubtitleEditorScreen extends StatefulWidget {
  const SubtitleEditorScreen({
    super.key,
    required this.checkpoint,
    required this.checkpointDir,
    required this.dual,
    required this.alreadyBurned,
    this.showSpeakers = true,
  });

  final JobCheckpoint checkpoint;
  final Directory checkpointDir;

  /// Current dual-language setting: the rebuilt SRT follows it.
  final bool dual;

  /// Item 5: whether the rebuilt SRT keeps the `[1]` speaker prefix.
  final bool showSpeakers;

  /// The video was already burned: edits still save to the subtitle file
  /// and can be exported, but the burned video itself will not change.
  final bool alreadyBurned;

  @override
  State<SubtitleEditorScreen> createState() => _SubtitleEditorScreenState();
}

class _RowControllers {
  final TextEditingController original = TextEditingController();
  final TextEditingController translated = TextEditingController();
  final TextEditingController start = TextEditingController();
  final TextEditingController end = TextEditingController();
  final FocusNode originalFocus = FocusNode();
  final FocusNode translatedFocus = FocusNode();

  void dispose() {
    original.dispose();
    translated.dispose();
    start.dispose();
    end.dispose();
    originalFocus.dispose();
    translatedFocus.dispose();
  }
}

class _SubtitleEditorScreenState extends State<SubtitleEditorScreen> {
  late final SubtitleEditor _editor;
  final _searchController = TextEditingController();
  String _query = '';
  bool _saving = false;
  bool _dirty = false;

  /// True once a pop is intentional (after save, or after the user
  /// confirmed discarding). Without this, PopScope would also block the
  /// save button's own Navigator.pop.
  bool _allowPop = false;

  /// Stable row ids, parallel to [_editor.lines]. A structural change
  /// (split/merge/delete/undo/redo) rebuilds them, which recreates the
  /// controllers from the model text; plain typing only updates the
  /// model (no setState, so the cursor never jumps).
  List<int> _uids = [];
  int _nextUid = 1;
  final Map<int, _RowControllers> _controllers = {};

  @override
  void initState() {
    super.initState();
    _editor = SubtitleEditor(
      linesFromCheckpoint(
        widget.checkpoint.segments,
        widget.checkpoint.translations,
      ),
    );
    _rebuildUids();
  }

  @override
  void dispose() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    _searchController.dispose();
    super.dispose();
  }

  void _rebuildUids() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    _controllers.clear();
    _uids = [for (var i = 0; i < _editor.lines.length; i++) _nextUid++];
  }

  _RowControllers _rowControllers(int pos) {
    final uid = _uids[pos];
    final line = _editor.lines[pos];
    final existing = _controllers[uid];
    if (existing != null) return existing;
    final c = _RowControllers();
    c.original.text = line.original;
    c.translated.text = line.translated;
    c.start.text = formatSrtTime(line.startMs);
    c.end.text = formatSrtTime(line.endMs);
    // One undo step per typing session: snapshot when the field gains
    // focus; keystrokes then update the model without new snapshots.
    c.originalFocus.addListener(() {
      if (c.originalFocus.hasFocus) _editor.snapshot();
    });
    c.translatedFocus.addListener(() {
      if (c.translatedFocus.hasFocus) _editor.snapshot();
    });
    _controllers[uid] = c;
    return c;
  }

  /// Positions to show (all lines, or only search matches).
  List<int> get _visiblePositions {
    if (_query.trim().isEmpty) {
      return [for (var i = 0; i < _editor.lines.length; i++) i];
    }
    return _editor.search(_query);
  }

  void _afterStructuralChange() {
    _rebuildUids();
    setState(() => _dirty = true);
  }

  void _markDirty() {
    if (!_dirty) setState(() => _dirty = true);
  }

  void _refresh() => setState(() => _dirty = true);

  /// Item 5: bulk speaker actions (undoable, via the editor model).
  Future<void> _confirmBulkSpeaker(
    String title,
    String body,
    bool Function() run,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('تأكيد'),
          ),
        ],
      ),
    );
    if (ok == true && run()) _refresh();
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 3)),
    );
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final lines = _editor.lines;
      final data = linesToCheckpoint(lines);
      final cp = widget.checkpoint;
      cp.segments = data.segments;
      cp.translations = data.translations;
      // Rebuild the SRT from the edited lines when a translation exists;
      // otherwise leave it null so the pipeline builds it after the
      // translation stage runs.
      cp.srt = data.translations.isNotEmpty
          ? buildSrt(
              lines,
              mode: widget.dual
                  ? SubtitleMode.dual
                  : SubtitleMode.translated,
              showSpeakers: widget.showSpeakers,
            )
          : null;
      await cp.save(widget.checkpointDir);
      if (!mounted) return;
      setState(() => _allowPop = true);
      Navigator.pop(context, cp);
    } catch (e) {
      _showSnack('تعذر حفظ التعديلات: $e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<bool> _confirmDiscard() async {
    if (!_dirty) return true;
    final discard = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text('تجاهل التعديلات؟'),
        content: const Text('لديك تعديلات غير محفوظة على الترجمة.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('متابعة التحرير'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text(
              'تجاهل',
              style: TextStyle(color: AppColors.danger),
            ),
          ),
        ],
      ),
    );
    return discard ?? false;
  }

  @override
  Widget build(BuildContext context) {
    final visible = _visiblePositions;
    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _confirmDiscard()) {
          if (context.mounted) {
            setState(() => _allowPop = true);
            Navigator.pop(context);
          }
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('تحرير الترجمة'),
          actions: [
            IconButton(
              onPressed: _editor.canUndo
                  ? () {
                      _editor.undo();
                      _afterStructuralChange();
                    }
                  : null,
              icon: const Icon(Icons.undo),
              tooltip: 'تراجع',
            ),
            IconButton(
              onPressed: _editor.canRedo
                  ? () {
                      _editor.redo();
                      _afterStructuralChange();
                    }
                  : null,
              icon: const Icon(Icons.redo),
              tooltip: 'إعادة',
            ),
            // Item 5: bulk speaker fixes.
            PopupMenuButton<String>(
              icon: const Icon(Icons.record_voice_over),
              tooltip: 'تسميات المتحدثين',
              onSelected: (v) {
                if (v == 'swap') {
                  if (_editor.swapSpeakers()) {
                    _refresh();
                    _showSnack('تم تبديل المتحدثين 1 و2');
                  } else {
                    _showSnack('لا توجد تسميات للتبديل');
                  }
                } else if (v == 'clear') {
                  _confirmBulkSpeaker(
                    'مسح كل تسميات المتحدثين؟',
                    'ستُزال تسميات [1] و[2] من كل الأسطر (النصوص نفسها لا تتغير).',
                    _editor.clearSpeakers,
                  );
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(
                  value: 'swap',
                  child: Text('تبديل المتحدثين 1 ↔ 2'),
                ),
                PopupMenuItem(
                  value: 'clear',
                  child: Text('مسح كل التسميات'),
                ),
              ],
            ),
            IconButton(
              onPressed: _saving ? null : _save,
              icon: _saving
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.check),
              tooltip: 'حفظ',
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              if (widget.alreadyBurned)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: AppRadius.rMd,
                    border: Border.all(color: AppColors.warning),
                  ),
                  child: const Text(
                    'هذا الفيديو اكتمل حرقه — التعديلات تُحفظ في ملف الترجمة ويمكن تصديرها، لكن الفيديو المحروق لن يتغير.',
                    style: TextStyle(color: AppColors.warning, fontSize: 13),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                child: TextField(
                  controller: _searchController,
                  decoration: InputDecoration(
                    hintText: 'بحث في نص الترجمة...',
                    prefixIcon: const Icon(Icons.search, size: 20),
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            onPressed: () {
                              _searchController.clear();
                              setState(() => _query = '');
                            },
                            icon: const Icon(Icons.clear, size: 20),
                          ),
                  ),
                  onChanged: (v) => setState(() => _query = v),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: [
                    Text(
                      '${_editor.lines.length} سطر',
                      style: AppTextStyles.caption.copyWith(
                        color: AppColors.textSecondary,
                      ),
                    ),
                    if (_query.trim().isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Text(
                        'النتائج: ${visible.length}',
                        style: AppTextStyles.caption.copyWith(
                          color: AppColors.primary,
                        ),
                      ),
                    ],
                    const Spacer(),
                    Text(
                      _dirty ? 'تعديلات غير محفوظة' : 'محفوظ',
                      style: AppTextStyles.caption.copyWith(
                        color: _dirty
                            ? AppColors.warning
                            : AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              Expanded(
                child: visible.isEmpty
                    ? Center(
                        child: Text(
                          _editor.lines.isEmpty
                              ? 'لا توجد مقاطع بعد'
                              : 'لا نتائج مطابقة للبحث',
                          style: AppTextStyles.body.copyWith(
                            color: AppColors.textSecondary,
                          ),
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                        itemCount: visible.length,
                        itemBuilder: (context, i) =>
                            _buildLineCard(visible[i]),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLineCard(int pos) {
    final line = _editor.lines[pos];
    final c = _rowControllers(pos);
    final isTranslated = line.translated.isNotEmpty;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  radius: 13,
                  backgroundColor: AppColors.surfaceLight,
                  child: Text(
                    '${line.index}',
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Row(
                    children: [
                      Expanded(
                        child: _timeField(
                          controller: c.start,
                          label: 'البداية',
                          onSubmit: (v) {
                            final ms = parseTimeToMs(v);
                            if (ms == null) {
                              _showSnack('صيغة وقت غير صحيحة (مثال: 00:01:23,450)');
                              c.start.text = formatSrtTime(line.startMs);
                              return;
                            }
                            if (!_editor.editTiming(pos, startMs: ms)) {
                              _showSnack('وقت بداية غير صالح');
                              c.start.text = formatSrtTime(line.startMs);
                            } else {
                              // Refresh from the model: the edit may have
                              // been clamped to a neighbour's boundary.
                              c.start.text = formatSrtTime(
                                _editor.lines[pos].startMs,
                              );
                              c.end.text = formatSrtTime(
                                _editor.lines[pos].endMs,
                              );
                              _markDirty();
                            }
                          },
                        ),
                      ),
                      const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 4),
                        child: Text('←', style: TextStyle(fontSize: 12)),
                      ),
                      Expanded(
                        child: _timeField(
                          controller: c.end,
                          label: 'النهاية',
                          onSubmit: (v) {
                            final ms = parseTimeToMs(v);
                            if (ms == null) {
                              _showSnack('صيغة وقت غير صحيحة (مثال: 00:01:25,000)');
                              c.end.text = formatSrtTime(line.endMs);
                              return;
                            }
                            if (!_editor.editTiming(pos, endMs: ms)) {
                              _showSnack('وقت نهاية غير صالح');
                              c.end.text = formatSrtTime(line.endMs);
                            } else {
                              // Refresh from the model: the edit may have
                              // been clamped to a neighbour's boundary.
                              c.start.text = formatSrtTime(
                                _editor.lines[pos].startMs,
                              );
                              c.end.text = formatSrtTime(
                                _editor.lines[pos].endMs,
                              );
                              _markDirty();
                            }
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              controller: c.original,
              focusNode: c.originalFocus,
              maxLines: null,
              textDirection: TextDirection.ltr,
              decoration: const InputDecoration(
                labelText: 'النص الأصلي',
                isDense: true,
              ),
              onChanged: (v) =>
                  _editor.editText(pos, original: v, recordUndo: false),
              onEditingComplete: _markDirty,
            ),
            const SizedBox(height: 8),
            TextField(
              controller: c.translated,
              focusNode: c.translatedFocus,
              maxLines: null,
              decoration: InputDecoration(
                labelText: isTranslated ? 'الترجمة' : 'الترجمة (فارغة — لم تُترجم بعد)',
                isDense: true,
              ),
              onChanged: (v) =>
                  _editor.editText(pos, translated: v, recordUndo: false),
              onEditingComplete: _markDirty,
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                // Item 5: per-line speaker tag (manual fix for the
                // gap-based auto-guess) + apply-to-following.
                DropdownButton<String?>(
                  value: line.speaker,
                  isDense: true,
                  underline: const SizedBox.shrink(),
                  style: const TextStyle(fontSize: 12),
                  items: const [
                    DropdownMenuItem(
                      value: null,
                      child: Text('بلا متحدث'),
                    ),
                    DropdownMenuItem(value: '1', child: Text('متحدث 1')),
                    DropdownMenuItem(value: '2', child: Text('متحدث 2')),
                    DropdownMenuItem(value: '3', child: Text('متحدث 3')),
                  ],
                  onChanged: (v) {
                    if (_editor.setSpeaker(pos, v)) _refresh();
                  },
                ),
                IconButton(
                  onPressed: () {
                    if (_editor.setSpeakerFrom(pos, line.speaker)) {
                      _refresh();
                      _showSnack(
                        line.speaker == null
                            ? 'تمت إزالة المتحدث من هذا السطر وكل ما بعده'
                            : 'تم تطبيق ${speakerDisplayName(line.speaker!)} على هذا السطر وكل ما بعده',
                      );
                    }
                  },
                  icon: const Icon(Icons.arrow_downward, size: 16),
                  tooltip: 'تطبيق هذا المتحدث على كل الأسطر اللاحقة',
                  visualDensity: VisualDensity.compact,
                ),
                const Spacer(),
                _miniAction(
                  icon: Icons.call_split,
                  label: 'تقسيم',
                  onTap: () {
                    if (_editor.split(pos)) {
                      _afterStructuralChange();
                    } else {
                      _showSnack('لا يمكن تقسيم هذا السطر (قصير جداً)');
                    }
                  },
                ),
                const SizedBox(width: 8),
                _miniAction(
                  icon: Icons.merge_type,
                  label: 'دمج مع التالي',
                  onTap: pos + 1 < _editor.lines.length
                      ? () {
                          if (_editor.mergeWithNext(pos)) {
                            _afterStructuralChange();
                          }
                        }
                      : null,
                ),
                const SizedBox(width: 8),
                _miniAction(
                  icon: Icons.delete_outline,
                  label: 'حذف',
                  danger: true,
                  onTap: () async {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        backgroundColor: AppColors.surface,
                        title: const Text('حذف السطر؟'),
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
                    if (ok == true && _editor.delete(pos)) {
                      _afterStructuralChange();
                    }
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _timeField({
    required TextEditingController controller,
    required String label,
    required void Function(String) onSubmit,
  }) {
    return TextField(
      controller: controller,
      textDirection: TextDirection.ltr,
      textAlign: TextAlign.center,
      style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
      decoration: InputDecoration(
        labelText: label,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 6,
          vertical: 8,
        ),
      ),
      onSubmitted: onSubmit,
    );
  }

  Widget _miniAction({
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
    bool danger = false,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: AppRadius.rMd,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 16,
              color: onTap == null
                  ? AppColors.textDisabled
                  : (danger ? AppColors.danger : AppColors.primary),
            ),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: onTap == null
                    ? AppColors.textDisabled
                    : (danger ? AppColors.danger : AppColors.primary),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
