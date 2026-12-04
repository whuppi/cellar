import 'dart:async';

import 'package:cellar/src/cellar/lifecycle.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:cellar/src/core/list_page.dart';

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
  }) : assert(pageSize > 0),
       assert(maxCandidates > 0),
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

  Timer? _timer;
  Duration? _interval;
  bool _closing = false;

  /// Register a bucket for lifecycle evaluation. Called by `Cellar`
  /// on each bucket that has a non-null [Lifecycle].
  void register(String name, StorageScope scope, Lifecycle lifecycle) {
    _buckets[name] = _Bucket(name, scope, lifecycle);
    _restartTimer();
  }

  /// Stop the timer, wait for every running pass to stop, and clear state.
  /// Called by `Cellar.close`; once it returns, no call reaches a bucket.
  Future<void> close() async {
    _closing = true;
    _timer?.cancel();
    _timer = null;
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
    _timer = Timer.periodic(shortest, (_) => _tick());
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
  Future<int> _pass(_Bucket bucket, _Rules rules) async {
    final failed = <String>{};
    final maxAge = rules.maxAge;
    final cutoff = maxAge == null ? null : _now().toUtc().subtract(maxAge);
    final limit = rules.byteLimit;
    var total = 0;

    while (true) {
      if (_closing) return total;
      final candidates = limit == null ? null : _Candidates(maxCandidates);
      var removed = false;
      total = 0;
      String? cursor;
      do {
        if (_closing) return total;
        final page = await bucket.scope.listPage(
          '',
          cursor: cursor,
          limit: pageSize,
        );
        for (final entry in page.entries) {
          total += entry.storedBytes;
          if (failed.contains(entry.key)) continue;
          final aged = cutoff != null && entry.lastModified.isBefore(cutoff);
          if (aged) {
            if (_closing) return total;
            if (!await _mayEvict(bucket, entry)) continue;
            if (await _evict(bucket, entry, EvictionReason.maxAge, failed)) {
              total -= entry.storedBytes;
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

      if (limit == null) return total;
      while (total > limit && candidates!.isNotEmpty) {
        if (_closing) return total;
        final victim = candidates.takeOldest();
        if (await _evict(bucket, victim, rules.byteReason, failed)) {
          total -= victim.storedBytes;
          removed = true;
        }
      }
      if (total <= limit || !removed) return total;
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
    Set<String> failed,
  ) async {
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
}
