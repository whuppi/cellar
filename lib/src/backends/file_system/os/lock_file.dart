/// The two ways a [LockFile] works: opened for each lock, or opened once.
///
/// Nothing here opens a file by itself.
library;

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart';

/// A [LockFile] that opens its file for each lock, through
/// [FileSystemOs.lockFile]: for a system where an open file wins nothing.
final class ReopenedLockFile implements LockFile {
  /// The lock file at [_path] of [_os].
  ReopenedLockFile(this._os, this._path);

  final FileSystemOs _os;
  final String _path;

  @override
  Future<StoreLock> lock({
    Duration wait = storeLockWait,
    bool shared = false,
  }) => _os.lockFile(_path, wait: wait, shared: shared);

  @override
  Future<void> close() async {}
}

/// A lock file that is open: what [StandingLockFile] asks of a system.
abstract interface class OpenLockFile {
  /// Asks for the lock once, without waiting; null when another holds it.
  Future<StoreLock?> tryLock({required bool shared});

  /// Whether the file at the path is still this open one; null when the system
  /// cannot tell.
  Future<bool?> isAtItsPath();

  /// Closes the file, and gives up a lock on it.
  void close();
}

/// A [LockFile] that stays open from its first lock to its [close].
///
/// The lock belongs to the open file and not to its name, so the name may lead
/// to another file by now: one that was deleted and made again. A lock on the
/// old file excludes nobody. So each lock is taken, then looked at, and only
/// then trusted: when the path leads elsewhere, the lock is given up and the
/// file is opened anew. The look comes after the lock, since whoever holds the
/// lock of the file at the path is the one that others wait for.
final class StandingLockFile implements LockFile {
  /// The lock file at [_path], opened by [_open], which makes a file that is not
  /// there. [_lockAnew] opens the file for one lock, as [FileSystemOs.lockFile]
  /// does: the way for a system that cannot look.
  StandingLockFile(this._path, {required this._open, required this._lockAnew});

  final String _path;
  final Future<OpenLockFile> Function() _open;
  final Future<StoreLock> Function({
    required Duration wait,
    required bool shared,
  })
  _lockAnew;

  /// How often one try opens a file that is another one by the look after its
  /// lock. Each time takes a delete and a new file in the moment between the
  /// two, so it is a bound for a file that something else always replaces.
  static const int _openRounds = 16;

  OpenLockFile? _file;

  /// Whether a lock of this object is asked for or held. The system lets one
  /// open file take its own lock twice, so this is what excludes a second.
  bool _inUse = false;

  /// Cleared for good when a file just opened cannot be looked at, when it is
  /// another one each time it is opened (its path is a link, say), or by
  /// [close]: from then on each lock opens the file.
  bool _staysOpen = true;

  /// Whether the file stays open between two locks, as far as is known.
  bool get staysOpen => _staysOpen;

  @override
  Future<StoreLock> lock({
    Duration wait = storeLockWait,
    bool shared = false,
  }) async {
    if (_staysOpen) {
      try {
        return await retryLock(_path, wait, () => _attempt(shared));
      } on _CannotLook {
        _staysOpen = false;
      }
    }
    return _lockAnew(wait: wait, shared: shared);
  }

  Future<StoreLock?> _attempt(bool shared) async {
    if (!_staysOpen) throw const _CannotLook();
    if (_inUse) return null;
    _inUse = true;
    var granted = false;
    try {
      for (var round = 1; round <= _openRounds; round++) {
        final before = _file;
        final file = _file = before ?? await _open();
        final lock = await file.tryLock(shared: shared);
        // Looked at also when another holds the lock: a file that has lost its
        // name is not waited for.
        final there = await file.isAtItsPath();
        if (there ?? false) {
          granted = lock != null;
          return lock == null ? null : _StandingLock(lock, this);
        }
        await lock?.release();
        _letGo();
        if (there == null && before == null) throw const _CannotLook();
      }
      throw const _CannotLook();
    } finally {
      if (!granted) _inUse = false;
    }
  }

  void _letGo() {
    _file?.close();
    _file = null;
  }

  @override
  Future<void> close() async {
    _staysOpen = false;
    _letGo();
  }
}

/// The system cannot tell whether an open lock file is the one at its path.
final class _CannotLook implements Exception {
  const _CannotLook();
}

final class _StandingLock implements StoreLock {
  _StandingLock(this._lock, this._owner);

  final StoreLock _lock;
  final StandingLockFile _owner;
  bool _released = false;

  @override
  Future<void> release() async {
    if (_released) return;
    _released = true;
    try {
      await _lock.release();
    } finally {
      _owner._inUse = false;
    }
  }
}
