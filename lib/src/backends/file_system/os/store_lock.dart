/// The lock a commit holds on a file, and the wait that takes it.
///
/// `dart:io` only through the exception type; nothing here opens a file.
library;

import 'dart:async';
import 'dart:ffi' show Finalizable;
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/os/file_system_os.dart'
    show StoreLock;
import 'package:cellar/src/foundation/clock.dart';

/// Another writer is at work where a change has to be made, so the change was
/// given up with nothing stored. The backend tells its caller so with a
/// `WriteBusyError`.
base class WriterAtWork extends FileSystemException {
  /// [message] says what the writer holds, at [path].
  WriterAtWork(super.message, super.path);
}

/// The store is busy: another hold excluded the lock for the whole wait. Only
/// [retryLock] throws it, so a caller that waits for nothing can tell a held
/// lock from any other failure.
final class LockBusy extends WriterAtWork {
  /// The lock of [path] was held for [wait].
  LockBusy(String path, Duration wait)
    : super(
        'The store is busy: another instance holds the lock for '
        '${wait.inMilliseconds} ms',
        path,
      );
}

/// Thrown by one try of a lock when its file could not be opened, whatever the
/// reason: the caller creates the file and tries once more.
final class LockOpenFailed implements Exception {
  /// The open of the file failed with [error].
  const LockOpenFailed(this.error);

  /// What the failed open reported.
  final FileSystemException error;
}

/// What a lock request answers where the system has no file locks: it holds
/// nothing.
final class NoStoreLock implements StoreLock {
  /// A lock that holds nothing. Not a constant: the compiler gives the
  /// constructor of a [Finalizable] class a body, and an incremental build (a
  /// second `dart test`, a hot reload) refuses a constant one that has a body.
  NoStoreLock();

  @override
  Future<void> release() async {}
}

/// [lock], held until its release or the end of its isolate, also when the
/// program drops it: for a lock whose promise reaches further than the objects
/// that lead to it. An app may take a key lock and drop the hold, to keep the
/// key for as long as it runs. It may drop a store and keep the path of a
/// handle, whose file another instance sweeps away once the owner's lock is
/// free.
StoreLock keptUntilReleased(StoreLock lock) {
  _kept.add(lock);
  return _KeptLock(lock);
}

/// The locks of [keptUntilReleased] that nobody has released. The system's
/// locks themselves, and not an object that leads to one: the compiler drops a
/// field that the program never reads.
final Set<StoreLock> _kept = {};

final class _KeptLock implements StoreLock {
  _KeptLock(this._lock);

  final StoreLock _lock;

  @override
  Future<void> release() async {
    try {
      await _lock.release();
    } finally {
      _kept.remove(_lock);
    }
  }
}

/// Asks [attempt] for the lock until it answers one or [wait] has passed. An
/// attempt that answers null found the lock held; the next one follows after
/// a pause that grows from 50 microseconds to 5 milliseconds, so the isolate
/// never waits inside a call. After [wait] it throws a
/// [FileSystemException] for [path]: the store is busy.
Future<StoreLock> retryLock(
  String path,
  Duration wait,
  Future<StoreLock?> Function() attempt,
) async {
  const longest = Duration(milliseconds: 5);
  final started = systemClock.monotonic();
  var pause = const Duration(microseconds: 50);
  while (true) {
    final lock = await attempt();
    if (lock != null) return lock;
    if (systemClock.monotonic() - started >= wait) {
      throw LockBusy(path, wait);
    }
    await Future<void>.delayed(pause);
    pause = pause * 2 > longest ? longest : pause * 2;
  }
}
