import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/cellar/bucket_state.dart';
import 'package:cellar/src/cellar/eviction_marks.dart';
import 'package:cellar/src/cellar/lifecycle.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:cellar/src/core/list_page.dart';
import 'package:cellar/src/core/other_writers.dart';
import 'package:cellar/src/core/stored_bytes.dart';
import 'package:meta/meta.dart';

/// Callback for eviction failures. [key] is the victim that could not be
/// deleted, or null when the bucket pass itself failed (e.g. the
/// listing errored). Without an observer, a permanently failing delete
/// retries forever with zero visibility.
typedef EvictionErrorCallback =
    void Function(String bucket, String? key, Object error);

/// Background runner that evaluates bucket lifecycle policies and
/// evicts items.
///
/// One runner per `Cellar` instance. Holds a Map of bucket → scope
/// + lifecycle and fires a single periodic timer at the shortest configured
/// `runInterval`.
///
/// ## A pass
///
/// A pass walks one bucket in pages of [pageSize] and never holds more than
/// one page, the [maxCandidates] oldest objects it may evict, and the keys
/// whose eviction failed in this pass. When the runner knows the bucket's
/// size before a walk, the candidates are also only as many as the pass
/// needs to reach its target. Before it deletes an object it looks at it
/// again: an object that was rewritten since the walk saw it is kept.
/// A pass that finds the bucket over its byte limit evicts down to the
/// target (`Lifecycle.evictTo`), and a walk that leaves the bucket above the
/// target is followed by another walk. The pass ends when the bucket is at or
/// under the target, or a whole walk removed nothing.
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
/// Eviction is best-effort and resilient: a victim that fails to delete
/// is reported via [onEvictionError] and SKIPPED for the rest of the pass —
/// one stuck object must not shield everything newer from the size cap.
///
/// ## One pass at a time
///
/// A bucket runs one pass at a time. A pass asked for meanwhile marks that
/// one more is wanted; however many ask, one extra pass follows.
/// [close] stops every running pass before it returns, and nothing reaches
/// a bucket after that.
class LifecycleRunner {
  /// [now] injects the clock for age-eviction tests; production uses the
  /// real one. [pageSize] and [maxCandidates] bound a pass's memory.
  LifecycleRunner({
    DateTime Function() now = DateTime.now,
    this.onEvictionError,
    this.onEvicted,
    this.pageSize = 256,
    this.maxCandidates = 8192,
    this.maxTouched = 1024,
    this.timerStep = const Duration(days: 1),
    this.stateInterval = const Duration(minutes: 5),
  }) : assert(pageSize > 0),
       assert(maxCandidates > 0),
       assert(maxTouched > 0),
       assert(stateInterval > Duration.zero),
       _now = now;

  final Map<String, _Bucket> _buckets = {};

  /// Injectable clock — age eviction is testable at exact boundaries
  /// without real waits.
  final DateTime Function() _now;

  /// Invoked once per eviction failure. Null = failures are silent
  /// (still retried next tick).
  final EvictionErrorCallback? onEvictionError;

  /// Invoked once per object this runner deleted, before the bucket's own
  /// `Lifecycle.onEvicted`. The key is unprefixed, as the caller that wrote
  /// it spelled it.
  final void Function(String bucket, ObjectEntry entry, EvictionReason reason)?
  onEvicted;

  /// Objects asked for in one listing request.
  final int pageSize;

  /// The most objects a walk keeps as eviction candidates. A walk that knew
  /// the bucket's size before it began keeps no more than the pass needs.
  final int maxCandidates;

  /// The most keys a walk follows that other writers changed while it ran.
  /// A walk that meets more cannot settle its total, and leaves the bucket's
  /// known total as the reports made it.
  final int maxTouched;

  /// The longest delay the runner arms a timer for. A run interval longer
  /// than this is waited out in steps of it: a browser fires a timer of more
  /// than 2^31 - 1 milliseconds at once.
  final Duration timerStep;

  /// How long after the first change since the last save a bucket's record is
  /// saved (see [loadStates]). The timer is armed only when there is a change
  /// to save, and follows [timerStep] like the pass timer.
  final Duration stateInterval;

  Timer? _timer;
  Duration? _interval;
  Duration _left = Duration.zero;
  bool _closing = false;

  /// Register a bucket. Called by `Cellar` on every bucket; one with no
  /// [lifecycle] has no rules and no timer, and the runner only counts it.
  void register(String name, StorageScope scope, Lifecycle? lifecycle) {
    _buckets[name]?.stopListening?.call();
    _buckets[name]?.stopSeeing?.call();
    _buckets[name]?.stateTimer?.cancel();
    final bucket = _Bucket(name, scope, lifecycle);
    bucket.stopListening = scope.storedBytes?.listen(
      (report) => _onReport(bucket, report),
    );
    bucket.writers = scope.otherWriters;
    bucket.stopSeeing = bucket.writers?.listen(() => _onSeen(bucket));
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
  /// key's size. It is null before the first walk, after a report that gives
  /// no amount, and when the walk that last counted the bucket saw one
  /// arrive. A bucket whose backend reports nothing has none.
  int? estimatedBytes(String name) => _buckets[name]?.estimate;

  /// The most entries any walk of this runner held as eviction candidates at
  /// once.
  @visibleForTesting
  int get largestCandidateSet => _largestCandidateSet;
  int _largestCandidateSet = 0;

  /// Completes when no pass is running or asked for on any bucket.
  @visibleForTesting
  Future<void> get idle async {
    while (true) {
      final running = <Future<void>>[
        for (final bucket in _buckets.values) ?bucket.active,
      ];
      if (running.isEmpty) return;
      await Future.wait(running);
    }
  }

  /// A commit of this instance found that another instance has committed
  /// since this one last looked: what the reports of this instance say is no
  /// longer the whole of the bucket. The estimate stays, as the best number
  /// there is; the walk that runs is not exact.
  void _onSeen(_Bucket bucket) {
    bucket.known = null;
    bucket.others = true;
    bucket.walk?.spoiled = true;
  }

  void _onReport(_Bucket bucket, StoredBytesReport report) {
    switch (report) {
      case StoredBytesChanged():
        bucket.open.remove(report.key);
        final change = report.after - report.before;
        final known = bucket.known;
        if (known != null) bucket.known = known + change;
        final estimate = bucket.estimate;
        if (estimate != null) bucket.estimate = estimate + change;
        bucket.walk?.changed(report);
        if (change != 0) _changed(bucket);
        if (change > 0) {
          bucket.grown += change;
          _enforce(bucket);
        }
      case StoredBytesChanging():
        bucket.open[report.key] = report.before;
        bucket.walk?.changing(report);
      case StoredBytesUnknown():
        bucket.open.removeWhere((key, _) => key.startsWith(report.prefix));
        bucket.known = null;
        bucket.estimate = null;
        bucket.walk?.spoiled = true;
        bucket.walk?.unknownSeen = true;
        _changed(bucket);
    }
  }

  /// The application read [key] of the registered bucket [name]: sets its
  /// mark when the bucket's order is `EvictionOrder.unreadFirst`. Synchronous,
  /// stores nothing and calls no store.
  void noteRead(String name, String key) {
    final bucket = _buckets[name];
    if (bucket == null || _closing) return;
    if (bucket.marks?.mark(key) ?? false) _changed(bucket);
  }

  /// The bucket's record has something new to save: asks for the save timer
  /// when none is armed or running, and when the bucket keeps a record. A
  /// runner that is closing keeps the change for its last save and arms
  /// nothing.
  void _changed(_Bucket bucket) {
    if (!bucket.keepsState) return;
    bucket.dirty = true;
    if (_closing || bucket.stateTimer != null || bucket.saving) return;
    bucket.stateLeft = stateInterval;
    _armState(bucket);
  }

  void _armState(_Bucket bucket) {
    final delay = bucket.stateLeft < timerStep ? bucket.stateLeft : timerStep;
    bucket.stateTimer = Timer(delay, () {
      bucket.stateTimer = null;
      if (_closing) return;
      bucket.stateLeft -= delay;
      if (bucket.stateLeft > Duration.zero) {
        _armState(bucket);
        return;
      }
      unawaited(_save(bucket));
    });
  }

  /// Loads the saved record of every bucket that keeps one: the marks and the
  /// bytes evicted since their last turn as they were, and the size and the
  /// object count as the runner's estimate only, never as the known total.
  /// A record that cannot be read or does not parse is ignored; the bucket
  /// starts as if it had none, and a read that fails goes to
  /// [onEvictionError]. Called by `Cellar.open` after the wipes.
  Future<void> loadStates() async {
    for (final bucket in _buckets.values.toList()) {
      if (!bucket.keepsState) continue;
      try {
        final bytes = await bucket.scope.readState();
        final state = bytes == null ? null : BucketState.parse(bytes);
        if (state == null) continue;
        final marks = bucket.marks;
        if (marks != null && state.bits != 0) {
          marks.load(state.bits, state.current, state.previous);
          marks.turnBytes = state.turnBytes;
        }
        bucket.estimate = state.estimate;
        bucket.objects = state.objects;
      } catch (error) {
        onEvictionError?.call(bucket.name, null, error);
      }
    }
  }

  /// Saves the bucket's record as the bucket's own exclusive job, when it
  /// changed. A failure goes to [onEvictionError] and leaves the record
  /// changed: the next change asks again.
  Future<void> _save(_Bucket bucket) async {
    if (!bucket.dirty) return;
    try {
      await _exclusive(bucket, () async {
        if (!bucket.dirty) return;
        bucket.saving = true;
        bucket.dirty = false;
        try {
          await bucket.scope.writeState(_stateOf(bucket).toBytes());
        } catch (_) {
          bucket.dirty = true;
          rethrow;
        } finally {
          bucket.saving = false;
        }
      });
    } catch (error) {
      onEvictionError?.call(bucket.name, null, error);
      return;
    }
    if (bucket.dirty) _changed(bucket);
  }

  BucketState _stateOf(_Bucket bucket) {
    final marks = bucket.marks;
    return BucketState(
      bits: marks?.bits ?? 0,
      current: marks?.currentBytes ?? Uint8List(0),
      previous: marks?.previousBytes ?? Uint8List(0),
      turnBytes: marks?.turnBytes ?? 0,
      estimate: bucket.estimate,
      objects: bucket.objects,
    );
  }

  /// After a write that grew [bucket]: asks for a pass when the bucket keeps
  /// its size within a limit as writes happen and may now be over it. No
  /// await, no call of the store: a write that leaves the bucket within its
  /// limit costs nothing.
  void _enforce(_Bucket bucket) {
    final lifecycle = bucket.lifecycle;
    if (lifecycle == null || !lifecycle.enforceOnWrite || _closing) return;
    final assumed = bucket.assumed;
    if (assumed == null || assumed > lifecycle.maxBytes!) _ask(bucket);
  }

  /// Asks for a pass that no caller waits for. A pass asked for while one
  /// runs becomes the bucket's one extra pass, whoever else asked for it. A
  /// failure goes to [onEvictionError] with no key, once per pass.
  void _ask(_Bucket bucket) {
    void failed(Object error) {
      onEvictionError?.call(bucket.name, null, error);
    }

    if (bucket.active != null) {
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
        return _pass(bucket, _rulesOf(bucket), writesOnly: true);
      }).then<void>((_) {}, onError: failed),
    );
  }

  /// Stop the timers, wait for every running pass to stop, save the record of
  /// each bucket that changed since its last save, and clear state. Called by
  /// `Cellar.close`; once it returns, no call reaches a bucket.
  Future<void> close() async {
    _closing = true;
    _timer?.cancel();
    _timer = null;
    for (final bucket in _buckets.values) {
      bucket.stopListening?.call();
      bucket.stopListening = null;
      bucket.stopSeeing?.call();
      bucket.stopSeeing = null;
    }
    for (final bucket in _buckets.values) {
      bucket.extra?.complete();
      bucket.extra = null;
    }
    for (final bucket in _buckets.values) {
      bucket.stateTimer?.cancel();
      bucket.stateTimer = null;
    }
    for (final bucket in _buckets.values) {
      while (bucket.active != null) {
        await bucket.active;
      }
    }
    // Every pass and save has ended and the backends are not disposed yet:
    // the last chance to save what changed since the last record.
    for (final bucket in _buckets.values) {
      await _save(bucket);
    }
    _buckets.clear();
  }

  /// Run one pass for the registered bucket [name] and complete when it has
  /// ended. A pass already running on that bucket makes this one wait for
  /// one extra pass, shared with every other caller that asks meanwhile.
  /// Rethrows what fails the pass.
  Future<void> evaluate(String name) {
    final bucket = _buckets[name];
    if (bucket == null || _closing) return Future<void>.value();
    if (bucket.active != null) {
      bucket.extraFromCaller = true;
      return (bucket.extra ??= Completer<void>()).future;
    }
    return _exclusive(bucket, () => _pass(bucket, _rulesOf(bucket)));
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
    final bucket = _buckets[name];
    if (bucket == null || _closing) return 0;
    return _exclusive(
      bucket,
      () => _pass(bucket, _Rules(bytes, null, EvictionReason.shrinkTo)),
    );
  }

  /// The stored bytes of the registered bucket [name]: [knownBytes] when the
  /// runner has it and no other instance has committed since it was proven
  /// (one question to the backend), else what a walk that evicts nothing
  /// counts. The walk is a pass of its own, after any pass running now, and
  /// settles the bucket's known and estimated bytes like any walk. Answers 0
  /// once the runner is closing.
  Future<int> countBytes(String name) async {
    final bucket = _buckets[name];
    if (bucket == null || _closing) return 0;
    return _exclusive(bucket, () async {
      final writers = bucket.writers;
      if (bucket.known != null &&
          writers != null &&
          await writers.mark() != bucket.mark) {
        bucket.known = null;
        bucket.others = true;
      }
      return bucket.known ??
          await _pass(bucket, _Rules(null, null, EvictionReason.maxBytes));
    });
  }

  /// Run wipeOnOpen across all buckets whose lifecycle requests it.
  /// Called by `Cellar.open` before any user calls happen.
  Future<void> runWipeOnOpen() async {
    for (final p in _buckets.values) {
      if (p.lifecycle?.wipeOnOpen ?? false) {
        await p.scope.deletePrefix('');
      }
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
      if (_closing) return;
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
      final lifecycle = _buckets[name]?.lifecycle;
      if (lifecycle == null) continue;
      if (lifecycle.maxBytes == null && lifecycle.maxAge == null) continue;
      try {
        await evaluate(name);
      } catch (e) {
        // The pass itself failed (listing errored, backend down). Report
        // and move to the next bucket; this one retries next tick.
        onEvictionError?.call(name, null, e);
      }
    }
  }

  _Rules _rulesOf(_Bucket bucket) {
    final lifecycle = bucket.lifecycle;
    final maxBytes = lifecycle?.maxBytes;
    int? target;
    if (maxBytes != null) {
      final gap = lifecycle!.enforceOnWrite ? maxBytes ~/ 10 : 0;
      target = lifecycle.evictTo ?? maxBytes - gap;
    }
    return _Rules(
      maxBytes,
      lifecycle?.maxAge,
      EvictionReason.maxBytes,
      target: target,
    );
  }

  /// Runs [job] as the only pass of [bucket], after any pass running now.
  /// When the job ends, the one extra pass that was asked for meanwhile
  /// starts.
  Future<T> _exclusive<T>(_Bucket bucket, Future<T> Function() job) async {
    while (bucket.active != null) {
      await bucket.active;
    }
    final done = Completer<void>();
    bucket.active = done.future;
    try {
      return await job();
    } finally {
      bucket.active = null;
      done.complete();
      _startExtra(bucket);
    }
  }

  void _startExtra(_Bucket bucket) {
    final extra = bucket.extra;
    if (extra == null) return;
    final writesOnly = !bucket.extraFromCaller;
    bucket.extra = null;
    bucket.extraFromCaller = false;
    if (_closing) {
      extra.complete();
      return;
    }
    unawaited(
      _exclusive(
        bucket,
        () => _pass(bucket, _rulesOf(bucket), writesOnly: writesOnly),
      ).then((_) => extra.complete(), onError: extra.completeError),
    );
  }

  /// One pass. Answers the stored bytes the bucket held when the pass
  /// ended.
  ///
  /// Every loop is bounded: a walk ends when the backend's cursor does, and
  /// the pages of one walk are at most the bucket's objects; a walk repeats
  /// only after it removed at least one object, or failed to delete one that
  /// the next walk then skips, so the walks are at most the objects the
  /// bucket held at the start plus one, when nothing else writes; the
  /// candidates evicted after a walk are at most [maxCandidates]. A walk that
  /// skipped marked objects and left the bucket over its target adds one more
  /// walk after turning the marks, at most twice in a pass: the second turn
  /// makes the rest of the pass ignore marks, so each pass has at most two
  /// walks of this kind and no walk that skips an object after them.
  ///
  /// Each walk settles the bucket's known total, when the backend reports
  /// (see [_Walk]): the reports that arrive while pages are read are folded
  /// in at the walk's end. The evictions after a walk are ordinary reports.
  Future<int> _pass(
    _Bucket bucket,
    _Rules rules, {
    bool writesOnly = false,
  }) async {
    if (writesOnly) {
      // Only writes asked for this pass: when the bucket is within its limit
      // by the estimate, there is nothing to look for.
      final assumed = bucket.assumed;
      final limit = rules.byteLimit;
      if (assumed != null && limit != null && assumed <= limit) {
        return bucket.estimate!;
      }
    }
    final failed = <String>{};
    final maxAge = rules.maxAge;
    final cutoff = maxAge == null ? null : _now().toUtc().subtract(maxAge);
    final limit = rules.byteLimit;
    final target = rules.target;
    final reports = bucket.stopListening != null;
    var estimate = 0;
    var walked = false;
    var evicting = false;
    var turns = 0;
    var ignoreMarks = false;
    // The turnover of the bucket's marks, whatever pass evicts the bytes: its
    // own target (`Lifecycle.evictTo`, else `maxBytes` less the gap of
    // `enforceOnWrite`), or, with no `maxBytes`, the stored bytes it held when
    // this pass began: the estimate before the walk, else the walk's total.
    final bucketTarget = bucket.lifecycle?.maxBytes == null
        ? null
        : _rulesOf(bucket).target;
    int? began = bucket.estimate;

    // The reports keep the bucket's own numbers current beside the pass; the
    // local count follows only what this pass removes.
    int current() =>
        bucket.known ?? (reports ? bucket.estimate : null) ?? estimate;

    while (true) {
      if (_closing) return current();
      // What the pass must still free to reach its target, when the size is
      // known before the walk: never less than one byte, so a stale estimate
      // still leaves the oldest object to evict and the next walk corrects it.
      final basis = reports ? bucket.estimate : (walked ? estimate : null);
      final need = basis == null || target == null
          ? null
          : max(1, basis - target);
      final candidates = limit == null
          ? null
          : EvictionCandidates(maxCandidates, need: need);
      final failedBefore = failed.length;
      final marks = ignoreMarks ? null : bucket.marks;
      var skipped = false;
      var seen = 0;
      var removed = false;
      // What other instances have committed so far, and every commit of
      // theirs that was counted is visible to the pages below.
      final writers = bucket.writers;
      final markBefore = writers == null ? null : await writers.mark();
      await writers?.settle();
      if (_closing) return current();
      // A commit whose notice came before the walk may show its change to a
      // page of the walk before it reports: its key is followed from the start.
      final walk = _Walk(maxTouched)..follow(bucket.open);
      bucket.walk = walk;
      try {
        String? cursor;
        do {
          if (_closing) return current();
          final page = await bucket.scope.listPage(
            '',
            cursor: cursor,
            limit: pageSize,
          );
          for (final entry in page.entries) {
            walk.met(entry);
            seen++;
            if (failed.contains(entry.key)) continue;
            final aged = cutoff != null && entry.lastModified.isBefore(cutoff);
            if (aged) {
              if (_closing) return current();
              if (!await _mayEvict(bucket, entry)) continue;
              if (await _evict(
                bucket,
                entry,
                EvictionReason.maxAge,
                failed,
                walk: reports ? walk : null,
              )) {
                // With reports the delete's own report takes it off the sum.
                if (!reports) walk.sum -= entry.storedBytes;
                removed = true;
              }
            } else if (candidates != null) {
              if (marks != null && marks.isMarked(entry.key)) {
                // Read lately: not offered, and `canEvict` is not asked.
                skipped = true;
              } else if (candidates.wouldTake(entry) &&
                  await _mayEvict(bucket, entry)) {
                candidates.add(entry);
              }
            }
          }
          cursor = page.cursor;
        } while (cursor != null);
        // Reports that arrive during this await still reach the walk.
        final markAfter = writers == null ? null : await writers.mark();
        // No await from here to the end of the block: no report can arrive
        // between.
        estimate = walk.total;
        walked = true;
        began ??= estimate;
        bucket.grown = 0;
        if (reports) {
          final alone = markBefore == markAfter;
          if (walk.isExact && alone) {
            bucket.known = estimate;
            bucket.mark = markBefore;
            bucket.others = false;
          } else if (!alone) {
            // An instance that is not this one wrote beside the walk.
            bucket.known = null;
            bucket.others = true;
          }
          // A walk that saw a report without an amount may have counted what
          // is gone; any other inexact walk is off by one deleted key at most.
          final before = bucket.estimate;
          bucket.estimate =
              bucket.known ?? (walk.unknownSeen ? null : estimate);
          if (bucket.estimate != before) _changed(bucket);
        }
        _walked(bucket, seen);
        _largestCandidateSet = max(
          _largestCandidateSet,
          candidates?.largestHeld ?? 0,
        );
      } finally {
        bucket.walk = null;
      }
      candidates?.finish();

      if (limit == null || target == null) return current();
      if (current() > limit) evicting = true;
      if (!evicting) return current();
      while (current() > target && candidates!.isNotEmpty) {
        if (_closing) return current();
        final victim = candidates.takeOldest();
        if (await _evict(bucket, victim, rules.byteReason, failed)) {
          estimate -= victim.storedBytes;
          removed = true;
          _evictedForSize(
            bucket,
            victim.storedBytes,
            max(1, bucketTarget ?? began),
          );
        }
      }
      if (current() <= target) return current();
      // Every candidate has been tried and the bucket is still over its
      // target, with objects held back by their marks: age the marks, and
      // walk again. After the second turn nothing from before the pass is
      // marked, and the rest of the pass ignores marks, so a mark never holds
      // the bucket over its limit.
      if (skipped && turns < 2) {
        turns++;
        if (turns == 2) ignoreMarks = true;
        marks!.turn();
        _changed(bucket);
        continue;
      }
      // The walk held every candidate it needed, and what is above the target
      // now was written while the pass ran: a pass does not chase a writer
      // once the bucket is within its limit.
      if (current() <= limit && !candidates!.leftOutByCapacity) {
        return current();
      }
      // A walk that left no candidate out and skipped no marked object
      // offered every object that may be evicted, and each has been tried:
      // another walk finds nothing. (A walk that skipped marked objects
      // turned the marks above and never reaches here, unless the marks are
      // ignored already.)
      if (!candidates!.leftOutByCapacity && !candidates.leftOutByNeed) {
        return current();
      }
      // Candidates that were left out because older ones seemed enough may
      // be needed when those could not be deleted: a failure is skipped from
      // now on, so each such walk moves the pass on.
      final blocked = candidates.leftOutByNeed && failed.length > failedBefore;
      if (!removed && !blocked) return current();
    }
  }

  /// A walk of [bucket] met [objects] objects: the marks take their size from
  /// the count, and the record keeps the count.
  void _walked(_Bucket bucket, int objects) {
    if (bucket.objects != objects) {
      bucket.objects = objects;
      _changed(bucket);
    }
    if (bucket.marks?.resizeFor(objects) ?? false) _changed(bucket);
  }

  /// A pass evicted [bytes] stored bytes of [bucket] for size: when that makes
  /// the bytes evicted since the last turn reach [turnAt], the marks turn.
  void _evictedForSize(_Bucket bucket, int bytes, int turnAt) {
    final marks = bucket.marks;
    if (marks == null) return;
    marks.turnBytes += bytes;
    if (marks.turnBytes >= turnAt) marks.turn();
    _changed(bucket);
  }

  Future<bool> _mayEvict(_Bucket bucket, ObjectEntry entry) async {
    final canEvict = bucket.lifecycle?.canEvict;
    if (canEvict == null) return true;
    return await canEvict(entry);
  }

  /// Deletes [entry] unless it changed since the walk saw it. True when the
  /// object is no longer in the bucket (deleted here, or gone already).
  Future<bool> _evict(
    _Bucket bucket,
    ObjectEntry entry,
    EvictionReason reason,
    Set<String> failed, {
    _Walk? walk,
  }) async {
    // Inside a walk the reports of this head and delete are the walk's own:
    // they settle the entry the walk already counted.
    walk?.holdOwn(entry);
    try {
      if (_closing) return false;
      final current = await bucket.scope.head(entry.key);
      if (current == null) return true;
      if (current.lastModified != entry.lastModified) return false;
      if (_closing) return false;
      await bucket.scope.delete(entry.key);
    } catch (e) {
      failed.add(entry.key);
      onEvictionError?.call(bucket.name, entry.key, e);
      return false;
    } finally {
      walk?.releaseOwn();
    }
    onEvicted?.call(bucket.name, entry, reason);
    try {
      bucket.lifecycle?.onEvicted?.call(bucket.name, entry, reason);
    } catch (e) {
      onEvictionError?.call(bucket.name, entry.key, e);
    }
    return true;
  }

  /// The currently-active timer interval, for diagnostics. Null if no
  /// bucket has rules.
  Duration? get currentInterval => _interval;
}

/// What one pass enforces: a stored-bytes limit with the reason its victims
/// carry, the size a pass that finds the bucket over the limit evicts down to
/// (the limit when [target] is null), and an age limit.
class _Rules {
  _Rules(this.byteLimit, this.maxAge, this.byteReason, {int? target})
    : target = target ?? byteLimit;
  final int? byteLimit;
  final int? target;
  final Duration? maxAge;
  final EvictionReason byteReason;
}

/// The oldest objects a walk has seen that may be evicted, ordered by
/// `(lastModified, key)`; never more than [capacity], and, when [need] is
/// set, no entry that the older ones already cover: the entries older than
/// the newest one held sum to less than [need] bytes.
///
/// While a walk offers entries, the set is a binary max-heap whose top is the
/// newest entry held, so an offer costs a logarithm of the entries held, not
/// a move of them. [finish] sorts what is left once, and [takeOldest] then
/// answers them oldest first.
@visibleForTesting
class EvictionCandidates {
  /// Candidates of at most [capacity] entries, cut by [need] when it is set.
  EvictionCandidates(this.capacity, {this.need});

  /// The most entries held.
  final int capacity;

  /// The stored bytes the pass must free, or null when it does not know.
  final int? need;

  final List<ObjectEntry> _items = [];
  int _bytes = 0;
  bool _sorted = false;
  int _next = 0;

  /// The most entries held at once, before the need bound trimmed them.
  int largestHeld = 0;

  /// An entry was left out only because older ones covered [need]. The pass
  /// takes a walk of failed deletes as a reason to walk again then.
  bool leftOutByNeed = false;

  /// An entry was left out because [capacity] entries were held already.
  bool leftOutByCapacity = false;

  /// Whether [takeOldest] has an entry to give.
  bool get isNotEmpty => _next < _items.length;

  static int _compare(ObjectEntry a, ObjectEntry b) {
    final byTime = a.lastModified.compareTo(b.lastModified);
    return byTime != 0 ? byTime : a.key.compareTo(b.key);
  }

  /// Whether [entry] belongs among the oldest the pass needs: it is older
  /// than the newest held, or there is room and the entries held do not cover
  /// [need] yet.
  bool wouldTake(ObjectEntry entry) {
    assert(!_sorted, 'the set was finished');
    if (_items.isEmpty || _compare(entry, _items.first) < 0) return true;
    if (_items.length >= capacity) {
      leftOutByCapacity = true;
      return false;
    }
    final need = this.need;
    if (need != null && _bytes >= need) {
      leftOutByNeed = true;
      return false;
    }
    return true;
  }

  /// Offers [entry]: it is kept unless it is among the newest of more than
  /// [capacity] entries, or the older ones cover [need] without it.
  void add(ObjectEntry entry) {
    assert(!_sorted, 'the set was finished');
    _items.add(entry);
    _siftUp(_items.length - 1);
    _bytes += entry.storedBytes;
    if (_items.length > capacity) {
      _dropNewest();
      leftOutByCapacity = true;
    }
    largestHeld = max(largestHeld, _items.length);
    final need = this.need;
    if (need == null) return;
    while (_items.length > 1 && _bytes - _items.first.storedBytes >= need) {
      _dropNewest();
      leftOutByNeed = true;
    }
  }

  /// Ends the offers: sorts the entries held, oldest first, for [takeOldest].
  void finish() {
    _items.sort(_compare);
    _sorted = true;
  }

  /// The oldest entry left. Call [finish] first.
  ObjectEntry takeOldest() {
    assert(_sorted, 'finish the set before taking from it');
    return _items[_next++];
  }

  void _dropNewest() {
    final newest = _items.first;
    final last = _items.removeLast();
    if (_items.isNotEmpty) {
      _items[0] = last;
      _siftDown(0);
    }
    _bytes -= newest.storedBytes;
  }

  void _siftUp(int index) {
    final entry = _items[index];
    var child = index;
    while (child > 0) {
      final parent = (child - 1) >> 1;
      if (_compare(_items[parent], entry) >= 0) break;
      _items[child] = _items[parent];
      child = parent;
    }
    _items[child] = entry;
  }

  void _siftDown(int index) {
    final entry = _items[index];
    var parent = index;
    while (true) {
      var child = 2 * parent + 1;
      if (child >= _items.length) break;
      if (child + 1 < _items.length &&
          _compare(_items[child + 1], _items[child]) > 0) {
        child++;
      }
      if (_compare(_items[child], entry) <= 0) break;
      _items[parent] = _items[child];
      parent = child;
    }
    _items[parent] = entry;
  }
}

class _Bucket {
  _Bucket(this.name, this.scope, this.lifecycle)
    : marks = lifecycle?.order == EvictionOrder.unreadFirst
          ? EvictionMarks()
          : null,
      keepsState =
          lifecycle != null &&
          !lifecycle.wipeOnOpen &&
          (lifecycle.order == EvictionOrder.unreadFirst ||
              lifecycle.enforceOnWrite);
  final String name;
  final StorageScope scope;

  /// Null for a bucket with no policy: the runner only counts it.
  final Lifecycle? lifecycle;

  /// The marks of a bucket with `EvictionOrder.unreadFirst`, else null.
  final EvictionMarks? marks;

  /// Whether the bucket saves a record: it has marks or `enforceOnWrite`, and
  /// does not wipe on open.
  final bool keepsState;

  /// The objects the last walk of the bucket met, or null before one (or from
  /// the loaded record).
  int? objects;

  /// Something in the record changed since the last save.
  bool dirty = false;

  /// A save is writing the record.
  bool saving = false;

  /// The armed save timer, and what is left of [LifecycleRunner.stateInterval]
  /// when it is armed in steps.
  Timer? stateTimer;
  Duration stateLeft = Duration.zero;

  /// Completes, never with an error, when the running pass ends. Null when
  /// no pass runs.
  Future<void>? active;

  /// Set while one more pass is wanted after the running one.
  Completer<void>? extra;

  /// Whether a caller (not only writes) wants [extra]: it then runs whole.
  bool extraFromCaller = false;

  /// The stored bytes of the bucket when the runner knows them.
  int? known;

  /// The stored bytes of the bucket as far as the runner can tell; equal to
  /// [known] when that is set.
  int? estimate;

  /// Stops the listener of the scope's stored-bytes reports; null when the
  /// scope offers none.
  void Function()? stopListening;

  /// What the scope's backend knows of other instances on the store, or null.
  OtherWriters? writers;

  /// Stops the listener of [writers]; null when there is none.
  void Function()? stopSeeing;

  /// The backend's mark at which [known] was proven. Another instance has
  /// written since when the backend's mark is different now.
  int? mark;

  /// Another instance was seen since the last exact walk.
  bool others = false;

  /// The stored bytes this instance's own writes added since the last walk,
  /// never counting what they took away.
  int grown = 0;

  /// The size the bucket's limit is held against: the estimate, and once
  /// another instance was seen, the estimate plus the growth of this
  /// instance since its last walk, as if the other had grown the bucket as
  /// much. Null when there is no estimate.
  int? get assumed {
    final estimate = this.estimate;
    if (estimate == null) return null;
    return others ? estimate + grown : estimate;
  }

  /// The walk of the running pass, while it reads pages.
  _Walk? walk;

  /// The keys with a notice no report has closed yet, and their `before`.
  final Map<String, int> open = {};
}

/// The count of one walk of a bucket, kept beside the writes that run while
/// it reads pages.
///
/// A listing is unordered and its cursor opaque, so the walk cannot ask
/// whether it has passed a key. Instead it counts every key it meets that no
/// report has named, takes the size of a named key from the reports, and
/// settles each named key at the end: [total] is exact except when [spoiled]
/// or when a key that existed was deleted before the walk met it again, which
/// the walk cannot tell from a key it counted before the delete.
class _Walk {
  _Walk(this.maxTouched);

  final int maxTouched;

  /// Stored bytes of the keys the walk met before any report named them.
  int sum = 0;

  /// An amount was not measured, or more keys were named than [maxTouched].
  bool spoiled = false;

  /// A report that gives no amount arrived while the walk ran.
  bool unknownSeen = false;

  final Map<String, _Touch> _touched = {};
  String? _ownKey;
  int _ownCounted = 0;

  /// The walk met [entry].
  void met(ObjectEntry entry) {
    final touch = _touched[entry.key];
    if (touch != null) {
      touch.metAfter = true;
    } else {
      sum += entry.storedBytes;
    }
  }

  /// The runner is about to delete [entry], which the walk counted: the
  /// reports of its key adjust [sum] directly. A key some report already
  /// named is settled at the end like any other.
  void holdOwn(ObjectEntry entry) {
    if (_touched.containsKey(entry.key)) return;
    _ownKey = entry.key;
    _ownCounted = entry.storedBytes;
  }

  void releaseOwn() => _ownKey = null;

  /// Follows the keys of [open], notices that no report has closed yet.
  void follow(Map<String, int> open) {
    for (final MapEntry(:key, :value) in open.entries) {
      final touch = _touch(key, value);
      if (touch != null) touch.pending = true;
    }
  }

  /// A mutation of the key is about to commit: from now on the walk takes the
  /// key's size from the reports, before any listing can show the change.
  void changing(StoredBytesChanging report) {
    if (report.key == _ownKey) return;
    final touch = _touch(report.key, report.before);
    if (touch != null) touch.pending = true;
  }

  void changed(StoredBytesChanged report) {
    if (report.key == _ownKey) {
      sum += report.after - _ownCounted;
      _ownCounted = report.after;
      return;
    }
    final touch = _touch(report.key, report.before);
    if (touch == null) return;
    touch.pending = false;
    touch.after = report.after;
    if (report.after == 0 && !touch.metAfter) touch.wasGone = true;
  }

  /// The record of [key], made with [firstBefore] when there is none; null
  /// (and the walk is spoiled) when [maxTouched] keys are followed already.
  _Touch? _touch(String key, int firstBefore) {
    final touch = _touched[key];
    if (touch != null) return touch;
    if (_touched.length >= maxTouched) {
      spoiled = true;
      return null;
    }
    return _touched[key] = _Touch(firstBefore);
  }

  /// The bytes the bucket holds, as far as the walk and the reports say.
  int get total {
    var total = sum;
    for (final touch in _touched.values) {
      total += touch.after - (touch.metAfter ? 0 : touch.firstBefore);
    }
    return total;
  }

  /// Whether [total] is the bucket's size: not spoiled, and no key that
  /// existed was deleted without the walk meeting it afterwards.
  bool get isExact =>
      !spoiled &&
      !_touched.values.any(
        (touch) =>
            touch.pending ||
            (!touch.metAfter && touch.firstBefore > 0 && touch.wasGone),
      );
}

/// What the reports of one key said during a walk.
class _Touch {
  _Touch(this.firstBefore) : after = firstBefore;

  final int firstBefore;
  int after;
  bool metAfter = false;
  bool wasGone = false;

  /// A notice for the key is open: its commit has not said what it did.
  bool pending = false;
}
