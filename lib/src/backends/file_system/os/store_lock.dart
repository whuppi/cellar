/// The lock a commit holds on a file, and the wait that takes it.
///
/// `dart:io` only through the exception type; nothing here opens a file.
library;

import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/core/clock.dart';

/// How long [retryLock] waits for a lock another instance holds, by default.
const Duration storeLockWait = Duration(seconds: 30);

/// An exclusive lock on a file, held until [release]. Every instance on the
/// machine that locks the same file sees it.
abstract interface class StoreLock {
  /// Gives the lock up. Calling it again does nothing.
  Future<void> release();
}

/// What a lock request answers where the system has no file locks: it holds
/// nothing.
final class NoStoreLock implements StoreLock {
  /// A lock that holds nothing.
  const NoStoreLock();

  @override
  Future<void> release() async {}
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
      throw FileSystemException(
        'The store is busy: another instance holds the lock for '
        '${wait.inMilliseconds} ms',
        path,
      );
    }
    await Future<void>.delayed(pause);
    pause = pause * 2 > longest ? longest : pause * 2;
  }
}
