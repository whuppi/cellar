import 'dart:async';

import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/key_locks.dart';
import 'package:web/web.dart' as web;

/// The key locks of one IndexedDB database, taken as Web Locks of the origin.
///
/// Every tab and worker of the origin shares the lock manager, so a hold here
/// excludes the holds of every other instance of the database. A take that
/// waits is ended after [wait] by an `AbortController`: its request fails and
/// grants nothing, and the take throws a `WriteBusyError` for its key. The timer
/// is cancelled on every way out of a take, so none outlives it.
///
/// A dispose of the backend does not end a take that waits: the take ends at
/// the latest when [wait] has passed.
final class IndexedDbKeyLocks implements KeyLocks {
  /// The locks of [databaseName], taken through [locks]. [wait] is the longest
  /// a take that waits is kept pending.
  IndexedDbKeyLocks({
    required this.locks,
    required this.databaseName,
    required this.checkNotDisposed,
    this.wait = keyLockWait,
  });

  /// The origin's lock manager.
  final web.LockManager locks;

  /// The name of the database the locks belong to.
  final String databaseName;

  /// Throws when the backend is disposed.
  final void Function() checkNotDisposed;

  /// The longest a take that waits stays pending.
  final Duration wait;

  @override
  Future<KeyLock?> take(
    String key,
    KeyLockSpace space, {
    required bool exclusive,
    required bool wait,
  }) async {
    checkNotDisposed();
    final name = keyLockName(databaseName, space, key);
    final controller = wait ? web.AbortController() : null;
    var waitedOut = false;
    final timer = controller == null
        ? null
        : Timer(this.wait, () {
            waitedOut = true;
            controller.abort();
          });
    try {
      final release = await holdLock(
        locks,
        name,
        ifAvailable: !wait,
        shared: !exclusive,
        signal: controller?.signal,
      );
      if (release == null) return null;
      return _WebKeyHold(release);
    } catch (error) {
      if (!waitedOut) throw WriteError(key, cause: error);
      throw WriteBusyError(
        key,
        cause:
            'another instance held the lock for ${this.wait.inMilliseconds} ms',
      );
    } finally {
      timer?.cancel();
    }
  }
}

final class _WebKeyHold implements KeyLock {
  _WebKeyHold(this._release);

  final Future<void> Function() _release;
  bool _released = false;

  @override
  bool get holds => true;

  @override
  Future<void> release() async {
    if (_released) return;
    _released = true;
    await _release();
  }
}
