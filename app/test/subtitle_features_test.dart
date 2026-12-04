// Batch 1 subtitle features: editor ops, SRT/VTT/TXT builders,
// dual-language mode, subtitle style -> ffmpeg force_style, and the
// glossary placeholder protection used by the translate stage.
import 'package:flutter_test/flutter_test.dart';
import 'package:video_translator/services/api_service.dart';
import 'package:video_translator/services/filler_words.dart';
import 'package:video_translator/services/glossary.dart';
import 'package:video_translator/services/local_transcriber.dart';
import 'package:whisper_kit/whisper_kit.dart';
import 'package:video_translator/services/job_checkpoint.dart';
import 'package:video_translator/services/subtitle_format.dart';
import 'package:video_translator/services/subtitle_style.dart';

List<SubtitleLine> sampleLines() => [
  const SubtitleLine(
    index: 1,
    startMs: 1000,
    endMs: 3000,
    original: 'Hello world',
    translated: 'مرحبا بالعالم',
  ),
  const SubtitleLine(
    index: 2,
    startMs: 3500,
    endMs: 6000,
    original: 'How are you today',
    translated: 'كيف حالك اليوم',
  ),
  const SubtitleLine(
    index: 3,
    startMs: 6500,
    endMs: 9000,
    original: 'Goodbye my friend',
    translated: 'وداعا يا صديقي',
  ),
];

void main() {
  group('time format/parse', () {
    test('formatSrtTime', () {
      expect(formatSrtTime(0), '00:00:00,000');
      expect(formatSrtTime(3723456), '01:02:03,456');
    });

    test('parseTimeToMs accepts , and . separators', () {
      expect(parseTimeToMs('00:01:23,450'), 83450);
      expect(parseTimeToMs('00:01:23.450'), 83450);
      expect(parseTimeToMs('01:23,450'), 83450);
      expect(parseTimeToMs('00:00:00,000'), 0);
      expect(parseTimeToMs('garbage'), isNull);
      expect(parseTimeToMs('00:61:00,000'), isNull);
    });
  });

  group('builders', () {
    test('buildSrt translated only', () {
      final srt = buildSrt(sampleLines());
      expect(srt, contains('1\n00:00:01,000 --> 00:00:03,000\nمرحبا بالعالم'));
      expect(srt, isNot(contains('Hello world')));
    });

    test('buildSrt original only', () {
      final srt = buildSrt(sampleLines(), mode: SubtitleMode.original);
      expect(srt, contains('Hello world'));
      expect(srt, isNot(contains('مرحبا')));
    });

    test('buildSrt dual puts original above translation', () {
      final srt = buildSrt(sampleLines(), mode: SubtitleMode.dual);
      final iOrig = srt.indexOf('Hello world');
      final iTrans = srt.indexOf('مرحبا بالعالم');
      expect(iOrig, greaterThanOrEqualTo(0));
      expect(iTrans, greaterThan(iOrig));
    });

    test('buildVtt header and dot separator', () {
      final vtt = buildVtt(sampleLines());
      expect(vtt.startsWith('WEBVTT\n\n'), isTrue);
      expect(vtt, contains('00:00:01.000 --> 00:00:03.000'));
      expect(vtt, isNot(contains(',')));
    });

    test('buildTxt blocks separated by blank line', () {
      final txt = buildTxt(sampleLines());
      expect(txt, 'مرحبا بالعالم\n\nكيف حالك اليوم\n\nوداعا يا صديقي');
    });

    test('overlapping lines are clamped, never overlapping', () {
      final lines = [
        const SubtitleLine(
          index: 1,
          startMs: 1000,
          endMs: 5000,
          original: 'a',
          translated: 'أ',
        ),
        const SubtitleLine(
          index: 2,
          startMs: 3000,
          endMs: 6000,
          original: 'b',
          translated: 'ب',
        ),
      ];
      final srt = buildSrt(lines);
      expect(srt, contains('00:00:05,000 --> 00:00:06,000'));
    });
  });

  group('checkpoint round trip', () {
    test('linesFromCheckpoint + linesToCheckpoint preserve data', () {
      final segments = [
        {
          'id': 1,
          'text': 'Hello',
          'start_ms': 0,
          'end_ms': 2000,
          'speaker': '1',
        },
        {'id': 2, 'text': 'World', 'start_ms': 2500, 'end_ms': 4000},
      ];
      final translations = {'1': 'مرحبا', '2': 'عالم'};
      final lines = linesFromCheckpoint(segments, translations);
      expect(lines.length, 2);
      expect(lines[0].translated, 'مرحبا');
      expect(lines[0].speaker, '1');
      final back = linesToCheckpoint(lines);
      expect(back.segments[1]['text'], 'World');
      expect(back.translations['2'], 'عالم');
    });
  });

  group('Item 3: multi-language checkpoints', () {
    test('JobCheckpoint keeps targetLangs + translationsByLang', () {
      final cp = JobCheckpoint(
        jobId: 'x1',
        filePath: '/tmp/v.mp4',
        filename: 'v.mp4',
        sourceLang: 'en',
        targetLang: 'ar',
        targetLangs: ['ar', 'fr', 'es'],
        quality: 'fast',
        segments: [
          {'id': 1, 'text': 'Hello', 'start_ms': 0, 'end_ms': 2000},
        ],
        translations: {'1': 'مرحبا'},
        translationsByLang: {
          'fr': {'1': 'Bonjour'},
          'es': {'1': 'Hola'},
        },
      );
      final restored = JobCheckpoint.fromJson(cp.toJson());
      expect(restored.targetLangs, ['ar', 'fr', 'es']);
      expect(restored.translationsByLang['fr'], {'1': 'Bonjour'});
      expect(restored.translationsByLang['es'], {'1': 'Hola'});
      expect(restored.translations, {'1': 'مرحبا'});
      // Each language builds its own lines from the same segments.
      final frLines = linesFromCheckpoint(
        restored.segments,
        restored.translationsByLang['fr']!,
      );
      expect(frLines.single.translated, 'Bonjour');
      expect(frLines.single.original, 'Hello');
    });

    test('old checkpoints without the new fields default safely', () {
      final restored = JobCheckpoint.fromJson({
        'jobId': 'old1',
        'filePath': '/tmp/v.mp4',
        'filename': 'v.mp4',
        'sourceLang': 'en',
        'targetLang': 'ar',
        'quality': 'fast',
        'segments': [],
        'translations': {},
      });
      expect(restored.targetLangs, ['ar']);
      expect(restored.translationsByLang, isEmpty);
    });
  });

  group('Item 4: shiftLines', () {
    List<SubtitleLine> sample() => [
      const SubtitleLine(
        index: 1,
        startMs: 1000,
        endMs: 3000,
        original: 'Hello',
        translated: 'مرحبا',
      ),
      const SubtitleLine(
        index: 2,
        startMs: 4000,
        endMs: 6000,
        original: 'World',
        translated: 'عالم',
      ),
    ];

    test('zero shift returns identical timings', () {
      final out = shiftLines(sample(), 0);
      expect(out[0].startMs, 1000);
      expect(out[1].endMs, 6000);
    });

    test('positive shift delays every cue', () {
      final out = shiftLines(sample(), 2000);
      expect(out[0].startMs, 3000);
      expect(out[0].endMs, 5000);
      expect(out[1].startMs, 6000);
    });

    test('negative shift clamps the start at 0 and drops fully-past cues', () {
      final out = shiftLines(sample(), -2500);
      // First cue: 1000-2500 -> start clamped to 0, end 500 (kept).
      expect(out.length, 2);
      expect(out[0].startMs, 0);
      expect(out[0].endMs, 500);
      expect(out[1].startMs, 1500);
      // A shift that pushes a cue entirely before 0 drops it.
      final dropped = shiftLines(sample(), -5500);
      expect(dropped.length, 1);
      expect(dropped.single.index, 2);
      expect(dropped.single.startMs, 0);
      expect(dropped.single.endMs, 500);
    });

    test('shifted lines keep their text and order', () {
      final out = shiftLines(sample(), 500);
      expect(out.map((l) => l.translated).toList(), ['مرحبا', 'عالم']);
      expect(out[0].startMs < out[1].startMs, isTrue);
    });
  });

  group('Item 5: manual speaker tagging', () {
    List<SubtitleLine> sample() => const [
      SubtitleLine(
        index: 1,
        startMs: 0,
        endMs: 2000,
        original: 'Hello',
        translated: 'مرحبا',
        speaker: '1',
      ),
      SubtitleLine(
        index: 2,
        startMs: 2500,
        endMs: 4000,
        original: 'Hi there',
        translated: 'مرحبا بك',
        speaker: '2',
      ),
      SubtitleLine(
        index: 3,
        startMs: 4500,
        endMs: 6000,
        original: 'Again',
        translated: 'مجدداً',
        speaker: '2',
      ),
    ];

    test('setSpeaker changes one line and is undoable', () {
      final ed = SubtitleEditor(sample());
      expect(ed.setSpeaker(1, '1'), isTrue);
      expect(ed.lines[1].speaker, '1');
      expect(ed.undo(), isTrue);
      expect(ed.lines[1].speaker, '2');
    });

    test('setSpeaker(null) clears, setSpeakerFrom covers the tail', () {
      final ed = SubtitleEditor(sample());
      expect(ed.setSpeaker(0, null), isTrue);
      expect(ed.lines[0].speaker, isNull);
      expect(ed.setSpeakerFrom(1, '3'), isTrue);
      expect(ed.lines[1].speaker, '3');
      expect(ed.lines[2].speaker, '3');
    });

    test('swapSpeakers flips 1 and 2 everywhere', () {
      final ed = SubtitleEditor(sample());
      expect(ed.swapSpeakers(), isTrue);
      expect(ed.lines.map((l) => l.speaker).toList(), ['2', '1', '1']);
    });

    test('clearSpeakers removes all labels, keeps the text', () {
      final ed = SubtitleEditor(sample());
      expect(ed.clearSpeakers(), isTrue);
      expect(ed.lines.every((l) => l.speaker == null), isTrue);
      expect(ed.lines[0].translated, 'مرحبا');
      expect(ed.clearSpeakers(), isFalse); // nothing left to clear
    });

    test('buildSrt showSpeakers=false hides the [n] prefix', () {
      final lines = sample();
      expect(buildSrt(lines), contains('[1] مرحبا'));
      expect(buildSrt(lines, showSpeakers: false), isNot(contains('[1]')));
      expect(
        buildSrt(lines, showSpeakers: false),
        contains('مرحبا'),
      );
    });

    test('speakerDisplayName reads متحدث 1', () {
      expect(speakerDisplayName('1'), 'متحدث 1');
      expect(speakerDisplayName('2'), 'متحدث 2');
    });
  });

  group('SubtitleEditor', () {
    test('edit text and timing', () {
      final ed = SubtitleEditor(sampleLines());
      expect(ed.editText(0, translated: 'أهلا بالعالم'), isTrue);
      expect(ed.lines[0].translated, 'أهلا بالعالم');
      expect(ed.editTiming(0, startMs: 1200, endMs: 3200), isTrue);
      expect(ed.lines[0].startMs, 1200);
      // Timing is clamped to the next line's start, never overlapping it.
      expect(ed.editTiming(0, endMs: 9000), isTrue);
      expect(ed.lines[0].endMs, 3500);
      // Invalid range rejected.
      expect(ed.editTiming(1, startMs: 6000, endMs: 5000), isFalse);
    });

    test('split divides time and text at word boundaries', () {
      final ed = SubtitleEditor(sampleLines());
      expect(ed.split(1), isTrue);
      expect(ed.lines.length, 4);
      final a = ed.lines[1];
      final b = ed.lines[2];
      expect(a.endMs, b.startMs);
      expect(a.original, 'How are');
      expect(b.original, 'you today');
      // 3-word translation splits after the 1st word (3 ~/ 2 == 1).
      expect(a.translated, 'كيف');
      expect(b.translated, 'حالك اليوم');
      expect(ed.lines.map((l) => l.index).toList(), [1, 2, 3, 4]);
    });

    test('merge joins with the next line', () {
      final ed = SubtitleEditor(sampleLines());
      expect(ed.mergeWithNext(0), isTrue);
      expect(ed.lines.length, 2);
      expect(ed.lines[0].original, 'Hello world How are you today');
      expect(ed.lines[0].translated, 'مرحبا بالعالم كيف حالك اليوم');
      expect(ed.lines[0].startMs, 1000);
      expect(ed.lines[0].endMs, 6000);
      expect(ed.mergeWithNext(1), isFalse);
    });

    test('delete + undo + redo', () {
      final ed = SubtitleEditor(sampleLines());
      expect(ed.delete(1), isTrue);
      expect(ed.lines.length, 2);
      expect(ed.undo(), isTrue);
      expect(ed.lines.length, 3);
      expect(ed.lines[1].original, 'How are you today');
      expect(ed.redo(), isTrue);
      expect(ed.lines.length, 2);
      expect(ed.canUndo, isTrue);
      expect(ed.canRedo, isFalse);
    });

    test('search matches original and translated text', () {
      final ed = SubtitleEditor(sampleLines());
      expect(ed.search('world'), [0]);
      expect(ed.search('كيف'), [1]);
      expect(ed.search('zzz'), isEmpty);
    });

    test('editText with recordUndo false does not push undo', () {
      final ed = SubtitleEditor(sampleLines());
      ed.editText(0, translated: 'x', recordUndo: false);
      expect(ed.canUndo, isFalse);
      ed.snapshot();
      ed.editText(0, translated: 'y', recordUndo: false);
      expect(ed.undo(), isTrue);
      // Undo restores the snapshot state ('x'), not the original text.
      expect(ed.lines[0].translated, 'x');
    });
  });

  test('activeLineAt finds the cue for a playback position', () {
    final lines = sampleLines();
    expect(activeLineAt(lines, 1500)?.index, 1);
    expect(activeLineAt(lines, 3200), isNull);
    expect(activeLineAt(lines, 9000), isNull);
    expect(activeLineAt(lines, 8999)?.index, 3);
  });

  group('SubtitleStyle', () {
    test('default force_style matches the historical server default', () {
      expect(
        SubtitleStyle.defaults.toForceStyle('DejaVu Sans'),
        'FontName=DejaVu Sans,FontSize=24,PrimaryColour=&H00FFFFFF,'
        'SecondaryColour=&H000000FF,OutlineColour=&H80000000,'
        'BackColour=&H80000000,Bold=1,Italic=0,BorderStyle=1,'
        'Outline=2,Shadow=1,Alignment=2,MarginV=30',
      );
    });

    test('custom style: yellow, top, box background, size 30', () {
      const style = SubtitleStyle(
        fontSize: 30,
        colorHex: 'FFE600',
        outline: 3,
        shadow: 0,
        background: 'box',
        position: 'top',
        bold: false,
      );
      final fs = style.toForceStyle('Noto Naskh Arabic');
      expect(fs, contains('FontSize=30'));
      // FFE600 -> RRGGBB: R=FF G=E6 B=00 -> ASS &H00BBGGRR = &H0000E6FF
      expect(fs, contains('PrimaryColour=&H0000E6FF'));
      expect(fs, contains('BorderStyle=3'));
      expect(fs, contains('BackColour=&H00000000'));
      expect(fs, contains('Alignment=8'));
      expect(fs, contains('Bold=0'));
      expect(fs, contains('Outline=3'));
      expect(fs, contains('Shadow=0'));
    });

    test('fromJson clamps and sanitizes bad values', () {
      final style = SubtitleStyle.fromJson({
        'fontSize': 999,
        'colorHex': 'not-a-color',
        'outline': -5,
        'background': 'weird',
        'position': 'sideways',
        'bold': 'yes',
      });
      expect(style.fontSize, 48);
      expect(style.colorHex, 'FFFFFF');
      expect(style.outline, 0);
      expect(style.background, 'none');
      expect(style.position, 'bottom');
      expect(style.bold, isTrue);
    });

    test('json round trip', () {
      const style = SubtitleStyle(fontSize: 28, colorHex: '00E5FF');
      final back = SubtitleStyle.fromJson(style.toJson());
      expect(back.fontSize, 28);
      expect(back.colorHex, '00E5FF');
      expect(back.flutterColorValue, 0xFF00E5FF);
    });
  });

  group('GlossaryProtector', () {
    test('protect + restore round trip keeps the fixed translation', () {
      final protector = GlossaryProtector(
        const Glossary([
          GlossaryEntry(term: 'Mohammed', replacement: 'محمد'),
        ]),
      );
      final protected = protector.protect('Hello Mohammed, meet Mohammed.');
      expect(protected, 'Hello __GLS0__, meet __GLS0__.');
      expect(protector.lastProtectedCount, 1);
      // Simulate a translator that leaves the token alone.
      final translated = 'مرحبا __GLS0__، قابل __GLS0__.';
      expect(protector.restore(translated), 'مرحبا محمد، قابل محمد.');
    });

    test('word boundaries: no match inside longer words', () {
      final protector = GlossaryProtector(
        const Glossary([GlossaryEntry(term: 'cat', replacement: 'قطة')]),
      );
      expect(protector.protect('concatenate the cat'), 'concatenate the __GLS0__');
      expect(protector.protect('cats are cute'), 'cats are cute');
    });

    test('case-insensitive for Latin terms', () {
      final protector = GlossaryProtector(
        const Glossary([GlossaryEntry(term: 'iPhone', replacement: 'آيفون')]),
      );
      expect(protector.protect('my IPHONE and iphone'), 'my __GLS0__ and __GLS0__');
      expect(protector.restore('هاتفي __GLS0__'), 'هاتفي آيفون');
    });

    test('Arabic term + multi-word term, longer first', () {
      final protector = GlossaryProtector(
        const Glossary([
          GlossaryEntry(term: 'York', replacement: 'يورك'),
          GlossaryEntry(term: 'New York', replacement: 'نيويورك'),
        ]),
      );
      final protected = protector.protect('I live in New York');
      expect(protected, 'I live in __GLS1__');
      expect(protector.restore('أعيش في __GLS1__'), 'أعيش في نيويورك');
    });

    test('restore tolerates a space inside the token', () {
      final protector = GlossaryProtector(
        const Glossary([GlossaryEntry(term: 'X', replacement: 'س')]),
      );
      expect(protector.restore('a __GLS 0__ b'), 'a س b');
    });

    test('empty glossary is a no-op', () {
      final protector = GlossaryProtector(const Glossary());
      expect(protector.protect('Hello world'), 'Hello world');
      expect(protector.restore('مرحبا'), 'مرحبا');
    });
  });

  group('Item 6: OcrLine', () {
    test('fromJson parses timed OCR segments', () {
      final line = OcrLine.fromJson({
        'start_ms': 6000,
        'end_ms': 12000,
        'text': 'SECOND TITLE',
      });
      expect(line.startMs, 6000);
      expect(line.endMs, 12000);
      expect(line.text, 'SECOND TITLE');
    });

    test('fromJson tolerates missing fields', () {
      final line = OcrLine.fromJson({});
      expect(line.startMs, 0);
      expect(line.endMs, 0);
      expect(line.text, '');
    });
  });

  group('Item 7: filler removal', () {
    test('removes English hesitation sounds', () {
      expect(
        removeFillers('Well um, this is uh a test', 'en'),
        'Well, this is a test',
      );
      expect(removeFillers('Um hello there', 'en'), 'hello there');
      expect(removeFillers('um', 'en'), '');
    });

    test('does not match fillers inside other words', () {
      expect(removeFillers('umbrella man', 'en'), 'umbrella man');
      expect(removeFillers('hmm hmm', 'en'), '');
    });

    test('is case-insensitive for Latin fillers', () {
      expect(removeFillers('UM, hello UH', 'en'), 'hello');
    });

    test('removes Arabic hesitation sounds', () {
      expect(removeFillers('يعني إممم هذا اختبار', 'ar'), 'يعني هذا اختبار');
      expect(removeFillers('آه، مرحبا', 'ar'), 'مرحبا');
    });

    test('auto language removes both Latin and Arabic fillers', () {
      expect(removeFillers('um مرحبا إممم', 'auto'), 'مرحبا');
    });

    test('cleanFillerSegments drops empty segments and renumbers', () {
      final segs = [
        LocalSegment(index: 1, startMs: 0, endMs: 1000, text: 'Hello um'),
        LocalSegment(index: 2, startMs: 1000, endMs: 2000, text: 'um uh'),
        LocalSegment(index: 3, startMs: 2000, endMs: 3000, text: 'world'),
      ];
      final cleaned = cleanFillerSegments(segs, 'en');
      expect(cleaned.length, 2);
      expect(cleaned[0].text, 'Hello');
      expect(cleaned[0].index, 1);
      expect(cleaned[1].text, 'world');
      expect(cleaned[1].index, 2);
      expect(cleaned[1].startMs, 2000);
    });
  });

  group('Item 8: Whisper small model selection', () {
    test('fast maps to base', () {
      expect(
        LocalTranscriber.modelForQuality('fast', true),
        WhisperModel.baseEnQ8,
      );
      expect(
        LocalTranscriber.modelForQuality('fast', false),
        WhisperModel.base,
      );
      expect(LocalTranscriber.processorsForQuality('fast'), 4);
    });

    test('balanced maps to small for every language', () {
      expect(
        LocalTranscriber.modelForQuality('balanced', true),
        WhisperModel.small,
      );
      expect(
        LocalTranscriber.modelForQuality('balanced', false),
        WhisperModel.small,
      );
      expect(LocalTranscriber.processorsForQuality('balanced'), 2);
    });

    test('pro maps to medium', () {
      expect(
        LocalTranscriber.modelForQuality('pro', true),
        WhisperModel.mediumEnQ8,
      );
      expect(
        LocalTranscriber.modelForQuality('pro', false),
        WhisperModel.medium,
      );
      expect(LocalTranscriber.processorsForQuality('pro'), 1);
    });

    test('unknown quality falls back to fast', () {
      expect(
        LocalTranscriber.modelForQuality('weird', true),
        WhisperModel.baseEnQ8,
      );
      expect(LocalTranscriber.processorsForQuality('weird'), 4);
    });
  });
}
