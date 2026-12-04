import 'dart:async';

/// A serial queue per key: bodies for one key run one at a time, in the order
/// [run] or [runAll] was called; bodies for different keys do not wait for
/// each other.
///
/// Not reentrant: a body that asks for a key its caller holds waits for its
/// own caller and never finishes. Code built on the queue is structured so no
/// path does.
final class KeyQueue {
  final Map<String, _Lane> _lanes = {};

  /// True when no key has a body running or waiting.
  bool get isIdle => _lanes.isEmpty;

  /// Runs [body] once every earlier body of [key] has finished. An error of
  /// [body] reaches this caller only; the key is released either way.
  Future<T> run<T>(String key, Future<T> Function() body) => _hold([key], body);

  /// Runs [body] holding every one of [keys] (a key named twice counts once).
  /// The keys are taken in code-unit order, so two calls with overlapping
  /// sets can never wait on each other.
  Future<T> runAll<T>(Iterable<String> keys, Future<T> Function() body) =>
      _hold(keys.toSet().toList()..sort(), body);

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
