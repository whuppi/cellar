import 'dart:async';

import 'package:meta/meta.dart';

/// A serial queue per key: bodies for one key run one at a time, in the order
/// [run] or [runAll] was called; bodies for different keys do not wait for
/// each other. [runPrefix] holds every key that begins with a prefix.
///
/// Not reentrant: a body that asks for a key its caller holds waits for its
/// own caller and never finishes. Code built on the queue is structured so no
/// path does.
final class KeyQueue {
  final Map<String, _Lane> _lanes = {};
  final List<_PrefixHold> _prefixes = [];
  final Map<String, List<_WaitingFor>> _waitingFor = {};

  /// True when no key or prefix has a body running or waiting.
  bool get isIdle => _lanes.isEmpty && _prefixes.isEmpty;

  /// Completes when at least [count] jobs wait on [key]'s lane behind a held
  /// job. Only the tests call it.
  @visibleForTesting
  Future<void> whenWaiting(String key, int count) {
    if (count < 1) {
      throw ArgumentError.value(count, 'count', 'must be at least 1');
    }
    if ((_lanes[key]?.waiting ?? 0) >= count) return Future<void>.value();
    final waiter = _WaitingFor(count);
    (_waitingFor[key] ??= []).add(waiter);
    return waiter.completer.future;
  }

  void _signalWaiting(String key) {
    final waiters = _waitingFor[key];
    if (waiters == null) return;
    final waiting = _lanes[key]?.waiting ?? 0;
    waiters.removeWhere((waiter) {
      if (waiting < waiter.count) return false;
      if (!waiter.completer.isCompleted) waiter.completer.complete();
      return true;
    });
    if (waiters.isEmpty) _waitingFor.remove(key);
  }

  /// Runs [body] once every earlier body of [key] has finished. An error of
  /// [body] reaches this caller only; the key is released either way.
  Future<T> run<T>(String key, Future<T> Function() body) => _hold([key], body);

  /// Runs [body] holding every one of [keys] (a key named twice counts once).
  /// The keys are taken in code-unit order, so two calls with overlapping
  /// sets can never wait on each other.
  Future<T> runAll<T>(Iterable<String> keys, Future<T> Function() body) =>
      _hold(keys.toSet().toList()..sort(), body);

  /// Runs [body] holding every key that begins with [prefix] (a raw string
  /// prefix; the empty one is every key). It waits for each body running or
  /// waiting on such a key, and for each earlier prefix that begins with
  /// [prefix] or that [prefix] begins with; every later call that names such
  /// a key or prefix waits for it.
  Future<T> runPrefix<T>(String prefix, Future<T> Function() body) async {
    // Everything is joined in this one synchronous step, as in [_hold].
    final waits = <Future<void>>[];
    final waited = <_Lane>[];
    for (final MapEntry(:key, :value) in _lanes.entries) {
      if (!key.startsWith(prefix)) continue;
      waits.add(value.tail);
      value.waiting++;
      waited.add(value);
      _signalWaiting(key);
    }
    for (final held in _prefixes) {
      if (held.overlaps(prefix)) waits.add(held.done.future);
    }
    final hold = _PrefixHold(prefix);
    _prefixes.add(hold);
    try {
      try {
        await Future.wait(waits);
      } finally {
        for (final lane in waited) {
          lane.waiting--;
        }
      }
      return await body();
    } finally {
      _prefixes.remove(hold);
      hold.done.complete();
    }
  }

  Future<T> _hold<T>(List<String> sorted, Future<T> Function() body) async {
    // Every lane is joined in this one synchronous step, so the order of two
    // calls is the same on every key they share.
    final waits = <Future<void>>[];
    final tickets = <String, Completer<void>>{};
    final waited = <_Lane>[];
    for (final key in sorted) {
      final lane = _lanes.putIfAbsent(key, _Lane.new);
      final waitsBehind =
          lane.count > 0 ||
          _prefixes.any((held) => key.startsWith(held.prefix));
      waits.add(lane.tail);
      final ticket = Completer<void>();
      lane.tail = ticket.future;
      lane.count++;
      if (waitsBehind) {
        lane.waiting++;
        waited.add(lane);
        _signalWaiting(key);
      }
      tickets[key] = ticket;
      for (final held in _prefixes) {
        if (key.startsWith(held.prefix)) waits.add(held.done.future);
      }
    }
    try {
      try {
        await Future.wait(waits);
      } finally {
        for (final lane in waited) {
          lane.waiting--;
        }
      }
      return await body();
    } finally {
      for (final MapEntry(:key, value: ticket) in tickets.entries) {
        final lane = _lanes[key]!;
        if (--lane.count == 0) _lanes.remove(key);
        ticket.complete();
      }
    }
  }
}

final class _Lane {
  Future<void> tail = Future<void>.value();
  int count = 0;
  int waiting = 0;
}

/// Completes when at least [count] jobs wait on [key]'s lane of [queue].
/// Internal to the package, for a facade that hands the queue to tests.
Future<void> keyQueueWhenWaiting(KeyQueue queue, String key, int count) =>
    queue.whenWaiting(key, count);

final class _WaitingFor {
  _WaitingFor(this.count);

  final int count;
  final Completer<void> completer = Completer<void>();
}

final class _PrefixHold {
  _PrefixHold(this.prefix);

  final String prefix;
  final Completer<void> done = Completer<void>();

  bool overlaps(String other) =>
      other.startsWith(prefix) || prefix.startsWith(other);
}
