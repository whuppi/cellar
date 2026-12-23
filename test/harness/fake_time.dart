/// Fake time for tests whose work lives in Dart.
///
/// A runner that `Cellar` builds reads the system clock, so a fake-time test
/// through `Cellar` may assert only on what fake time controls: timers,
/// pending timers and call order. An outcome the clock decides (age, a
/// believed time, an observation interval) is tested on the runner directly
/// with [FakeAsyncClock].
///
/// [runFakeTime] settles both queues: `FakeAsync`'s own microtask queue and
/// the real microtask queue. dart-lang/sdk#64167 and #40131 make
/// `StreamIterator.cancel()` return the root-zone `Future._nullFuture`, so an
/// `await for` done continuation is scheduled on the real microtask queue,
/// which `flushMicrotasks` alone cannot see. Each settle flushes the fake
/// queue and awaits one [eventLoopTurn] until the fake queue is empty.
library;

import 'dart:async';

import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:fake_async/fake_async.dart';

const bool fakeTimeIsDart2js = bool.fromEnvironment('dart.library.js_util');

/// A [Clock] whose wall and monotonic times are the [FakeAsync] fake elapsed
/// time.
final class FakeAsyncClock implements Clock {
  FakeAsyncClock(this._async, this._start);

  final FakeAsync _async;
  final DateTime _start;

  @override
  DateTime now() => _start.add(_async.elapsed);

  @override
  Duration monotonic() => _async.elapsed;
}

/// The fake clock [runFakeTime] drives.
final class FakeTime {
  FakeTime._(this._async, this._tracker);

  final FakeAsync _async;
  final _TimerTracker _tracker;

  /// The elapsed fake time.
  Duration get elapsed => _async.elapsed;

  /// The timers currently pending in the fake zone.
  List<FakeTimer> get pendingTimers => _async.pendingTimers;

  /// A [Clock] over this fake time, starting at [start].
  FakeAsyncClock clock(DateTime start) => FakeAsyncClock(_async, start);

  /// Advances fake time by [duration], settling both queues after each timer
  /// that fires, and only then advancing to the end of [duration].
  ///
  /// `FakeAsync` fires every timer due at the same fake moment in one call,
  /// so a root-queue continuation scheduled by the first runs after the
  /// second; no current test depends on that order.
  Future<void> elapse(Duration duration) =>
      Zone.root.run(() => _elapse(duration));

  Future<void> _elapse(Duration duration) async {
    final target = _async.elapsed + duration;
    await _settle();
    while (true) {
      final next = _tracker.nextDue(target);
      if (next == null) {
        _async.elapse(target - _async.elapsed);
        await _settle();
        return;
      }
      final due = next._due;
      _async.elapse(
        due > _async.elapsed ? due - _async.elapsed : Duration.zero,
      );
      await _settle();
    }
  }

  Future<void> _settle() async {
    do {
      _async.flushMicrotasks();
      await eventLoopTurn();
    } while (_async.microtaskCount > 0);
    _async.flushMicrotasks();
  }
}

/// The fake zone's timers, ordered by their next due time.
final class _TimerTracker {
  final List<_TrackedTimer> _items = [];
  int _nextId = 0;

  void add(_TrackedTimer timer) {
    timer._id = _nextId++;
    var at = 0;
    while (at < _items.length && _before(_items[at], timer)) {
      at++;
    }
    _items.insert(at, timer);
  }

  bool _before(_TrackedTimer a, _TrackedTimer b) {
    final byDue = a._due.compareTo(b._due);
    return byDue < 0 || (byDue == 0 && a._id < b._id);
  }

  void remove(_TrackedTimer timer) {
    _items.remove(timer);
  }

  void reschedule(_TrackedTimer timer, Duration due) {
    remove(timer);
    timer._due = due;
    add(timer);
  }

  _TrackedTimer? nextDue(Duration target) {
    for (final timer in _items) {
      if (!timer.isActive) continue;
      if (timer._due > target) return null;
      return timer;
    }
    return null;
  }
}

final class _TrackedTimer implements Timer {
  _TrackedTimer(this._inner, this._tracker, this._due);

  final Timer _inner;
  final _TimerTracker _tracker;
  Duration _due;
  int _id = 0;

  @override
  bool get isActive => _inner.isActive;

  @override
  int get tick => _inner.tick;

  @override
  void cancel() {
    _tracker.remove(this);
    _inner.cancel();
  }
}

ZoneSpecification _timerTrackingZone(FakeAsync async, _TimerTracker tracker) =>
    ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        final delay = duration < Duration.zero ? Duration.zero : duration;
        late final _TrackedTimer wrapped;
        final inner = parent.createTimer(zone, duration, () {
          tracker.remove(wrapped);
          callback();
        });
        wrapped = _TrackedTimer(inner, tracker, async.elapsed + delay);
        tracker.add(wrapped);
        return wrapped;
      },
      createPeriodicTimer: (self, parent, zone, period, callback) {
        final step = period < Duration.zero ? Duration.zero : period;
        late final _TrackedTimer wrapped;
        final inner = parent.createPeriodicTimer(zone, period, (Timer _) {
          tracker.reschedule(wrapped, wrapped._due + step);
          callback(wrapped);
        });
        wrapped = _TrackedTimer(inner, tracker, async.elapsed + step);
        tracker.add(wrapped);
        return wrapped;
      },
    );

/// Runs [body] with a fake clock, settling both the fake and real microtask
/// queues until [body] completes.
Future<T> runFakeTime<T>(Future<T> Function(FakeTime time) body) async {
  final async = FakeAsync();
  final tracker = _TimerTracker();
  final time = FakeTime._(async, tracker);
  late Future<T> bodyFuture;
  T? result;
  Object? failure;
  StackTrace? failureStack;
  var done = false;

  async.run((_) {
    final zone = Zone.current.fork(
      specification: _timerTrackingZone(async, tracker),
    );
    bodyFuture = zone.run(() => body(time));
    async.flushMicrotasks();
  });
  unawaited(
    bodyFuture.then(
      (value) {
        result = value;
        done = true;
      },
      onError: (Object error, StackTrace stack) {
        failure = error;
        failureStack = stack;
        done = true;
      },
    ),
  );

  while (!done) {
    async.flushMicrotasks();
    if (done) break;
    await eventLoopTurn();
  }
  async.flushMicrotasks();
  if (failure != null) {
    Error.throwWithStackTrace(failure!, failureStack!);
  }
  return result as T;
}
