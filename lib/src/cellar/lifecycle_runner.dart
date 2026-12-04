import 'dart:async';

import 'package:cellar/src/cellar/lifecycle.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:cellar/src/core/list_page.dart';
import 'package:cellar/src/core/stored_bytes.dart';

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
/// whose eviction failed in this pass. Before it deletes an object it looks
/// at it again: an object that was rewritten since the walk saw it is kept.
/// A walk that leaves the bucket over its byte limit is followed by another
/// walk, and the pass ends when the bucket is within the limit or a whole
/// walk removed nothing.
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
    this.maxCandidates = 1024,
    this.maxTouched = 1024,
    this.timerStep = const Duration(days: 1),
  }) : assert(pageSize > 0),
       assert(maxCandidates > 0),
       assert(maxTouched > 0),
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

  /// The most objects a walk keeps as eviction candidates.
  final int maxCandidates;

  /// The most keys a walk follows that other writers changed while it ran.
  /// A walk that meets more cannot settle its total, and leaves the bucket's
  /// known total as the reports made it.
  final int maxTouched;

  /// The longest delay the runner arms a timer for. A run interval longer
  /// than this is waited out in steps of it: a browser fires a timer of more
  /// than 2^31 - 1 milliseconds at once.
  final Duration timerStep;

  Timer? _timer;
  Duration? _interval;
  Duration _left = Duration.zero;
  bool _closing = false;

  /// Register a bucket for lifecycle evaluation. Called by `Cellar`
  /// on each bucket that has a non-null [Lifecycle].
  void register(String name, StorageScope scope, Lifecycle lifecycle) {
    _buckets[name]?.stopListening?.call();
    final bucket = _Bucket(name, scope, lifecycle);
    bucket.stopListening = scope.storedBytes?.listen(
      (report) => _onReport(bucket, report),
    );
    _buckets[name] = bucket;
    _restartTimer();
  }

  /// The stored bytes of the registered bucket [name] when the runner knows
  /// them, else null. A pass makes them known when its walk could settle every
  /// write that ran beside it; after that the backend's reports keep them, and
  /// a report that gives no amount makes them unknown until the next pass. A
  /// bucket whose backend reports nothing is never known.
  int? knownBytes(String name) => _buckets[name]?.known;

  void _onReport(_Bucket bucket, StoredBytesReport report) {
    switch (report) {
      case StoredBytesChanged():
        bucket.open.remove(report.key);
        final known = bucket.known;
        if (known != null) bucket.known = known + report.after - report.before;
        bucket.walk?.changed(report);
      case StoredBytesChanging():
        bucket.open[report.key] = report.before;
        bucket.walk?.changing(report);
      case StoredBytesUnknown():
        bucket.open.removeWhere((key, _) => key.startsWith(report.prefix));
        bucket.known = null;
        bucket.walk?.spoiled = true;
    }
  }

  /// Stop the timer, wait for every running pass to stop, and clear state.
  /// Called by `Cellar.close`; once it returns, no call reaches a bucket.
  Future<void> close() async {
    _closing = true;
    _timer?.cancel();
    _timer = null;
    for (final bucket in _buckets.values) {
      bucket.stopListening?.call();
      bucket.stopListening = null;
    }
    for (final bucket in _buckets.values) {
      bucket.extra?.complete();
      bucket.extra = null;
    }
    for (final bucket in _buckets.values) {
      while (bucket.active != null) {
        await bucket.active;
      }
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

  /// Run wipeOnOpen across all buckets whose lifecycle requests it.
  /// Called by `Cellar.open` before any user calls happen.
  Future<void> runWipeOnOpen() async {
    for (final p in _buckets.values) {
      if (p.lifecycle.wipeOnOpen) {
        await p.scope.deletePrefix('');
      }
    }
  }

  void _restartTimer() {
    _timer?.cancel();
    _timer = null;

    Duration? shortest;
    for (final p in _buckets.values) {
      if (!p.lifecycle.hasRules) continue;
      final candidate = p.lifecycle.runInterval;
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

  _Rules _rulesOf(_Bucket bucket) => _Rules(
    bucket.lifecycle.maxBytes,
    bucket.lifecycle.maxAge,
    EvictionReason.maxBytes,
  );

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
    bucket.extra = null;
    if (_closing) {
      extra.complete();
      return;
    }
    unawaited(
      _exclusive(
        bucket,
        () => _pass(bucket, _rulesOf(bucket)),
      ).then((_) => extra.complete(), onError: extra.completeError),
    );
  }

  /// One pass. Answers the stored bytes the bucket held when the pass
  /// ended.
  ///
  /// Every loop is bounded: a walk ends when the backend's cursor does, and
  /// the pages of one walk are at most the bucket's objects; a walk repeats
  /// only after it removed at least one object, so the walks are at most the
  /// objects the bucket held at the start plus one, when nothing else writes;
  /// the candidates evicted after a walk are at most [maxCandidates].
  ///
  /// Each walk settles the bucket's known total, when the backend reports
  /// (see [_Walk]): the reports that arrive while pages are read are folded
  /// in at the walk's end. The evictions after a walk are ordinary reports.
  Future<int> _pass(_Bucket bucket, _Rules rules) async {
    final failed = <String>{};
    final maxAge = rules.maxAge;
    final cutoff = maxAge == null ? null : _now().toUtc().subtract(maxAge);
    final limit = rules.byteLimit;
    final reports = bucket.stopListening != null;
    var estimate = 0;

    int current() => bucket.known ?? estimate;

    while (true) {
      if (_closing) return current();
      final candidates = limit == null ? null : _Candidates(maxCandidates);
      var removed = false;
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
            } else if (candidates != null &&
                candidates.wouldTake(entry) &&
                await _mayEvict(bucket, entry)) {
              candidates.add(entry);
            }
          }
          cursor = page.cursor;
        } while (cursor != null);
        // No await from the last page to here: no report can arrive between.
        estimate = walk.total;
        if (reports && walk.isExact) bucket.known = estimate;
      } finally {
        bucket.walk = null;
      }

      if (limit == null) return current();
      while (current() > limit && candidates!.isNotEmpty) {
        if (_closing) return current();
        final victim = candidates.takeOldest();
        if (await _evict(bucket, victim, rules.byteReason, failed)) {
          estimate -= victim.storedBytes;
          removed = true;
        }
      }
      if (current() <= limit || !removed) return current();
    }
  }

  Future<bool> _mayEvict(_Bucket bucket, ObjectEntry entry) async {
    final canEvict = bucket.lifecycle.canEvict;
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
      bucket.lifecycle.onEvicted?.call(bucket.name, entry, reason);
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
/// carry, and an age limit.
class _Rules {
  _Rules(this.byteLimit, this.maxAge, this.byteReason);
  final int? byteLimit;
  final Duration? maxAge;
  final EvictionReason byteReason;
}

/// The oldest objects a walk has seen that may be evicted, ordered by
/// `(lastModified, key)`; never more than [capacity].
class _Candidates {
  _Candidates(this.capacity);

  final int capacity;
  final List<ObjectEntry> _sorted = [];

  bool get isNotEmpty => _sorted.isNotEmpty;

  static int _compare(ObjectEntry a, ObjectEntry b) {
    final byTime = a.lastModified.compareTo(b.lastModified);
    return byTime != 0 ? byTime : a.key.compareTo(b.key);
  }

  /// Whether [entry] belongs among the oldest: there is room, or it is older
  /// than the newest held.
  bool wouldTake(ObjectEntry entry) =>
      _sorted.length < capacity || _compare(entry, _sorted.last) < 0;

  void add(ObjectEntry entry) {
    var low = 0;
    var high = _sorted.length;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (_compare(_sorted[mid], entry) < 0) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    _sorted.insert(low, entry);
    if (_sorted.length > capacity) _sorted.removeLast();
  }

  ObjectEntry takeOldest() => _sorted.removeAt(0);
}

class _Bucket {
  _Bucket(this.name, this.scope, this.lifecycle);
  final String name;
  final StorageScope scope;
  final Lifecycle lifecycle;

  /// Completes, never with an error, when the running pass ends. Null when
  /// no pass runs.
  Future<void>? active;

  /// Set while one more pass is wanted after the running one.
  Completer<void>? extra;

  /// The stored bytes of the bucket when the runner knows them.
  int? known;

  /// Stops the listener of the scope's stored-bytes reports; null when the
  /// scope offers none.
  void Function()? stopListening;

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
