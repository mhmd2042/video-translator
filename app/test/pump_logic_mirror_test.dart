// ignore_for_file: avoid_print
// Runs with plain  (no Flutter needed).
// Mirror test for the pause/resume fix (home_screen.dart + local_transcriber.dart).
//
// This is NOT the Flutter code itself: it re-implements the exact state
// machine of _pumpQueue/_requestPump/_resumeJob/_pauseJob and of
// transcribeChunked's shouldStop polling, so the race fixes can be executed
// with plain `dart` (the real code needs Flutter + whisper_kit + a phone).
// Every scenario below maps to a concrete branch of the shipped code.
//
// Run: dart pump_logic_test.dart
import 'dart:async';

int _passed = 0;

void check(bool cond, String name) {
  if (!cond) throw StateError('FAIL: $name');
  _passed++;
  print('ok: $name');
}

// ------------------------------------------------------------------ pump
// Mirrors _HomeScreenState queue/pump fields and methods (status strings
// and stage mapping copied from _resumeJob/_resumeRunningStatus).

class Pump {
  final List<String> queue = [];
  bool processing = false;
  bool pumpPending = false;
  final Set<String> pausingJobs = {};
  final Set<String> resumePending = {};
  final Set<String> pauseRequests = {};
  final Map<String, String> status = {}; // jobId -> status
  final Map<String, String> stage = {}; // jobId -> checkpoint stage
  final List<String> started = [];
  final List<String> log = [];

  // Mirrors _requestPump().
  void requestPump() {
    if (processing) {
      pumpPending = true;
      return;
    }
    unawaited(pumpQueue());
  }

  // Mirrors _pumpQueue() with the fix.
  Future<void> pumpQueue() async {
    if (processing) {
      pumpPending = true;
      return;
    }
    processing = true;
    try {
      while (queue.isNotEmpty) {
        final item = queue.first;
        final outcome = await runJob(item);
        if (outcome == 'paused') break;
        // Fixed: remove by id, not removeAt(0).
        queue.removeWhere((q) => q == item);
        resumePending.remove(item);
      }
    } finally {
      processing = false;
      // Mirrors the pump-finally head check: a resume that arrived while
      // the pump was unwinding the paused job (after the pause handler
      // already ran) is honoured here.
      if (queue.isNotEmpty && resumePending.remove(queue.first)) {
        pumpPending = true;
      }
      if (pumpPending) {
        pumpPending = false;
        unawaited(pumpQueue());
      }
    }
  }

  // A job run: records start, honours a pause request either immediately
  // (between chunks) or after one simulated chunk; honours a deferred
  // resume exactly like the _PausedSignal handler.
  Future<String> runJob(String id) async {
    // Models _runJob's async checkpoint load before its first status
    // update: the status set by resumeJob is visible until this runs.
    await Future<void>.delayed(Duration.zero);
    started.add(id);
    status[id] = 'transcribing';
    var outcome = 'done';
    // Simulate chunked work: 3 polls; pause may fire mid-chunk.
    for (var i = 0; i < 3; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (pauseRequests.contains(id)) {
        pauseRequests.remove(id);
        status[id] = 'paused';
        log.add('paused $id');
        // Mirrors the _PausedSignal handler.
        if (resumePending.remove(id)) {
          log.add('deferred resume honoured for $id');
          requestPump();
        }
        outcome = 'paused';
        break;
      }
    }
    if (outcome == 'done') status[id] = 'done';
    // Mirrors _runJob finally: clears _pausingJobs but deliberately NOT
    // _resumePending (the pump-finally head check needs to see it).
    pausingJobs.remove(id);
    return outcome;
  }

  // Mirrors _pauseJob() for the running job.
  void pauseJob(String id, String currentJobId) {
    if (id == currentJobId) {
      pauseRequests.add(id);
      pausingJobs.add(id);
    }
  }

  // Mirrors _resumeJob() (queue part + status decision + pump request).
  void resumeJob(String id) {
    if (pausingJobs.contains(id)) {
      resumePending.add(id);
      log.add('resume deferred (still pausing) $id');
      return;
    }
    final existing = queue.indexOf(id);
    if (existing >= 0) {
      queue.removeAt(existing);
      queue.insert(0, id);
    } else {
      queue.insert(0, id);
    }
    final isHead = queue.isNotEmpty && queue.first == id;
    if (isHead && !processing) {
      status[id] = switch (stage[id]) {
        'translated' => 'burning',
        'transcribed' => 'translating',
        _ => 'transcribing',
      };
    } else {
      status[id] = 'queued';
    }
    requestPump();
  }

  void finishJob(String id) {
    pausingJobs.remove(id);
    resumePending.remove(id);
  }
}

// ------------------------------------------------------- chunked transcribe
// Mirrors transcribeChunked's pause behaviour: 20 s chunks, shouldStop
// polled every tick inside a chunk; only finished chunks are kept.

class FakeChunked {
  final int chunkSeconds;
  final List<int> doneUpTo = [];
  bool paused = false;

  FakeChunked({required this.chunkSeconds});

  Future<void> run({
    required int totalMs,
    required bool Function() shouldStop,
    required void Function() onChunkDone,
  }) async {
    var doneUpToMs = 0;
    final chunks = <(int, int)>[];
    for (var s = 0; s * 1000 < totalMs; s += chunkSeconds) {
      chunks.add((s * 1000, ((s + chunkSeconds) * 1000).clamp(0, totalMs)));
    }
    for (final (_, end) in chunks) {
      if (end <= doneUpToMs) continue;
      if (shouldStop()) {
        paused = true;
        return;
      }
      // One chunk's native call, polled every tick: pause lands mid-chunk.
      for (var t = 0; t < 10; t++) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
        if (shouldStop()) {
          paused = true; // chunk abandoned, NOT added to doneUpTo
          return;
        }
      }
      doneUpToMs = end;
      doneUpTo.add(end);
      onChunkDone();
      if (shouldStop()) {
        paused = true;
        return;
      }
    }
  }
}

Future<void> main() async {
  // Mirrors _pumpQueue's finally block when a pump run exits.
  Future<void> exitPump(Pump p) async {
    p.processing = false;
    if (p.queue.isNotEmpty && p.resumePending.remove(p.queue.first)) {
      p.pumpPending = true;
    }
    if (p.pumpPending) {
      p.pumpPending = false;
      await p.pumpQueue();
    }
  }

  // --- Bug 2, race 1: resume while the pump is still busy finishing the
  // paused job must NOT leave the job stuck in 'queued'.
  {
    final p = Pump();
    p.queue.add('A');
    p.status['A'] = 'transcribing';
    p.processing = true; // pump inside runJob('A'), about to pause
    // Simulate runJob('A') returning paused, then the user resuming in
    // the window before the pump's finally clears _processing.
    p.pauseJob('A', 'A');
    final outcome = await p.runJob('A'); // returns 'paused'
    check(outcome == 'paused', 'job pauses');
    // Pump has not exited yet (_processing still true here).
    p.resumeJob('A'); // _requestPump sets _pumpPending, status queued
    check(p.status['A'] == 'queued', 'resume while pump busy -> queued');
    // Pump exits: finally honours _pumpPending and re-runs.
    await exitPump(p);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    check(p.status['A'] == 'done', 'pending pump re-ran, job finished');
    check(p.started.where((s) => s == 'A').length == 2,
        'job ran twice (pause + resume), never stuck queued');
  }

  // --- Bug 2, race 2: retry inserted at head while another job runs must
  // not be dropped by removeAt(0) (fixed: remove by id).
  {
    final p = Pump();
    p.queue.addAll(['B']);
    final run = p.pumpQueue(); // starts B
    await Future<void>.delayed(const Duration(milliseconds: 10));
    p.resumeJob('C'); // retry of failed job C inserts at head
    check(p.queue.first == 'C', 'retry inserted at head while B runs');
    await run;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    check(p.status['C'] == 'done', 'retried job at head was not dropped');
    check(p.status['B'] == 'done', 'running job still finished');
  }

  // --- Bug 2, status: resume at head of an empty queue with a free pump
  // shows running at once, not 'queued'.
  {
    final p = Pump();
    p.queue.add('D');
    p.stage['D'] = 'transcribed';
    p.resumeJob('D');
    check(p.status['D'] == 'translating',
        'resume at free head shows translating (from checkpoint stage)');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    check(p.status['D'] == 'done', 'resumed job ran immediately');
  }

  // --- Bug 2, status: resume while another job runs honestly shows queued.
  {
    final p = Pump();
    p.queue.add('E');
    final run = p.pumpQueue();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    p.resumeJob('F');
    check(p.status['F'] == 'queued', 'resume behind running job -> queued');
    await run;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    check(p.status['F'] == 'done', 'queued job ran after the running one');
  }

  // --- Bug 2, race 3: resume during 'pausing' is deferred and honoured
  // once the pause lands, instead of racing it.
  {
    final p = Pump();
    p.queue.add('G');
    p.status['G'] = 'transcribing';
    p.processing = true;
    p.pauseJob('G', 'G'); // user tapped pause
    p.resumeJob('G'); // user tapped resume before pause landed
    check(p.resumePending.contains('G'), 'resume deferred while pausing');
    check(p.status['G'] != 'queued', 'no premature queued status');
    final outcome = await p.runJob('G'); // pause lands
    check(outcome == 'paused', 'pause landed');
    check(p.log.contains('deferred resume honoured for G'),
        'deferred resume honoured by pause handler');
    await exitPump(p);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    check(p.status['G'] == 'done', 'job resumed after deferred resume');
  }

  // --- Bug 2, race 3b: resume tap lands in the tiny window AFTER the
  // pause handler ran but BEFORE the pump unwound (pausing flag still
  // set in that instant, so _resumeJob defers it). The pump-finally
  // head check must honour it — this is the window the first version
  // of the fix missed (its _runJob finally deleted the deferred flag).
  {
    final p = Pump();
    p.queue.add('H');
    p.status['H'] = 'transcribing';
    p.processing = true;
    p.pauseJob('H', 'H');
    final outcome = await p.runJob('H');
    check(outcome == 'paused', 'pause landed (window case)');
    p.pausingJobs.add('H'); // still set in that instant in the real code
    p.resumeJob('H'); // deferred: pause handler already ran
    check(p.resumePending.contains('H'),
        'resume deferred in unwind window');
    await exitPump(p); // pump finally head-check honours it
    await Future<void>.delayed(const Duration(milliseconds: 100));
    check(p.status['H'] == 'done',
        'unwind-window resume honoured by pump finally');
  }

  // --- Bug 1: 20 s chunks split a short video; pause fires mid-chunk and
  // only finished chunks are kept (old 60 s behaviour: 1 chunk, pause
  // never fires during transcription).
  {
    var stop = false;
    final t = FakeChunked(chunkSeconds: 20);
    var chunksDone = 0;
    final run = t.run(
      totalMs: 45000,
      shouldStop: () => stop,
      onChunkDone: () => chunksDone++,
    );
    await Future<void>.delayed(const Duration(milliseconds: 25));
    stop = true; // user taps pause mid-transcription
    await run;
    check(t.paused, 'pause landed during transcription');
    check(t.doneUpTo.length == chunksDone, 'only finished chunks kept');
    check(t.doneUpTo.every((u) => u <= 20000),
        'abandoned 20 s chunk not checkpointed as done');
  }
  {
    // 45 s video: 60 s chunks = 1 uninterruptible chunk; 20 s = 3 chunks.
    int plan(int totalMs, int chunkSeconds) {
      var n = 0;
      for (var s = 0; s * 1000 < totalMs; s += chunkSeconds) {
        n++;
      }
      return n;
    }

    check(plan(45000, 60) == 1, 'old 60 s chunking: single chunk');
    check(plan(45000, 20) == 3, 'new 20 s chunking: three chunks');
  }

  print('ALL $_passed CHECKS PASSED');
}
