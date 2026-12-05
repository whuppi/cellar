import 'dart:async';

/// What the chunk layer needs to know about the other instances on the same
/// store: who reads a key, who is filling a generation of it, and whether
/// chunk records of it may be removed now.
///
/// An instance that sees no other (the in-memory form, one per layer) is
/// correct for one instance on a store and for several that never overlap;
/// the Web Locks form makes every window and worker of an origin one group.
abstract interface class ChunkCoordination {
  /// Whether other instances on the same store see what this one holds.
  bool get acrossInstances;

  /// Holds [key] as a reader until the returned function is called. Waits
  /// only while an [alone] body for [key] is running. The returned function
  /// may be called more than once.
  Future<void Function()> holdRead(String key);

  /// Holds [generation] of [key] as its writer until the returned function
  /// is called. Never waits. The returned function may be called more than
  /// once.
  Future<void Function()> holdFill(String key, int generation);

  /// Whether a writer holds [generation] of [key] now.
  Future<bool> isFilling(String key, int generation);

  /// Runs [body] with true while no reader holds [key] and no new one can
  /// start, or at once with false when a reader or another [alone] body has
  /// it. Never waits for a reader. Readers that arrive while [body] runs wait
  /// for it to end.
  Future<T> alone<T>(String key, Future<T> Function(bool alone) body);
}

/// The coordination of the instances that share this one object: counts and
/// sets in memory. Two chunk layers given the same object see each other as
/// two tabs do; two layers with an object each do not.
final class MemoryChunkCoordination implements ChunkCoordination {
  final Map<String, int> _readers = {};
  final Map<String, Completer<void>> _alone = {};
  final Map<String, Map<int, int>> _fills = {};

  @override
  bool get acrossInstances => false;

  @override
  Future<void Function()> holdRead(String key) async {
    for (var running = _alone[key]; running != null; running = _alone[key]) {
      await running.future;
    }

    _readers[key] = (_readers[key] ?? 0) + 1;
    var released = false;
    return () {
      if (released) return;
      released = true;
      final left = _readers[key]! - 1;
      if (left == 0) {
        _readers.remove(key);
      } else {
        _readers[key] = left;
      }
    };
  }

  @override
  Future<void Function()> holdFill(String key, int generation) async {
    final fills = _fills.putIfAbsent(key, () => {});
    fills[generation] = (fills[generation] ?? 0) + 1;
    var released = false;
    return () {
      if (released) return;
      released = true;
      final held = _fills[key]!;
      final left = held[generation]! - 1;
      if (left == 0) {
        held.remove(generation);
        if (held.isEmpty) _fills.remove(key);
      } else {
        held[generation] = left;
      }
    };
  }

  @override
  Future<bool> isFilling(String key, int generation) async =>
      _fills[key]?.containsKey(generation) ?? false;

  @override
  Future<T> alone<T>(String key, Future<T> Function(bool alone) body) async {
    if ((_readers[key] ?? 0) > 0 || _alone.containsKey(key)) return body(false);
    final done = Completer<void>();
    _alone[key] = done;
    try {
      return await body(true);
    } finally {
      _alone.remove(key);
      done.complete();
    }
  }
}
