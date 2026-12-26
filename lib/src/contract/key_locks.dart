/// The two spaces a key has its own lock in. Each key has one lock in each
/// space, and the two never meet.
///
/// A minor version may add a value; switch with a default.
enum KeyLockSpace {
  /// Held by who changes the key.
  change,

  /// Held shared by who reads the key's stored parts, exclusive by who removes
  /// them: a reader that is paused never stands in the way of a change.
  pins,
}

/// Reader-writer locks on keys that hold between instances of one store: two
/// backends in one isolate, two isolates, two processes or two tabs.
///
/// A lock of a key in one space is shared or exclusive: shared holds run
/// together, an exclusive one is alone. Several keys may share one lock inside
/// one space, so a take may wait for another key's hold. To keep two holders
/// from waiting on each other, a caller that holds an exclusive `change` lock
/// never takes another lock with `wait: true`.
///
/// For a backend author: the lock must belong to the store on disk or in the
/// browser, never to the process or the isolate, so that a second instance in
/// another isolate sees it. A hold does not expire while its holder lives, and
/// it is not reentrant: a second take of the same key in the same instance is
/// refused like any other take. The backend never takes a key lock inside a
/// call of its own, so a holder may call the backend on the same key.
///
/// For a caller: on iOS the system can end an app that is suspended while it
/// holds a file lock in a container it shares, so a hold lasts only as long as
/// the work it guards.
///
/// Where the system has no locks, the filesystem backend answers a hold whose
/// `holds` is false and gives its one notice, and IndexedDB offers null instead
/// of the locks. A wrapper that changes the keys maps them, or offers null;
/// null is always a correct answer, and a caller then falls back to the
/// contract alone.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class KeyLocks {
  /// The hold of [key] in [space], shared when [exclusive] is false.
  ///
  /// Null when [wait] is false and another hold is in the way. With [wait]
  /// true the take waits at most the backend's own lock wait, then throws a
  /// `WriteBusyError` for [key]. Any other failure of the lock is a plain
  /// `WriteError`.
  Future<KeyLock?> take(
    String key,
    KeyLockSpace space, {
    required bool exclusive,
    required bool wait,
  });
}

/// A hold taken by [KeyLocks.take], held until [release].
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class KeyLock {
  /// False where the system has no locks: the hold excludes nobody.
  bool get holds;

  /// Gives the hold up. Calling it twice does nothing. Disposing the backend
  /// releases no hold, so a hold taken before a dispose is released here.
  Future<void> release();
}
