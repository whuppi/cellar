import 'dart:async';

import 'package:cellar/src/cellar/clear_store.dart';
import 'package:cellar/src/cellar/lifecycle/believed_time.dart';
import 'package:cellar/src/cellar/lifecycle/bucket_ledger.dart';
import 'package:cellar/src/cellar/lifecycle/bucket_records.dart';
import 'package:cellar/src/cellar/lifecycle/eviction.dart';
import 'package:cellar/src/cellar/lifecycle/eviction_pass.dart';
import 'package:cellar/src/cellar/lifecycle/eviction_rules.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_failure.dart';
import 'package:cellar/src/cellar/scope_volumes.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:cellar/src/contract/capabilities/leftover_sweeper.dart';
import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:meta/meta.dart';

/// Background runner that evaluates bucket lifecycle policies and
/// evicts items.
///
/// One runner per `Cellar` instance. Holds a Map of bucket → scope
/// + lifecycle and fires a single periodic timer at the shortest configured
/// `runInterval`.
///
/// ## A pass
///
/// A pass walks one bucket and holds at most the [maxCandidates]
/// oldest objects it may evict, the keys whose eviction failed in this pass,
/// the [maxTouched] keys that changed during the walk, and, with a
/// `Lifecycle.canEvict`, the heads of the objects it asked about. When the
/// runner knows the bucket's
/// size before a walk, the candidates are also only as many as the pass
/// needs to reach its target. Before it deletes an object it looks at it
/// again: an object that was rewritten since the walk saw it is kept.
/// A pass that finds the bucket over its byte limit evicts down to the
/// target (`Lifecycle.evictTo`), and a walk that leaves the bucket above the
/// target is followed by another walk when it passed over objects that may
/// still go. The pass ends when the bucket is at or
/// under the target, when a whole walk deleted nothing, or when eight deletes
/// in a row failed.
///
/// ## Two numbers per bucket
///
/// [knownBytes] is the bucket's size when the runner can prove it equals a
/// walk. [estimatedBytes] is the size as far as the runner can tell: every
/// walk sets it, the backend's reports move it, and only a report that gives
/// no amount (or a walk that saw one arrive) makes it unknown.
/// `Lifecycle.enforceOnWrite` reads the estimate: a limit is not a promise to
/// the byte.
///
/// ## Enforcing on write
///
/// For a bucket with `enforceOnWrite`, a report of a growing write asks for
/// a pass when the estimate is unknown or over the limit. The decision is
/// made inside the report callback with no await and no call of the store;
/// the pass itself starts a microtask later, so a store is never called from
/// inside its own commit.
///
/// Eviction goes on past a victim that fails to delete: it is reported
/// via [onLifecycleError] and SKIPPED for the rest of the pass —
/// one stuck object must not shield everything newer from the size cap.
/// After eight failures of the store in a row the pass stops, and the next one
/// passes over those objects (see `RefusalRun`).
///
/// ## One pass at a time
///
/// A bucket runs one pass at a time. A pass asked for meanwhile marks that
/// one more is wanted; however many ask, one extra pass follows.
/// [dispose] stops every running pass before it returns, and nothing reaches
/// a bucket after that.
class LifecycleRunner {
  /// `clock` injects the device's clocks for tests (a wall time for the age
  /// rule, a monotonic reading for the stamp's interval); `now` alone injects
  /// only the wall time. Production uses the system's. [trustedNow] is the
  /// application's trusted time source, or null when it gave none: with one,
  /// the device's clock never decides an age deletion. [maxCandidates] bounds
  /// a pass's memory.
  LifecycleRunner({
    Clock? clock,
    DateTime Function()? now,
    Future<DateTime?> Function()? trustedNow,
    this.onLifecycleError,
    this.onEvicted,
    this.maxCandidates = 8192,
    this.maxTouched = 1024,
    this.timerStep = const Duration(days: 1),
    this.stateInterval = const Duration(minutes: 5),
    this.stopBound = const Duration(seconds: 5),
  }) : _clock = clock ?? systemClock,
       _now = now ?? (clock ?? systemClock).now,
       _trustedSource = trustedNow,
       assert(maxCandidates > 0),
       assert(maxTouched > 0),
       assert(stateInterval > Duration.zero),
       assert(stopBound > Duration.zero);

  late final BelievedTime _time = BelievedTime(
    trustedSource: _trustedSource,
    clock: _clock,
    now: _now,
    stopped: _stopped,
    onLifecycleError: onLifecycleError,
  );
  late final BucketRecords _records = BucketRecords(
    stopped: _stopped,
    stateInterval: stateInterval,
    timerStep: timerStep,
    onLifecycleError: onLifecycleError,
    exclusive: _exclusive,
  );
  late final EvictionPass _passes = EvictionPass(
    records: _records,
    time: _time,
    trustedSource: _trustedSource,
    now: _now,
    clock: _clock,
    stopped: _stopped,
    maxCandidates: maxCandidates,
    maxTouched: maxTouched,
    onLifecycleError: onLifecycleError,
    onEvicted: onEvicted,
  );

  /// How long [dispose] waits for the work of all buckets together: their
  /// passes, counts, saves and sweeps, after asking them to stop.
  /// A pass checks the stop request before each page and before each delete,
  /// so a pass that is not inside a backend call stops within one page's
  /// listing or one delete's work. Past this bound the pass is stuck in a call
  /// that does not return, and [dispose] throws a `LifecycleStopTimeoutError`
  /// instead of waiting for it.
  ///
  /// The default, 5 seconds, is a choice, not a measurement of a disk or
  /// IndexedDB: on the slow backing of the stored-total battery the longest
  /// single listing took 1.6 ms and the longest single delete 0.8 ms, over
  /// 96,324 listings and 8,156 deletes. A store that is slower than that
  /// should pass a bound of its own.
  final Duration stopBound;

  final Map<String, BucketLedger> _buckets = {};

  /// The clock the runner reads: its wall time for the age rule and its
  /// monotonic reading for the stamp's interval. A test injects one.
  final Clock _clock;

  /// The wall time the age rule reads when no trusted source is given; the
  /// clock's [Clock.now] unless `now` was given.
  final DateTime Function() _now;

  /// The application's trusted time source, or null when it gave none.
  final Future<DateTime?> Function()? _trustedSource;

  /// Completes when [dispose] is asked: a pass waiting for an answer from
  /// [_trustedSource] stops waiting and goes on with what it heard before.
  final Completer<void> _stopped = Completer<void>();

  /// Invoked once per failure of an eviction, a pass, a sweep or a saved
  /// record. Null = failures are silent (still retried next tick).
  final void Function(LifecycleFailure failure)? onLifecycleError;

  /// Invoked once per object this runner deleted, before the bucket's own
  /// `Lifecycle.onEvicted`. The key is unprefixed, as the caller that wrote
  /// it spelled it.
  final void Function(Eviction eviction)? onEvicted;

  /// The most objects a walk keeps as eviction candidates. A walk that knew
  /// the bucket's size before it began keeps no more than the pass needs.
  final int maxCandidates;

  /// The most keys a walk follows that other writers changed while it ran.
  /// A walk that meets more cannot settle its total, and leaves the bucket's
  /// known total as the reports made it.
  final int maxTouched;

  /// The longest delay the runner arms a timer for. A run interval longer
  /// than this is waited out in steps of it: a longer timer may fire at once.
  final Duration timerStep;

  /// How long after the first change since the last save a bucket's record is
  /// saved (see [loadStates]). The timer is armed only when there is a change
  /// to save, and follows [timerStep] like the pass timer.
  final Duration stateInterval;

  Timer? _timer;
  Duration? _interval;
  Duration _left = Duration.zero;
  bool _disposing = false;

  /// Register a bucket. Called by `Cellar` on every bucket; one with no
  /// [lifecycle] has no rules, and the runner counts it and sweeps its
  /// backend's leftovers when that capability is offered. A timer runs only
  /// when a bucket has rules: a pending timer keeps a program alive that has
  /// ended its own work, so without rules the sweep waits for the bucket's
  /// next use (see [_sweepWhenDue]).
  void register(String name, StorageScope scope, Lifecycle? lifecycle) {
    _buckets[name]?.stopListening?.call();
    _buckets[name]?.stateTimer?.cancel();
    _buckets[name]?.scope.writeStamp = null;
    final bucket = BucketLedger(name, scope, lifecycle)
      ..sweptAt = _clock.monotonic();
    bucket.stopListening = scope.storedBytes?.listen(
      (report) => _onReport(bucket, report),
    );
    bucket.writers = scope.backend.capabilities.otherWriters;
    scope
      ..writeStamp = (() => _time.stampForWrite(bucket))
      ..agesByStoreDate = _trustedSource == null;
    _buckets[name] = bucket;
    _restartTimer();
  }

  /// The stored bytes of the registered bucket [name] when the runner knows
  /// them, else null. A pass makes them known when its walk could settle every
  /// write that ran beside it; after that the backend's reports keep them, and
  /// a report that gives no amount makes them unknown until the next pass. A
  /// bucket whose backend reports nothing is never known.
  ///
  /// The answer is as of this instance's last look at the backend: it cannot
  /// ask whether another instance has written since. [countBytes] asks.
  int? knownBytes(String name) => _buckets[name]?.known;

  /// The stored bytes of the registered bucket [name] as far as the runner
  /// can tell, else null. Equal to [knownBytes] when that is not null. A
  /// walk that could not settle one deleted key leaves it off by at most that
  /// key's size. It is null before the first walk when no saved record gave it,
  /// after a report that gives
  /// no amount, and when the walk that last counted the bucket saw one
  /// arrive. A bucket whose backend reports nothing has none.
  int? estimatedBytes(String name) => _buckets[name]?.estimate;

  /// The most entries any walk of this runner held as eviction candidates at
  /// once.
  @visibleForTesting
  int get largestCandidateSet => _passes.largest;

  /// Completes when no pass is running or asked for on any bucket.
  @visibleForTesting
  Future<void> get idle async {
    while (true) {
      final running = <Future<void>>[
        for (final bucket in _buckets.values)
          if (bucket.busy) bucket.jobs.last.future,
      ];
      if (running.isEmpty) return;
      await Future.wait(running);
    }
  }

  void _onReport(BucketLedger bucket, StoredBytesReport report) {
    _sweepWhenDue(bucket);
    switch (report) {
      case StoredBytesChanged():
        bucket.open.remove(report.key);
        final change = report.after - report.before;
        final known = bucket.known;
        if (known != null) bucket.known = known + change;
        final estimate = bucket.estimate;
        if (estimate != null) bucket.estimate = estimate + change;
        bucket.walk?.changed(report);
        if ((bucket.estimate ?? 0) < 0 || (bucket.known ?? 0) < 0) {
          // No store holds fewer than no bytes: another instance wrote what
          // this one was not told of, so the count is wrong.
          bucket.known = null;
          bucket.estimate = null;
          bucket.walk?.spoiled = true;
        }
        if (change != 0) _records.changed(bucket);
        if (change > 0) _enforce(bucket);
      case StoredBytesChanging():
        bucket.open[report.key] = report.before;
        bucket.walk?.changing(report);
      case StoredBytesUnknown():
        bucket.open.removeWhere((key, _) => key.startsWith(report.prefix));
        bucket.known = null;
        bucket.estimate = null;
        bucket.walk?.spoiled = true;
        bucket.walk?.unknownSeen = true;
        _records.changed(bucket);
    }
  }

  /// The application read [key] of the registered bucket [name]: sets its
  /// mark when the bucket's order is `EvictionOrder.unreadFirst`. Synchronous,
  /// and stores nothing itself.
  void noteRead(String name, String key) {
    final bucket = _buckets[name];
    if (bucket == null || _disposing) return;
    _sweepWhenDue(bucket);
    if (bucket.marks?.mark(key) ?? false) _records.changed(bucket);
  }

  /// Loads the saved record of every bucket that keeps one: the marks and the
  /// bytes evicted since their last turn as they were, and the size and the
  /// object count as the runner's estimate only, never as the known total.
  /// A record that does not parse is treated as absent: the bucket starts as if
  /// it had none. A read that fails goes to [onLifecycleError], and the next
  /// pass reads the record again; only a store that another instance holds
  /// ends the open with its error. Then it starts one pass for each bucket with
  /// a rule, which the open does not wait for. Called by `Cellar.open` after
  /// the clears.
  Future<void> loadStates() async {
    for (final bucket in _buckets.values.toList()) {
      if (!bucket.keepsState) continue;
      if (_disposing) return;
      await _records.load(bucket);
    }
    if (_disposing) return;
    // Each bucket with a rule gets one pass shortly after open, which is the
    // first observation of this run. Open is not held for it.
    for (final bucket in _buckets.values.toList()) {
      if (bucket.lifecycle?.hasRules ?? false) {
        final pass = _openPass(bucket);
        _openPasses.add(pass);
        unawaited(pass.whenComplete(() => _openPasses.remove(pass)));
      }
    }
  }

  /// The open passes still running; a test waits for them with
  /// [passesIdle].
  final Set<Future<void>> _openPasses = {};

  /// Completes when the passes that open started have ended.
  @visibleForTesting
  Future<void> get passesIdle => Future.wait(_openPasses.toList());

  Future<void> _openPass(BucketLedger bucket) async {
    try {
      await _exclusive(
        bucket,
        () => _passes.run(bucket, _passes.rulesOf(bucket)),
      );
    } catch (error, stack) {
      tell(
        () => onLifecycleError?.call(
          LifecycleFailure(
            bucket: bucket.name,
            error: error,
            stackTrace: stack,
          ),
        ),
      );
    }
  }

  /// After a write that grew [bucket]: asks for a pass when the bucket keeps
  /// its size within a limit as writes happen and may now be over it. No
  /// await, no call of the store: a write that leaves the bucket within its
  /// limit costs nothing.
  void _enforce(BucketLedger bucket) {
    final lifecycle = bucket.lifecycle;
    if (lifecycle == null || !lifecycle.enforceOnWrite || _disposing) return;
    final estimate = bucket.estimate;
    if (estimate == null || estimate > lifecycle.maxBytes!) _ask(bucket);
  }

  /// Asks for a pass that no caller waits for. A pass asked for while one
  /// runs becomes the bucket's one extra pass, whoever else asked for it. A
  /// failure goes to [onLifecycleError] with no key, once per pass.
  void _ask(BucketLedger bucket) {
    void failed(Object error, StackTrace stack) {
      tell(
        () => onLifecycleError?.call(
          LifecycleFailure(
            bucket: bucket.name,
            error: error,
            stackTrace: stack,
          ),
        ),
      );
    }

    if (bucket.busy) {
      if (bucket.extra != null) return;
      final extra = bucket.extra = Completer<void>();
      unawaited(extra.future.then<void>((_) {}, onError: failed));
      return;
    }
    // The pass starts a microtask later: the report that asked for it comes
    // from inside the store's own commit, which a listing must not enter.
    unawaited(
      _exclusive(bucket, () async {
        await Future<void>.value();
        return _passes.run(bucket, _passes.rulesOf(bucket), writesOnly: true);
      }).then<void>((_) {}, onError: failed),
    );
  }

  /// Stop the timers, wait until the queue of every bucket is empty, its last
  /// job being the save of a record that changed since its last save, and clear
  /// state. Waits at most [stopBound], for all buckets together. Called by
  /// `Cellar.dispose`; once it returns, no call of a bucket begins.
  Future<void> dispose() async {
    _disposing = true;
    if (!_stopped.isCompleted) _stopped.complete();
    _timer?.cancel();
    _timer = null;
    for (final bucket in _buckets.values) {
      bucket.stopListening?.call();
      bucket.stopListening = null;
      bucket.scope.writeStamp = null;
    }
    for (final bucket in _buckets.values) {
      bucket.extra?.complete();
      bucket.extra = null;
    }
    for (final bucket in _buckets.values) {
      bucket.stateTimer?.cancel();
      bucket.stateTimer = null;
    }
    // The backends are not disposed yet: the last chance to save what changed
    // since the last record. Every other way into a bucket's queue is closed
    // since `_disposing` and `_stopped` were set, so this save is behind every
    // job of the bucket and nothing comes behind it: a queue that is empty here
    // stays empty. That holds for one bucket as for many, in whatever order
    // their passes end, since an entry leaves the queue only when its last call
    // of the store has ended.
    for (final bucket in _buckets.values) {
      unawaited(_records.saveLast(bucket));
    }
    // One bound for all of it: the queues and the sweeps of every bucket are
    // waited for together, so the wait does not grow with their number.
    LifecycleStopTimeoutError? stuck;
    final work = [
      for (final bucket in _buckets.values) _emptied(bucket),
      for (final bucket in _buckets.values) ?bucket.sweeping,
    ];
    if (work.isNotEmpty) {
      await Future.wait(work).timeout(
        stopBound,
        onTimeout: () {
          stuck = _abandon();
          return const [];
        },
      );
    }
    _buckets.clear();
    if (stuck case final error?) throw error;
  }

  /// Completes when the queue of [bucket] is empty.
  Future<void> _emptied(BucketLedger bucket) async {
    while (bucket.busy) {
      await bucket.jobs.first.future;
    }
  }

  /// Gives up on the work that outlived the bound of [dispose]: a job behind a
  /// stuck one begins no call of the store when its turn comes, and a job under
  /// way none after the one it is in. Answers the error that names the first
  /// bucket, in the order they were registered, whose queue is not empty, and
  /// when all are, the first whose sweep still runs.
  LifecycleStopTimeoutError? _abandon() {
    LifecycleStopTimeoutError? first;
    void stuck(BucketLedger bucket, String step) =>
        first ??= LifecycleStopTimeoutError(
          bucket: bucket.name,
          step: step,
          bound: stopBound,
        );
    for (final bucket in _buckets.values) {
      if (!bucket.busy) continue;
      bucket.abandoned = true;
      stuck(bucket, bucket.step);
    }
    for (final bucket in _buckets.values) {
      if (bucket.sweeping != null) stuck(bucket, 'sweeping the leftovers');
    }
    return first;
  }

  /// Run one pass for the registered bucket [name] and complete when it has
  /// ended. A pass already running on that bucket makes this one wait for
  /// one extra pass, shared with every other caller that asks meanwhile.
  /// Rethrows what fails the pass.
  ///
  /// [fromTimer] is set only by the interval timer; it is the one pass that may
  /// move the bucket's stamp after a full interval (see [EvictionPass.run]).
  Future<void> evaluate(String name, {bool fromTimer = false}) {
    if (_disposing) return Future<void>.error(_disposed());
    final bucket = _buckets[name];
    if (bucket == null) return Future<void>.value();
    if (bucket.busy) {
      bucket.extraFromCaller = true;
      if (fromTimer) bucket.extraFromTimer = true;
      return (bucket.extra ??= Completer<void>()).future;
    }
    return _exclusive(
      bucket,
      () => _passes.run(bucket, _passes.rulesOf(bucket), fromTimer: fromTimer),
    );
  }

  /// Run a pass for every registered bucket that has an age or size rule,
  /// one after another. Rethrows the first failure.
  Future<void> evaluateAll() async {
    for (final name in _buckets.keys.toList()) {
      final lifecycle = _buckets[name]?.lifecycle;
      if (lifecycle == null) continue;
      if (lifecycle.maxBytes == null && lifecycle.maxAge == null) continue;
      await evaluate(name);
    }
  }

  /// Evict the oldest objects of the registered bucket [name] until it holds
  /// at most [bytes] stored bytes, or until nothing more may be evicted.
  /// Answers the stored bytes it holds afterwards. Waits for a running pass.
  Future<int> shrinkTo(String name, int bytes) async {
    if (_disposing) throw _disposed();
    final bucket = _buckets[name];
    if (bucket == null) return 0;
    return _exclusive(
      bucket,
      () => _passes.run(
        bucket,
        EvictionRules(bytes, null, EvictionReason.shrinkTo),
      ),
    );
  }

  /// The stored bytes of the registered bucket [name]: [knownBytes] when the
  /// runner has it and no other instance has committed since it was proven
  /// (one question to the backend), else what a walk that evicts nothing
  /// counts. The walk is a pass of its own, after any pass running now, and
  /// settles the bucket's known and estimated bytes like any walk. Throws a
  /// `StateError` once the runner is disposing.
  Future<int> countBytes(String name) async {
    if (_disposing) throw _disposed();
    final bucket = _buckets[name];
    if (bucket == null) return 0;
    return _exclusive(bucket, () async {
      final writers = bucket.writers;
      if (bucket.known != null &&
          writers != null &&
          !_disposing &&
          await writers.commitToken() != bucket.commitToken) {
        bucket.known = null;
      }
      return bucket.known ??
          await _passes.run(
            bucket,
            EvictionRules(null, null, EvictionReason.maxBytes),
          );
    });
  }

  /// Run clearOnOpen across all buckets whose lifecycle requests it.
  /// Called by `Cellar.open` before any user calls happen.
  Future<void> runClearOnOpen() async {
    for (final p in _buckets.values.toList()) {
      // A dispose that ends the open does not wait for the call it is held in:
      // nothing more is cleared once that call has come back.
      if (_disposing) return;
      if (p.lifecycle?.clearOnOpen ?? false) {
        // A clear at open removes what this cellar can name. The store may
        // hold the objects of other cellars, under other prefixes.
        if (p.scope.keyPrefix == null) {
          await clearStore(p.scope.backend, stopped: () => _disposing);
        } else {
          await p.scope.deletePrefix('');
          if (_disposing) return;
          await p.scope.deleteVolumesUnder('', stopped: () => _disposing);
        }
      }
    }
  }

  /// The least time between two sweeps of a bucket's leftovers while no timer
  /// runs. The same as [Lifecycle]'s default interval.
  static const Duration _sweepInterval = Duration(hours: 1);

  /// Sweeps the leftovers of [bucket] beside the use that is on its way, when
  /// no timer does it and the last sweep, or the opening, is [_sweepInterval]
  /// ago.
  void _sweepWhenDue(BucketLedger bucket) {
    if (_timer != null || _disposing) return;
    final now = _clock.monotonic();
    if (now - bucket.sweptAt < _sweepInterval) return;
    bucket.sweptAt = now;
    unawaited(_sweepLeftovers(bucket));
  }

  /// Sweeps the leftovers of [bucket], unless a sweep of it still runs: on a
  /// slow store sweeps started beside each other would only wait for one
  /// another, and everything else of the bucket for them.
  Future<void> _sweepLeftovers(BucketLedger bucket) {
    final leftovers = bucket.scope.backend.capabilities.leftovers;
    if (leftovers == null || _disposing || bucket.sweeping != null) {
      return Future<void>.value();
    }
    final sweep = _sweepOnce(bucket, leftovers);
    bucket.sweeping = sweep;
    return sweep.whenComplete(() => bucket.sweeping = null);
  }

  Future<void> _sweepOnce(
    BucketLedger bucket,
    LeftoverSweeper leftovers,
  ) async {
    try {
      final deletionNow = (await _time.of(bucket)).time;
      // A dispose that began while the time was asked ends the sweep here.
      if (_disposing) return;
      await leftovers.sweep(deletionNow: deletionNow);
    } catch (e, stack) {
      tell(
        () => onLifecycleError?.call(
          LifecycleFailure(bucket: bucket.name, error: e, stackTrace: stack),
        ),
      );
    }
  }

  void _restartTimer() {
    _timer?.cancel();
    _timer = null;

    Duration? shortest;
    for (final p in _buckets.values) {
      final lifecycle = p.lifecycle;
      if (lifecycle == null || !lifecycle.hasRules) continue;
      final candidate = lifecycle.runInterval;
      if (shortest == null || candidate < shortest) shortest = candidate;
    }
    if (shortest == null) return;

    _interval = shortest;
    _left = shortest;
    _arm();
  }

  /// Arms a one-shot timer for the smaller of [timerStep] and what is left of
  /// the interval; when the whole interval has passed it ticks and starts the
  /// interval again.
  void _arm() {
    final delay = _left < timerStep ? _left : timerStep;
    _timer = Timer(delay, () {
      if (_disposing) return;
      _left -= delay;
      if (_left <= Duration.zero) {
        _left = _interval!;
        unawaited(_tick());
      }
      _arm();
    });
  }

  Future<void> _tick() async {
    for (final name in _buckets.keys.toList()) {
      if (_disposing) return;
      final bucket = _buckets[name];
      if (bucket == null) continue;
      await _sweepLeftovers(bucket);
      final lifecycle = bucket.lifecycle;
      if (lifecycle == null) continue;
      if (lifecycle.maxBytes == null && lifecycle.maxAge == null) continue;
      try {
        await evaluate(name, fromTimer: true);
      } catch (e, stack) {
        // The pass itself failed (listing errored, backend down). Report
        // and move to the next bucket; this one retries next tick. A dispose
        // that began meanwhile is not a failure.
        if (!_disposing) {
          tell(
            () => onLifecycleError?.call(
              LifecycleFailure(bucket: name, error: e, stackTrace: stack),
            ),
          );
        }
      }
    }
  }

  /// Runs [job] as the only job of [bucket], after every one asked for before
  /// it. When the job ends, the one extra pass that was asked for meanwhile
  /// joins the queue.
  Future<T> _exclusive<T>(BucketLedger bucket, Future<T> Function() job) async {
    final before = bucket.busy ? bucket.jobs.last.future : null;
    final done = Completer<void>();
    bucket.jobs.add(done);
    try {
      if (before != null) await before;
      bucket.step = 'starting';
      return await job();
    } finally {
      // Each job waits for the one before it, so this one is the first.
      bucket.jobs.removeFirst();
      done.complete();
      _startExtra(bucket);
    }
  }

  void _startExtra(BucketLedger bucket) {
    final extra = bucket.extra;
    if (extra == null) return;
    final writesOnly = !bucket.extraFromCaller;
    final fromTimer = bucket.extraFromTimer;
    bucket.extra = null;
    bucket.extraFromCaller = false;
    bucket.extraFromTimer = false;
    if (_disposing) {
      extra.complete();
      return;
    }
    unawaited(
      _exclusive(
        bucket,
        () => _passes.run(
          bucket,
          _passes.rulesOf(bucket),
          writesOnly: writesOnly,
          fromTimer: fromTimer,
        ),
      ).then((_) => extra.complete(), onError: extra.completeError),
    );
  }

  /// The currently-active timer interval, for diagnostics. Null if no
  /// bucket has rules.
  Duration? get currentInterval => _interval;

  static StateError _disposed() =>
      StateError('the lifecycle runner is disposed');
}

/// Completes when the passes that open started have ended. Internal to the
/// package, for a facade that hands the runner to tests.
Future<void> lifecycleRunnerOpenPassesIdle(LifecycleRunner runner) =>
    runner.passesIdle;
