import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart'
    show LockFile, StoreLock;
import 'package:cellar/src/backends/file_system/os/store_lock.dart'
    show LockBusy;
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_opening.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/format/binary_layout.dart';
import 'package:cellar/src/format/specs/file_system/format_2_0.dart'
    show fileSystemClockLayout2_0;
import 'package:cellar/src/foundation/key_queue.dart';

/// The commit counter another instance reads to see that something changed.
final class CommitClock {
  /// Made once by the backend, after the parts it works with.
  CommitClock({
    required this._context,
    required this._gate,
    required this._opening,
    required this._paths,
  });
  final StoreContext _context;
  final CommitGate _gate;
  final StoreOpening _opening;
  final StorePaths _paths;

  /// Serialises this instance's own reads and writes of the commit counter.
  final KeyQueue _clockQueue = KeyQueue();

  /// The lock file of the counter, which is the counter's own file, for as long
  /// as the store is open.
  late final LockFile _lockFile = _context.os.openLockFile(_paths.clockPath);

  /// Closes the counter's lock file, once the last call has ended.
  Future<void> close() => _clockQueue.run(_paths.clockPath, _lockFile.close);

  /// The commit counter's file is sixteen bytes: the first eight hold the
  /// epoch, and the second eight hold the number of commits, least
  /// significant first. Frozen: stored files carry this shape.

  /// Counts one commit in the commit counter, which another writer reads
  /// through [commitToken], under the stripe locks [change] proves. A commit that
  /// [counts] raises the number of commits, and this instance's own share of
  /// it; a commit that does not (the record of the lifecycle runner) leaves it.
  /// The epoch the file holds is written back as it was read.
  Future<void> count(MayChange change, {bool counts = true}) =>
      _clockQueue.run(_paths.clockPath, () async {
        final lock = await _counterLock();
        try {
          final clock = await _readClockFile();
          final raised = counts ? clock.commits + 1 : clock.commits;
          final bytes = encodeLayout(fileSystemClockLayout2_0, {
            'epoch': clock.epoch,
            'commits': raised,
          });
          try {
            await change.os.overwriteFile(_paths.clockPath, bytes);
          } on FileSystemException catch (error, stack) {
            // Only a counter file that is gone is made again, with its folder.
            // Any other failure is the error to report.
            if (await _context.os.fileExists(_paths.clockPath)) {
              Error.throwWithStackTrace(error, stack);
            }
            await change.os.createFolder(_paths.reservedFolder);
            await change.os.writeFile(_paths.clockPath, bytes);
          }
          if (counts) _own++;
        } finally {
          await lock.release();
        }
      });

  /// The counter's lock, for a count. Each holder has it for one read and one
  /// write, so one that keeps it for the whole wait is stuck, not at work, and
  /// another try would meet it again: the failure is a plain one, with the words
  /// of the [LockBusy]. A change of a volume also counts after its work is done,
  /// so it could not say that nothing was stored.
  Future<StoreLock> _counterLock() async {
    try {
      return await _lockFile.lock(wait: _context.lockWait);
    } on LockBusy catch (busy, stack) {
      Error.throwWithStackTrace(
        FileSystemException(busy.message, busy.path),
        stack,
      );
    }
  }

  /// The commits this instance has counted in the clock's file.
  int _own = 0;

  /// What `commitToken` of the other-writers object of `FileSystemBackend` does.
  Future<int> commitToken() async {
    _context.checkNotDisposed();
    return _opening.reading('', () async {
      if (!await _context.os.folderExists(_context.baseDir)) return 0;
      return _clockQueue.run(_paths.clockPath, () async {
        final lock = await _lockFile.lock(wait: _context.lockWait);
        try {
          final clock = await _readClockFile();
          return clock.commits - _own;
        } finally {
          await lock.release();
        }
      });
    });
  }

  /// What `settle` of the other-writers object of `FileSystemBackend` does.
  Future<void> settle() async {
    _context.checkNotDisposed();
    await _opening.writing(
      '',
      () => _gate.underStripes(
        [for (var i = 0; i < CommitGate.stripeCount; i++) i],
        (_) async {},
        ifAbsent: () {},
      ),
    );
  }

  /// The epoch and the commits the counter holds, both zero when the file is
  /// missing or short. The caller holds the counter's lock.
  Future<({int epoch, int commits})> _readClockFile() async {
    final Uint8List bytes;
    try {
      bytes = await _context.os.readFile(_paths.clockPath);
    } on FileSystemException catch (error, stack) {
      // A counter file that is not there counts zero commits.
      if (await _context.os.fileExists(_paths.clockPath)) {
        Error.throwWithStackTrace(error, stack);
      }
      return (epoch: 0, commits: 0);
    }
    if (bytes.length < fileSystemClockLayout2_0.length!) {
      return (epoch: 0, commits: 0);
    }
    final fields = decodeLayout(fileSystemClockLayout2_0, bytes);
    return (epoch: fields['epoch']!, commits: fields['commits']!);
  }

  /// How many commits this bucket has had, as its counter holds them. Another
  /// instance has written since a count was read when the count is different
  /// now.
  Future<int> commits() async {
    _context.checkNotDisposed();
    return _opening.reading('', () async {
      if (!await _context.os.folderExists(_context.baseDir)) return 0;
      return _clockQueue.run(_paths.clockPath, () async {
        final lock = await _lockFile.lock(wait: _context.lockWait);
        try {
          return (await _readClockFile()).commits;
        } finally {
          await lock.release();
        }
      });
    });
  }
}
