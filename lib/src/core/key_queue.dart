import 'dart:async';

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

  /// True when no key or prefix has a body running or waiting.
  bool get isIdle => _lanes.isEmpty && _prefixes.isEmpty;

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
    final waits = <Future<void>>[
      for (final MapEntry(:key, :value) in _lanes.entries)
        if (key.startsWith(prefix)) value.tail,
      for (final held in _prefixes)
        if (held.overlaps(prefix)) held.done.future,
    ];
    final hold = _PrefixHold(prefix);
    _prefixes.add(hold);
    try {
      await Future.wait(waits);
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
    for (final key in sorted) {
      final lane = _lanes.putIfAbsent(key, _Lane.new);
      waits.add(lane.tail);
      final ticket = Completer<void>();
      lane.tail = ticket.future;
      lane.count++;
      tickets[key] = ticket;
      for (final held in _prefixes) {
        if (key.startsWith(held.prefix)) waits.add(held.done.future);
      }
    }
    try {
      await Future.wait(waits);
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
}

final class _PrefixHold {
  _PrefixHold(this.prefix);

  final String prefix;
  final Completer<void> done = Completer<void>();

  bool overlaps(String other) =>
      other.startsWith(prefix) || prefix.startsWith(other);
}
