import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart';
import 'package:cellar/src/contract/key_locks.dart';

/// The key locks of one bucket, taken as lock files of its reserved folder.
///
/// A hold is the file [pathOf] names for its key and space, taken through the
/// port's [FileSystemOs.lockFile]: it is shared or exclusive, and it excludes
/// the holds of every instance on the machine, in this process and in others.
/// Two takes of one file in one instance exclude each other through the OS
/// lock as well, by polling; no queue of this instance serialises them.
///
/// A take that finds the lock held answers null when it does not wait, and
/// waits [lockWait] when it does, then throws the `WriteBusyError` of [typed]. Any
/// other failure of a take is a `WriteError` too.
final class FileSystemKeyLocks implements KeyLocks {
  /// The locks of the bucket whose port is [os].
  FileSystemKeyLocks({
    required this.os,
    required this.lockWait,
    required this.pathOf,
    required this.typed,
    required this.opening,
    required this.noticeMissingLocks,
    required this.checkNotDisposed,
  });

  /// The port the lock files are taken through.
  final SpecCheckedFileSystemOs os;

  /// How long a take that waits lets the lock stay held by another.
  final Duration lockWait;

  /// The lock file of a key in a space.
  final String Function(KeyLockSpace space, String key) pathOf;

  /// Runs a body whose failures are typed as the backend's writes are, for a
  /// key.
  final Future<T> Function<T>(String key, Future<T> Function() body) typed;

  /// Runs the backend's opening, as a write does before it changes anything.
  final Future<void> Function(String key) opening;

  /// Tells the backend's one notice that the system has no file locks.
  final void Function() noticeMissingLocks;

  /// Throws when the backend is disposed.
  final void Function() checkNotDisposed;

  @override
  Future<KeyLock?> take(
    String key,
    KeyLockSpace space, {
    required bool exclusive,
    required bool wait,
  }) async {
    checkNotDisposed();
    return typed<KeyLock?>(key, () async {
      await opening(key);
      final StoreLock lock;
      try {
        lock = keptUntilReleased(
          await os.lockFile(
            pathOf(space, key),
            wait: wait ? lockWait : Duration.zero,
            shared: !exclusive,
          ),
        );
      } on LockBusy catch (busy, stack) {
        if (!wait) return null;
        Error.throwWithStackTrace(busy, stack);
      }
      noticeMissingLocks();
      return _KeyHold(() => typed(key, lock.release), holds: os.lockSupported);
    });
  }
}

final class _KeyHold implements KeyLock {
  _KeyHold(this._giveUp, {required this.holds});

  final Future<void> Function() _giveUp;
  bool _released = false;

  @override
  final bool holds;

  @override
  Future<void> release() async {
    if (_released) return;
    _released = true;
    await _giveUp();
  }
}
