class DocJob {
  final String id;
  final String type; // novel | manga
  final String filename;
  final String sourceLang;
  final String targetLang;
  final String status;
  final int progress;
  final String stageMessage;
  final String? error;
  final String? outputUrl;
  final String? outputName;
  final int? pageCount;
  final String createdAt;
  final String? finishedAt;

  DocJob({
    required this.id,
    required this.type,
    required this.filename,
    required this.sourceLang,
    required this.targetLang,
    required this.status,
    required this.progress,
    required this.stageMessage,
    this.error,
    this.outputUrl,
    this.outputName,
    this.pageCount,
    required this.createdAt,
    this.finishedAt,
  });

  factory DocJob.fromJson(Map<String, dynamic> json) {
    return DocJob(
      id: json['id'] as String? ?? '',
      type: json['type'] as String? ?? 'novel',
      filename: json['filename'] as String? ?? '',
      sourceLang: json['source_lang'] as String? ?? 'en',
      targetLang: json['target_lang'] as String? ?? 'ar',
      status: json['status'] as String? ?? 'queued',
      progress: (json['progress'] as num?)?.toInt() ?? 0,
      stageMessage: json['stage_message'] as String? ?? '',
      error: json['error'] as String?,
      outputUrl: json['output_url'] as String?,
      outputName: json['output_name'] as String?,
      pageCount: (json['page_count'] as num?)?.toInt(),
      createdAt: json['created_at'] as String? ?? '',
      finishedAt: json['finished_at'] as String?,
    );
  }

  bool get isDone => status == 'done';
  bool get isFailed => status == 'failed';
  bool get isActive => status == 'queued' || status == 'working';

  DocJob copyWith({
    String? status,
    int? progress,
    String? stageMessage,
    String? error,
    String? outputUrl,
    String? finishedAt,
  }) {
    return DocJob(
      id: id,
      type: type,
      filename: filename,
      sourceLang: sourceLang,
      targetLang: targetLang,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      stageMessage: stageMessage ?? this.stageMessage,
      error: error ?? this.error,
      outputUrl: outputUrl ?? this.outputUrl,
      outputName: outputName,
      pageCount: pageCount,
      createdAt: createdAt,
      finishedAt: finishedAt ?? this.finishedAt,
    );
  }
}
