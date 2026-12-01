import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../models/video_job.dart';
import '../models/doc_job.dart';
import '../services/api_service.dart';
import '../services/job_checkpoint.dart';
import '../services/job_restore.dart';

/// Sentinel used to distinguish "keep existing error" from "clear error"
/// when copying [VideoJobsState].
const _clearError = Object();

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
final connectionProvider = StreamProvider<ConnectionStatus>((ref) async* {
  final api = ref.watch(apiServiceProvider);
  await api.ensureInitialized();
  // Emit current status immediately
  yield api.connectionStatus;
  // Stream future status changes
  yield* api.connectionStream;
});

/// Whether the app has a configured server address.
/// Used by [main.dart] to decide: show setup screen or home screen.
final serverReadyProvider = FutureProvider<bool>((ref) async {
  return ApiService.hasConfiguredServer();
});

final languagesProvider = FutureProvider<Map<String, String>>((ref) async {
  final api = ref.watch(apiServiceProvider);
  await api.ensureInitialized();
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
  final String? error;
  final Map<String, int> downloadCounts;

  /// Execution order of the waiting queue (local job ids, head first).
  /// Jobs in this list are shown at the top of the list in queue order;
  /// everything else is newest-first. Only local jobs are ever in here.
  final List<String> queueOrder;

  const VideoJobsState({
    this.jobs = const [],
    this.loading = true,
    this.error,
    this.downloadCounts = const {},
    this.queueOrder = const [],
  });

  VideoJobsState copyWith({
    List<VideoJob>? jobs,
    bool? loading,
    Object? error = _clearError,
    Map<String, int>? downloadCounts,
    List<String>? queueOrder,
  }) {
    return VideoJobsState(
      jobs: jobs ?? this.jobs,
      loading: loading ?? this.loading,
      error: identical(error, _clearError) ? this.error : error as String?,
      downloadCounts: downloadCounts ?? this.downloadCounts,
      queueOrder: queueOrder ?? this.queueOrder,
    );
  }

  int get activeCount => jobs.where((j) => j.isActive).length;
  int get doneCount => jobs.where((j) => j.isDone).length;
  int get queuedCount => jobs.where((j) => j.isQueued).length;
  int get totalDownloads => downloadCounts.values.fold(0, (a, b) => a + b);

  /// 1-based position of [jobId] in the waiting queue, or 0 if not queued.
  int queuePosition(String jobId) {
    final i = queueOrder.indexOf(jobId);
    return i < 0 ? 0 : i + 1;
  }
}

/// Display order: queued jobs first, in queue (execution) order, then all
/// other jobs newest-first. Kept in one place so server refreshes, SSE
/// updates and local edits can never silently reorder the queue.
List<VideoJob> sortJobs(List<VideoJob> jobs, List<String> queueOrder) {
  final order = {for (var i = 0; i < queueOrder.length; i++) queueOrder[i]: i};
  final queued = jobs.where((j) => order.containsKey(j.id)).toList()
    ..sort((a, b) => order[a.id]!.compareTo(order[b.id]!));
  final rest = jobs.where((j) => !order.containsKey(j.id)).toList()
    ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  return [...queued, ...rest];
}

class VideoJobsNotifier extends StateNotifier<VideoJobsState> {
  final ApiService _api;
  StreamSubscription<ConnectionStatus>? _connSub;
  ConnectionStatus _lastConn = ConnectionStatus.connecting;

  VideoJobsNotifier(this._api) : super(const VideoJobsState()) {
    _init();
  }

  Future<void> _init() async {
    await _api.ensureInitialized();
    // Restore jobs saved on disk first: without this the list started
    // empty on every launch and only server jobs came back. Restored
    // cards are merged with the server list below (server wins per id).
    await _restoreLocalJobs();
    await loadJobs();
    _api.connectPoll(onUpdate: _handleUpdate);
    _api.connect(onUpdate: _handleUpdate);
    _connSub = _api.connectionStream.listen(_onConnectionChanged);
  }

  /// Refreshes the job list when connectivity is (re)established, so the
  /// list can recover after a temporary server/network failure.
  void _onConnectionChanged(ConnectionStatus status) {
    final recovered =
        status == ConnectionStatus.connected &&
        _lastConn != ConnectionStatus.connected;
    _lastConn = status;
    if (recovered) loadJobs();
  }

  void _handleUpdate(List<VideoJob> updates) {
    final current = List<VideoJob>.from(state.jobs);
    for (final u in updates) {
      final i = current.indexWhere((j) => j.id == u.id);
      if (i >= 0) {
        // Server data wins, but a local-only field (the original file
        // path, needed for retry) must survive the merge.
        final keptPath = current[i].filePath;
        current[i] = keptPath != null && u.filePath == null
            ? u.copyWith(filePath: keptPath)
            : u;
      } else {
        current.insert(0, u);
      }
    }
    state = state.copyWith(
      jobs: sortJobs(current, state.queueOrder),
      loading: false,
      error: null,
    );
  }

  /// Rebuilds one card per checkpoint saved on disk
  /// (`<cache>/checkpoints/<jobId>.json`), so jobs survive closing and
  /// reopening the app. Best-effort: any failure here must never block
  /// the server list from loading below. Restored jobs are NOT queued:
  /// the user resumes them manually from their card.
  Future<void> _restoreLocalJobs() async {
    try {
      final dir = await getApplicationCacheDirectory();
      final c = Directory('${dir.path}/checkpoints');
      final checkpoints = await JobCheckpoint.loadAll(c);
      if (checkpoints.isEmpty) return;
      final existingIds = {for (final j in state.jobs) j.id};
      final restored = <VideoJob>[];
      for (final cp in checkpoints) {
        if (existingIds.contains(cp.jobId)) continue;
        restored.add(videoJobFromCheckpoint(cp));
      }
      if (restored.isEmpty) return;
      state = state.copyWith(
        jobs: sortJobs([...state.jobs, ...restored], state.queueOrder),
        loading: false,
      );
    } catch (_) {
      // Restoration must never break startup; the server list loads next.
    }
  }

  /// Merges server jobs with local (on-device) jobs instead of replacing
  /// the whole list. Local jobs are created by [_processLocally] in the home
  /// screen with a millisecond-timestamp id and never exist on the server
  /// until the burn step reuses the same id, so a plain replace wiped the
  /// progress card the moment any refresh ran. Server data wins when the
  /// same id exists on both sides (it carries the burn output URL and the
  /// final 'done' status); local-only jobs are kept as-is.
  Future<void> loadJobs() async {
    try {
      final serverJobs = await _api.fetchJobs();
      final serverIds = {for (final j in serverJobs) j.id};
      final merged = <VideoJob>[
        ...serverJobs,
        ...state.jobs.where((j) => !serverIds.contains(j.id)),
      ];
      // Preserve the local file path when the server version of a job
      // replaces the local one (needed for retry after a burn failure).
      for (var i = 0; i < merged.length; i++) {
        VideoJob? local;
        for (final j in state.jobs) {
          if (j.id == merged[i].id) {
            local = j;
            break;
          }
        }
        if (local?.filePath != null && merged[i].filePath == null) {
          merged[i] = merged[i].copyWith(filePath: local!.filePath);
        }
      }
      state = state.copyWith(
        jobs: sortJobs(merged, state.queueOrder),
        loading: false,
        error: null,
      );
    } catch (_) {
      // Keep the existing (local) jobs on failure instead of wiping the list.
      state = state.copyWith(loading: false, error: 'تعذر تحميل قائمة المهام');
    }
  }

  Future<void> refresh() async => loadJobs();

  void addJob(VideoJob job) {
    state = state.copyWith(
      jobs: sortJobs([job, ...state.jobs], state.queueOrder),
    );
  }

  void updateJob(String id, VideoJob Function(VideoJob) transform) {
    final jobs = List<VideoJob>.from(state.jobs);
    final i = jobs.indexWhere((j) => j.id == id);
    if (i >= 0) jobs[i] = transform(jobs[i]);
    state = state.copyWith(jobs: sortJobs(jobs, state.queueOrder));
  }

  void incrementDownload(String id) {
    final counts = Map<String, int>.from(state.downloadCounts);
    counts[id] = (counts[id] ?? 0) + 1;
    state = state.copyWith(downloadCounts: counts);
  }

  /// Appends [id] to the waiting-queue order (tail = runs last).
  void enqueueOrder(String id) {
    if (state.queueOrder.contains(id)) return;
    state = state.copyWith(
      queueOrder: [...state.queueOrder, id],
      jobs: sortJobs(state.jobs, [...state.queueOrder, id]),
    );
  }

  /// Removes [id] from the waiting-queue order (job started / finished /
  /// deleted / failed out of the queue).
  void dequeueOrder(String id) {
    if (!state.queueOrder.contains(id)) return;
    final order = state.queueOrder.where((q) => q != id).toList();
    state = state.copyWith(
      queueOrder: order,
      jobs: sortJobs(state.jobs, order),
    );
  }

  /// Moves a queued job one step earlier (towards the head, runs sooner)
  /// or later in the waiting queue. Only queued jobs can be reordered.
  void moveQueued(String id, {required bool earlier}) {
    final order = List<String>.from(state.queueOrder);
    final i = order.indexOf(id);
    if (i < 0) return;
    final j = earlier ? i - 1 : i + 1;
    if (j < 0 || j >= order.length) return;
    final tmp = order[i];
    order[i] = order[j];
    order[j] = tmp;
    state = state.copyWith(
      queueOrder: order,
      jobs: sortJobs(state.jobs, order),
    );
  }

  Future<void> deleteJob(VideoJob job) async {
    try {
      await _api.deleteJob(job.id);
    } catch (_) {}
    dequeueOrder(job.id);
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
    _connSub?.cancel();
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
