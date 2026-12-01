class VideoJob {
  final String id;
  final String filename;
  final String sourceLang;
  final String targetLang;
  final String quality;
  final String status;
  final int progress;
  final String stageMessage;
  final String? error;
  final String? outputUrl;
  final String createdAt;
  final String? finishedAt;

  /// Original video path on this device (local jobs only; never comes from
  /// the server). Kept so a failed / cancelled / paused job can be retried
  /// or resumed without asking the user to pick the file again.
  final String? filePath;

  VideoJob({
    required this.id,
    required this.filename,
    required this.sourceLang,
    required this.targetLang,
    required this.quality,
    required this.status,
    required this.progress,
    required this.stageMessage,
    this.error,
    this.outputUrl,
    required this.createdAt,
    this.finishedAt,
    this.filePath,
  });

  factory VideoJob.fromJson(Map<String, dynamic> json) {
    return VideoJob(
      id: json['id'] as String? ?? '',
      filename: json['filename'] as String? ?? '',
      sourceLang: json['source_lang'] as String? ?? 'auto',
      targetLang: json['target_lang'] as String? ?? 'ar',
      quality: json['quality'] as String? ?? 'fast',
      status: json['status'] as String? ?? 'queued',
      progress: (json['progress'] as num?)?.toInt() ?? 0,
      stageMessage: json['stage_message'] as String? ?? '',
      error: json['error'] as String?,
      outputUrl: json['output_url'] as String?,
      createdAt: json['created_at'] as String? ?? '',
      finishedAt: json['finished_at'] as String?,
    );
  }

  bool get isDone => status == 'done';
  bool get isFailed => status == 'failed';
  bool get isCanceled => status == 'canceled' || status == 'canceling';
  bool get isPaused => status == 'paused';
  bool get isQueued => status == 'queued';

  /// Failed or cancelled jobs can be retried from their saved checkpoint
  /// (or from scratch) without re-picking the file.
  bool get isRetriable => isFailed || isCanceled;
  bool get isActive =>
      status == 'separating' ||
      status == 'transcribing' ||
      status == 'translating' ||
      status == 'burning';

  VideoJob copyWith({
    String? status,
    int? progress,
    String? stageMessage,
    String? error,
    String? outputUrl,
    String? finishedAt,
    String? filePath,
  }) {
    return VideoJob(
      id: id,
      filename: filename,
      sourceLang: sourceLang,
      targetLang: targetLang,
      quality: quality,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      stageMessage: stageMessage ?? this.stageMessage,
      error: error ?? this.error,
      outputUrl: outputUrl ?? this.outputUrl,
      createdAt: createdAt,
      finishedAt: finishedAt ?? this.finishedAt,
      filePath: filePath ?? this.filePath,
    );
  }
}
