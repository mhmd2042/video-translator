// Subtitle appearance settings: font size, colour, outline, background
// and position. Pure Dart (no Flutter imports) so it is unit-testable.
//
// The same settings drive three places:
//  * the in-app preview (Flutter TextStyle, via [flutterColorValue]),
//  * the SRT/VTT text (unchanged — styling is not part of those formats),
//  * the burn on the server: [toForceStyle] builds the ffmpeg `subtitles`
//    filter `force_style` string, and [toJson] is what the app sends to
//    POST /burn as the `subtitle_style` field.
class SubtitleStyle {
  /// Font size in points (ffmpeg FontSize). Clamped to 16..48.
  final int fontSize;

  /// Primary colour as 6 hex digits RRGGBB (no '#'). Default white.
  final String colorHex;

  /// Outline thickness (ffmpeg Outline). 0..4, default 2.
  final int outline;

  /// Shadow depth (ffmpeg Shadow). 0..2, default 1.
  final int shadow;

  /// Background behind the text: 'none' (outline only), 'box' (opaque
  /// black box) or 'semi' (semi-transparent black box).
  final String background;

  /// 'bottom' (below the picture centre) or 'top'.
  final String position;

  /// Bold text.
  final bool bold;

  const SubtitleStyle({
    this.fontSize = 24,
    this.colorHex = 'FFFFFF',
    this.outline = 2,
    this.shadow = 1,
    this.background = 'none',
    this.position = 'bottom',
    this.bold = true,
  });

  static const defaults = SubtitleStyle();

  static int _clampInt(dynamic v, int fallback, int min, int max) {
    final n = v is num ? v.toInt() : int.tryParse(v.toString());
    if (n == null) return fallback;
    return n.clamp(min, max);
  }

  static String _cleanHex(dynamic v, String fallback) {
    var h = (v?.toString() ?? '').replaceAll('#', '').trim().toUpperCase();
    if (!RegExp(r'^[0-9A-F]{6}$').hasMatch(h)) return fallback;
    return h;
  }

  factory SubtitleStyle.fromJson(Map<String, dynamic> json) {
    final bg = (json['background'] as String? ?? 'none');
    final pos = (json['position'] as String? ?? 'bottom');
    return SubtitleStyle(
      fontSize: _clampInt(json['fontSize'], 24, 16, 48),
      colorHex: _cleanHex(json['colorHex'], 'FFFFFF'),
      outline: _clampInt(json['outline'], 2, 0, 4),
      shadow: _clampInt(json['shadow'], 1, 0, 2),
      background: (bg == 'box' || bg == 'semi') ? bg : 'none',
      position: pos == 'top' ? 'top' : 'bottom',
      bold: json['bold'] is bool ? json['bold'] as bool : true,
    );
  }

  Map<String, dynamic> toJson() => {
    'fontSize': fontSize,
    'colorHex': colorHex,
    'outline': outline,
    'shadow': shadow,
    'background': background,
    'position': position,
    'bold': bold,
  };

  SubtitleStyle copyWith({
    int? fontSize,
    String? colorHex,
    int? outline,
    int? shadow,
    String? background,
    String? position,
    bool? bold,
  }) {
    return SubtitleStyle(
      fontSize: fontSize ?? this.fontSize,
      colorHex: colorHex ?? this.colorHex,
      outline: outline ?? this.outline,
      shadow: shadow ?? this.shadow,
      background: background ?? this.background,
      position: position ?? this.position,
      bold: bold ?? this.bold,
    );
  }

  /// 0xFFRRGGBB value for Flutter's `Color(...)`.
  int get flutterColorValue =>
      0xFF000000 | int.parse(colorHex, radix: 16);

  /// ASS `force_style` value for ffmpeg's `subtitles` filter.
  /// [fontName] stays server-chosen (per target language); everything
  /// else comes from these settings. Unknown/invalid values can never
  /// reach the filter: every field is validated in [fromJson] and
  /// clamped here again.
  String toForceStyle(String fontName) {
    final size = fontSize.clamp(16, 48);
    final out = outline.clamp(0, 4);
    final sh = shadow.clamp(0, 2);
    // ASS colours are &HAABBGGRR (alpha, blue, green, red).
    final r = colorHex.substring(0, 2);
    final g = colorHex.substring(2, 4);
    final b = colorHex.substring(4, 6);
    final primary = '&H00$b$g$r';
    final borderStyle = switch (background) {
      'box' => 3,
      'semi' => 4,
      _ => 1,
    };
    final backColour = background == 'box' ? '&H00000000' : '&H80000000';
    final alignment = position == 'top' ? 8 : 2;
    final safeFont = fontName.replaceAll(RegExp(r"['\\]"), '');
    return 'FontName=$safeFont,FontSize=$size,PrimaryColour=$primary,'
        'SecondaryColour=&H000000FF,OutlineColour=&H80000000,'
        'BackColour=$backColour,Bold=${bold ? 1 : 0},Italic=0,'
        'BorderStyle=$borderStyle,Outline=$out,Shadow=$sh,'
        'Alignment=$alignment,MarginV=30';
  }
}
