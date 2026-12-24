import 'dart:async';
import 'dart:collection';

import 'package:cellar/backend.dart';

/// Key locks with reader-writer rules, for stores that live in one isolate:
/// one table per store, shared by every instance that holds the same object.
/// A shared hold runs with other shared holds, an exclusive hold is alone, and
/// a take that waits is granted in arrival order when the holds before it end.
/// A waiting take that outlasts [lockWait] throws `WriteError`, and a take that
/// does not wait answers null when a hold is in the way.
///
/// With [holds] false every take is granted and holds nothing: a system with no
/// locks.
final class MemoryKeyLocks implements KeyLocks {
  MemoryKeyLocks({
    this.lockWait = const Duration(seconds: 30),
    this.holds = true,
  });

  /// How long a waiting take waits before it throws.
  final Duration lockWait;

  /// Whether the holds exclude each other.
  final bool holds;

  final Map<(KeyLockSpace, String), _Slot> _slots = {};

  @override
  Future<KeyLock?> take(
    String key,
    KeyLockSpace space, {
    required bool exclusive,
    required bool wait,
  }) async {
    if (!holds) return _MemoryHold(null, holds: false);
    final slot = _slots.putIfAbsent((space, key), _Slot.new);
    if (slot.waiting.isEmpty && slot.admits(exclusive)) {
      slot.grant(exclusive);
      return _MemoryHold(() => _release(space, key, exclusive), holds: true);
    }
    if (!wait) return null;
    final waiter = _Waiter(exclusive);
    slot.waiting.add(waiter);
    final timer = Timer(lockWait, () {
      if (slot.waiting.remove(waiter)) {
        waiter.done.completeError(
          WriteError(key, cause: 'the lock wait ran out'),
        );
      }
    });
    try {
      await waiter.done.future;
    } finally {
      timer.cancel();
    }
    return _MemoryHold(() => _release(space, key, exclusive), holds: true);
  }

  void _release(KeyLockSpace space, String key, bool exclusive) {
    final slot = _slots[(space, key)]!;
    if (exclusive) {
      slot.exclusive = false;
    } else {
      slot.shared--;
    }
    while (slot.waiting.isNotEmpty &&
        slot.admits(slot.waiting.first.exclusive)) {
      final next = slot.waiting.removeFirst();
      slot.grant(next.exclusive);
      next.done.complete();
    }
    if (slot.shared == 0 && !slot.exclusive && slot.waiting.isEmpty) {
      _slots.remove((space, key));
    }
  }
}

final class _Slot {
  int shared = 0;
  bool exclusive = false;
  final Queue<_Waiter> waiting = Queue<_Waiter>();

  bool admits(bool wantsExclusive) =>
      wantsExclusive ? !exclusive && shared == 0 : !exclusive;

  void grant(bool wantsExclusive) {
    if (wantsExclusive) {
      exclusive = true;
    } else {
      shared++;
    }
  }
}

final class _Waiter {
  _Waiter(this.exclusive);

  final bool exclusive;
  final Completer<void> done = Completer<void>();
}

final class _MemoryHold implements KeyLock {
  _MemoryHold(this._release, {required this.holds});

  final void Function()? _release;
  bool _released = false;

  @override
  final bool holds;

  @override
  Future<void> release() async {
    if (_released) return;
    _released = true;
    _release?.call();
  }
}
