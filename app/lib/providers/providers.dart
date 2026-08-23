import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/video_job.dart';
import '../models/doc_job.dart';
import '../services/api_service.dart';

/// Ensures [ApiService] is initialized (loads saved URL + health check)
/// before any other provider uses it.
final apiServiceProvider = Provider<ApiService>((ref) {
  final svc = ApiService();
  svc.init();
  ref.onDispose(() => svc.disconnect());
  return svc;
});

/// Exposes the current [ConnectionStatus] from [ApiService].
/// UI providers can `watch(connectionProvider)` for reactive status.
final connectionProvider = Provider<ConnectionStatus>((ref) {
  final api = ref.watch(apiServiceProvider);
  return api.connectionStatus;
});

final languagesProvider = FutureProvider<Map<String, String>>((ref) async {
  final api = ref.watch(apiServiceProvider);
  try {
    final langs = await api.fetchLanguages();
    if (langs.isEmpty) return ApiService.fallbackLanguages;
    return langs;
  } catch (_) {
    return ApiService.fallbackLanguages;
  }
});

class VideoJobsState {
  final List<VideoJob> jobs;
  final bool loading;
  final Map<String, int> downloadCounts;

  const VideoJobsState({
    this.jobs = const [],
    this.loading = true,
    this.downloadCounts = const {},
  });

  VideoJobsState copyWith({
    List<VideoJob>? jobs,
    bool? loading,
    Map<String, int>? downloadCounts,
  }) {
    return VideoJobsState(
      jobs: jobs ?? this.jobs,
      loading: loading ?? this.loading,
      downloadCounts: downloadCounts ?? this.downloadCounts,
    );
  }

  int get activeCount => jobs.where((j) => j.isActive).length;
  int get doneCount => jobs.where((j) => j.isDone).length;
  int get totalDownloads => downloadCounts.values.fold(0, (a, b) => a + b);
}

class VideoJobsNotifier extends StateNotifier<VideoJobsState> {
  final ApiService _api;
  Timer? _pollTimer;

  VideoJobsNotifier(this._api) : super(const VideoJobsState()) {
    _init();
  }

  Future<void> _init() async {
    await loadJobs();
    _api.connect(onUpdate: _handleUpdate);
  }

  void _handleUpdate(List<VideoJob> updates) {
    final current = List<VideoJob>.from(state.jobs);
    for (final u in updates) {
      final i = current.indexWhere((j) => j.id == u.id);
      if (i >= 0) {
        current[i] = u;
      } else {
        current.insert(0, u);
      }
    }
    current.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    state = state.copyWith(jobs: current, loading: false);
  }

  Future<void> loadJobs() async {
    try {
      final jobs = await _api.fetchJobs();
      state = state.copyWith(jobs: jobs, loading: false);
    } catch (_) {
      state = state.copyWith(loading: false);
    }
  }

  Future<void> refresh() async => loadJobs();

  void addJob(VideoJob job) {
    state = state.copyWith(jobs: [job, ...state.jobs]);
  }

  void updateJob(String id, VideoJob Function(VideoJob) transform) {
    final jobs = List<VideoJob>.from(state.jobs);
    final i = jobs.indexWhere((j) => j.id == id);
    if (i >= 0) jobs[i] = transform(jobs[i]);
    state = state.copyWith(jobs: jobs);
  }

  void incrementDownload(String id) {
    final counts = Map<String, int>.from(state.downloadCounts);
    counts[id] = (counts[id] ?? 0) + 1;
    state = state.copyWith(downloadCounts: counts);
  }

  Future<void> deleteJob(VideoJob job) async {
    try {
      await _api.deleteJob(job.id);
    } catch (_) {}
    state = state.copyWith(
      jobs: state.jobs.where((j) => j.id != job.id).toList(),
    );
  }

  Future<void> cancelJob(VideoJob job) async {
    updateJob(
      job.id,
      (j) => j.copyWith(
        status: 'canceling',
        stageMessage: 'جارٍ إيقاف المعالجة...',
      ),
    );
    final isLocal = int.tryParse(job.id) != null && job.id.length == 13;
    if (!isLocal) {
      try {
        await _api.cancelJob(job.id);
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _api.disconnect();
    super.dispose();
  }
}

final videoJobsProvider =
    StateNotifierProvider<VideoJobsNotifier, VideoJobsState>((ref) {
      final api = ref.watch(apiServiceProvider);
      return VideoJobsNotifier(api);
    });

class DocJobsState {
  final List<DocJob> jobs;
  final bool loading;

  const DocJobsState({this.jobs = const [], this.loading = true});

  DocJobsState copyWith({List<DocJob>? jobs, bool? loading}) {
    return DocJobsState(
      jobs: jobs ?? this.jobs,
      loading: loading ?? this.loading,
    );
  }
}

class DocJobsNotifier extends StateNotifier<DocJobsState> {
  final ApiService _api;

  DocJobsNotifier(this._api) : super(const DocJobsState()) {
    _init();
  }

  Future<void> _init() async => loadJobs();

  Future<void> loadJobs() async {
    try {
      final jobs = await _api.fetchDocJobs();
      state = state.copyWith(jobs: jobs, loading: false);
    } catch (_) {
      state = state.copyWith(loading: false);
    }
  }

  Future<void> refresh() async => loadJobs();

  void updateJob(String id, DocJob Function(DocJob) transform) {
    final jobs = List<DocJob>.from(state.jobs);
    final i = jobs.indexWhere((j) => j.id == id);
    if (i >= 0) jobs[i] = transform(jobs[i]);
    state = state.copyWith(jobs: jobs);
  }

  Future<void> deleteJob(String id) async {
    try {
      await _api.deleteDocJob(id);
    } catch (_) {}
    state = state.copyWith(jobs: state.jobs.where((j) => j.id != id).toList());
  }
}

final docJobsProvider = StateNotifierProvider<DocJobsNotifier, DocJobsState>((
  ref,
) {
  final api = ref.watch(apiServiceProvider);
  return DocJobsNotifier(api);
});
