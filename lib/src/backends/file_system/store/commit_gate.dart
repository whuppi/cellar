import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/format/file_system_format.dart'
    show
        fileSystemFormatVersion,
        readFileSystemFormatMark,
        refuseNewerFileSystemFormatMark;
import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    as fsnames;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/backends/file_system/store/changing_os.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/key_locks.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/format/binary_layout.dart';
import 'package:cellar/src/format/mark_law.dart'
    show gateRefusal, mayRead, mayWrite;
import 'package:cellar/src/format/specs/file_system/format_2_0.dart'
    show fileSystemClockLayout2_0;
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/key_hash.dart';
import 'package:cellar/src/foundation/key_queue.dart';

/// A read of a key's pair (its body and its sidecar) that saw the pair change
/// in each of its rounds. It is never an answer: a read without the key's
/// stripe lock is run again under it ([CommitGate.readingPair]), and a read
/// under the lock, which nothing can change, turns it into a [ReadError].
final class Contended implements Exception {
  /// A read of [key] that gave up for [cause].
  Contended(this.key, this.cause);

  /// The key whose pair changed.
  final String key;

  /// What changed, for the error.
  final String cause;
}

/// The proof that a body runs under the lock files it asked [CommitGate] for.
/// Only the gate makes one, so what needs the locks held asks for it, and
/// cannot be called without them.
final class HeldStripes {
  const HeldStripes._();
}

/// Which lock files the holder of a [MayChange] has.
enum LocksHeld {
  /// None: a fill, which writes temps and folders only.
  none,

  /// Those of keys, without the volume lock.
  keys,

  /// The volume lock, alone or with those of keys.
  volume,
}

/// The proof that a body may change the store: its lock files are held, the
/// store's epoch is the one this instance last read, and the mark lets this
/// build write. Only [CommitGate] makes one; a mutating call of the disk is
/// reachable only through [os].
final class MayChange {
  const MayChange._(this.os, this.stripes);

  /// The disk's mutating calls. Reads go through the store's context.
  final ChangingOs os;

  /// The lock files held, by their numbers: those of keys and
  /// [CommitGate.volumeStripe].
  final Set<int> stripes;

  /// Whether the lock file of every key is held. Then no commit, delete or move
  /// is in progress in any instance, and a metadata file with no body beside it
  /// is what a crash left.
  bool get holdsEveryKey => CommitGate.keyStripes.every(stripes.contains);

  /// Which kinds of lock files are held. The format mark is written under the volume lock,
  /// and a holder of key locks cannot take that one later: the queue of this
  /// instance joins every lane a call names at once, so a call for all of them
  /// that waits for the holder would stand before it, and both would wait.
  LocksHeld get locks => stripes.contains(CommitGate.volumeStripe)
      ? LocksHeld.volume
      : stripes.isEmpty
      ? LocksHeld.none
      : LocksHeld.keys;
}

/// A [MayChange] for a test that changes a folder directly, without a
/// [CommitGate]. Production code never calls it: a store change takes its
/// token from [CommitGate.changing] or [CommitGate.mayFill].
MayChange mayChangeForTesting(SpecCheckedFileSystemOs os) =>
    MayChange._(ChangingOs(os), const {});

/// What a change attempt answers: its body's value, or the epoch it found
/// moved, so the mark is read again before the body runs.
sealed class _Attempt<T> {
  const _Attempt();
}

final class _Ran<T> extends _Attempt<T> {
  const _Ran(this.value);
  final T value;
}

final class _Moved<T> extends _Attempt<T> {
  const _Moved();
}

/// Who may change what, and when: the key queue of this instance, and the
/// sixteen stripe locks and the volume lock that every instance shares.
///
/// The clock file is read once for each permission and once for each tick. A
/// permission is asked by a commit under its stripes, by a fill before it makes
/// its temp, by a sweep at its start, by a read that is about to answer "not
/// found" or "corrupted", and by a listing at the end of each page; a tick is
/// made by a change that counts as a commit. The epoch is read at the
/// permission, never at the tick: a condition is checked before a tick, and
/// some changes never tick, so the counter cannot serve as the epoch check.
final class CommitGate {
  /// Made once by the backend, after the parts it works with.
  CommitGate({required this._context, required this._paths});
  final StoreContext _context;
  final StorePaths _paths;

  /// The lock file of a key's hold: the reserved folder's `c` files for the
  /// change space and `p` files for the pins, one of sixteen by [stripeOf].
  String keyLockPath(KeyLockSpace space, String key) =>
      '${_paths.reservedFolder}/locks/'
      '${space == KeyLockSpace.change ? 'c' : 'p'}'
      '${stripeOf(key).toRadixString(16)}';

  /// Serialises what changes the object at a path and its sidecar, by the
  /// path: a commit, a delete, a metadata change. A body fills and is read
  /// without it.
  final KeyQueue queue = KeyQueue();
  bool _noticed = false;

  /// Serialises this instance's own holders of one lock file, so two commits
  /// of one instance never poll for a lock the instance holds itself.
  final KeyQueue _lockQueue = KeyQueue();

  /// The lock files of a bucket: a key's commit holds the file of its stripe.
  static const int stripeCount = 16;

  /// The stripe of [key]: which of the lock files its changes hold.
  int stripeOf(String key) => keyHash(key) & (stripeCount - 1);

  /// The epoch this instance read with the mark, and the mark's version,
  /// writer and reader. [_markRead] is false until the mark has been read.
  bool _markRead = false;
  int _epoch = 0;
  int _version = fileSystemFormatVersion;
  int _writer = 0;
  int _reader = 0;

  /// Runs [body] holding the lock file of each of [stripes], taken in index
  /// order, after this instance's own earlier holders of them; the locks are
  /// released on every way out. A lock that stays held by another instance for
  /// the bucket's wait fails with a [FileSystemException] before [body] runs.
  ///
  /// With [ifAbsent], a bucket whose folder does not exist answers
  /// [ifAbsent] instead: there is nothing to change in it, and a lock file
  /// would create it. [body] never runs without its locks.
  ///
  /// A caller holds the key queue for what it changes first, so the order is
  /// always: key queue, stripe locks, then the commit counter's lock
  /// (`CommitClock.count`, which asks for the [MayChange] of this call), and
  /// no two holders can wait on each other.
  Future<T> underStripes<T>(
    Iterable<int> stripes,
    Future<T> Function(HeldStripes held) body, {
    FutureOr<T> Function()? ifAbsent,
    Duration? wait,
  }) async {
    if (ifAbsent != null && !await _context.os.folderExists(_context.baseDir)) {
      return ifAbsent();
    }
    final sorted = stripes.toSet().toList()..sort();
    return _lockQueue.runAll(
      [for (final s in sorted) _paths.stripePath(s)],
      () async {
        final held = <StoreLock>[];
        try {
          for (final stripe in sorted) {
            held.add(
              await _context.os.lockFile(
                _paths.stripePath(stripe),
                wait: wait ?? _context.lockWait,
              ),
            );
          }
          noticeMissingLocks();
          try {
            return await body(const HeldStripes._());
          } on Contended catch (signal) {
            // Nothing can change the pair under these locks it is read
            // under by its writers, so a pair that changes here is an error.
            throw _contendedError(signal);
          }
        } finally {
          for (final lock in held.reversed) {
            await lock.release();
          }
        }
      },
    );
  }

  /// Runs [body] as a change of the store: under the lock files of [stripes],
  /// and only while the store's epoch is the one this instance read and the
  /// mark lets this build write. An epoch that moved is read again under the
  /// volume lock, the mark obeyed, and the change tried again; a mark that
  /// forbids the change throws [IncompatibleStoreError] with `readable` true,
  /// and one that forbids every use throws it with `readable` false. [ifAbsent]
  /// is as [underStripes] takes it.
  Future<T> changing<T>(
    Iterable<int> stripes,
    Future<T> Function(MayChange change) body, {
    FutureOr<T> Function()? ifAbsent,
    Duration? wait,
  }) async {
    final held = stripes.toSet();
    while (true) {
      if (!_markRead) await _readMarkUnderVolume();
      final attempt = await underStripes<_Attempt<T>>(
        stripes,
        (_) async {
          _context.checkNotStopped();
          if (await _readEpoch() != _epoch) return _Moved<T>();
          _checkMark();
          final change = MayChange._(ChangingOs(_context.os), held);
          return _Ran(await body(change));
        },
        ifAbsent: ifAbsent == null
            ? null
            : () async => _Ran<T>(await ifAbsent()),
        wait: wait,
      );
      switch (attempt) {
        case _Ran<T>(:final value):
          return value;
        case _Moved<T>():
          await _obeyMark();
      }
    }
  }

  /// The proof of this store for a body that already holds the volume lock of
  /// the same folder under another spelling. The lock files are one, so the
  /// proof is this store's own checked disk, issued under those stripes: the
  /// epoch and the mark are read again, as [changing] reads them before its
  /// body. Called only by a body of the holder's [changing].
  Future<MayChange> underSameLocks() async {
    await _readMarkNow();
    _checkMark();
    return MayChange._(ChangingOs(_context.os), const {volumeStripe});
  }

  /// Runs [body] as [changing] does, for background work: when the store may
  /// not be changed by this build, answers null in silence.
  Future<T?> changingOrNull<T>(
    Iterable<int> stripes,
    Future<T> Function(MayChange change) body, {
    Duration? wait,
  }) async {
    try {
      return await changing<T?>(
        stripes,
        body,
        ifAbsent: () => null,
        wait: wait,
      );
    } on IncompatibleStoreError catch (error, stack) {
      if (error.readable) return null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// The proof for work that writes a temp before its commit, such as a fill or
  /// the folders a commit needs, and so holds no stripe: the disposed flag, the
  /// epoch and the mark are checked as [changing] checks them, and the commit
  /// checks them again under its stripes before it changes the store.
  Future<MayChange> mayFill() async {
    _context.checkNotDisposed();
    return _mayFillNow();
  }

  Future<MayChange> _mayFillNow() async {
    if (!_markRead || await _readEpoch() != _epoch) await _obeyMarkNow();
    _checkMark();
    return MayChange._(ChangingOs(_context.os), const {});
  }

  /// Throws the refusal of the remembered mark: a reader above this build
  /// (`readable` false), else a writer above it (`readable` true).
  void _checkMark() {
    if (!mayRead('file_system', _reader)) throw _refusal(readable: false);
    if (!mayWrite('file_system', _writer)) throw _refusal(readable: true);
  }

  /// [mayFill] for cleanup and background work: answers null, in silence, when
  /// the store may not be changed by this build.
  Future<MayChange?> mayFillOrNull() async {
    try {
      return await mayFill();
    } on IncompatibleStoreError catch (error, stack) {
      if (error.readable) return null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// The proof for a failed call that removes what it made itself, a temp or a
  /// staged folder. It is given after dispose too, while dispose waits for the
  /// call: the owner is this instance's until then. Null where the store may not
  /// be changed, once dispose has stopped waiting, and when the look itself
  /// fails. It never throws, so the call's own error is the one its caller
  /// hears; what stays is the sweep's.
  Future<MayChange?> mayCleanUp() async {
    try {
      _context.checkNotStopped();
      return await _mayFillNow();
    } on Object {
      return null;
    }
  }

  /// Called by a read before it answers "not found" or "corrupted", and by a
  /// listing at the end of each page: an epoch that moved is read again and its
  /// mark obeyed first, so the answer is not given under a mark this build may
  /// not use. Throws, as [changing] does, when the mark forbids use.
  Future<void> checkEpoch() async {
    if (_markRead && await _readEpoch() == _epoch) return;
    await _obeyMarkNow();
  }

  /// Reads the mark under the volume lock and remembers its epoch, writer and
  /// reader. Without a bucket folder there is no mark, and every value is 0.
  Future<void> _readMarkUnderVolume() => underStripes(
    [volumeStripe],
    (_) => _readMarkNow(),
    ifAbsent: _markAbsent,
  );

  /// Reads the epoch, then the mark, and remembers both. The epoch comes first:
  /// a mark read before an epoch that a newer build raised after writing its
  /// mark is then checked again at the next look, never kept. Takes no lock, so
  /// a read-only folder opens, and a read of the mark needs none.
  Future<void> _readMarkNow() async {
    final epoch = await _readEpoch();
    final mark = await readFileSystemFormatMark(
      _context.os,
      _paths.reservedFolder,
    );
    refuseNewerFileSystemFormatMark(mark, _paths.reservedFolder);
    _version = mark.version;
    _writer = mark.writer;
    _reader = mark.reader;
    _epoch = epoch;
    _markRead = true;
  }

  /// The values of a store with no folder: no mark, epoch zero.
  void _markAbsent() {
    _epoch = 0;
    _version = fileSystemFormatVersion;
    _writer = 0;
    _reader = 0;
    _markRead = true;
  }

  /// Reads the mark under the volume lock after the epoch moved, and throws
  /// when it forbids use. For a change, which takes its locks anyway.
  Future<void> _obeyMark() async {
    await _readMarkUnderVolume();
    if (!mayRead('file_system', _reader)) throw _refusal(readable: false);
  }

  /// [_obeyMark] without a lock, for a read and for a fill: neither takes a
  /// stripe, and a read-only folder must still open.
  Future<void> _obeyMarkNow() async {
    await _readMarkNow();
    if (!mayRead('file_system', _reader)) throw _refusal(readable: false);
  }

  /// The epoch of the clock file: zero when the file is absent or short. It is
  /// read without the clock's lock, since it changes only under all stripes.
  Future<int> _readEpoch() async {
    final path = _paths.clockPath;
    final Uint8List bytes;
    try {
      bytes = await _context.os.readFile(path);
    } on FileSystemException catch (error, stack) {
      // A clock file the port says is absent has epoch zero; any other failure
      // is the error to report.
      if (_context.os.isAbsent(error)) return 0;
      Error.throwWithStackTrace(error, stack);
    }
    if (bytes.length < fileSystemClockLayout2_0.length!) return 0;
    return decodeLayout(fileSystemClockLayout2_0, bytes)['epoch']!;
  }

  /// The refusal of a mark this build may not change (`readable` true) or
  /// may not use (`readable` false).
  IncompatibleStoreError _refusal({required bool readable}) => gateRefusal(
    owner: 'file_system',
    key: '${_paths.reservedFolder}/format',
    major: _version,
    oldestMajor: 1,
    requiredMinor: readable ? _writer : _reader,
    readable: readable,
  );

  /// Reads a key's pair with [read], which signals [Contended] when the pair
  /// changes in each of its rounds. Without the key's stripe the read runs
  /// again under it, once: a writer holds that stripe for every change it makes
  /// to the pair, so under it the pair is stable, and the read ends. A read
  /// under the stripe is never run again, so a caller that holds its stripe
  /// never waits on its own lock. [ifAbsent] is as [underStripes] takes it.
  Future<T> readingPair<T>(
    String key,
    Future<T> Function() read, {
    FutureOr<T> Function()? ifAbsent,
  }) async {
    try {
      return await read();
    } on Contended {
      // The read runs again under the stripe, below.
    }
    return underStripes({stripeOf(key)}, (_) => read(), ifAbsent: ifAbsent);
  }

  /// The error of a pair that changed in each round, including under its
  /// stripe. With no file locks no writer is coordinated, so that is the
  /// cause: the filesystem does not coordinate its writers.
  ReadError _contendedError(Contended signal) => ReadError(
    signal.key,
    cause: _context.os.lockSupported
        ? signal.cause
        : 'the filesystem coordinates no writers, so ${signal.cause}',
  );

  /// Tells `onNotice`, once, that the filesystem has no file locks.
  void noticeMissingLocks() {
    if (_context.os.lockSupported || _noticed) return;
    _noticed = true;
    tell(
      () => _context.onNotice?.call(
        StorageNotice(
          'The filesystem of ${_context.os.systemPath(_context.baseDir)} has no file locks: other processes or '
          'isolates that write to it are not coordinated with this one.',
        ),
      ),
    );
  }

  /// Takes the stripe lock of [key] without waiting and answers its release,
  /// or null when a writer holds the lock. A caller that holds lock files (a
  /// commit cleaning its own folder) passes them as [alreadyHeld].
  Future<Future<void> Function()?> holdStripeIfFree(
    String key, {
    required Set<int> alreadyHeld,
  }) async {
    final stripe = stripeOf(key);
    if (alreadyHeld.contains(stripe)) return () async {};
    final StoreLock lock;
    try {
      lock = await _context.os.lockFile(
        _paths.stripePath(stripe),
        wait: Duration.zero,
      );
    } on FileSystemException {
      return null;
    }
    return lock.release;
  }

  /// The path a queued operation on [prefix] is queued under: the folder of the
  /// prefix's full segments, so every key the prefix reaches is under it. The
  /// last partial segment is matched on decoded keys, so it cannot narrow the
  /// path.
  String queuePrefixOf(String prefix) {
    final cut = prefix.lastIndexOf('/') + 1;
    if (cut == 0) return '${_context.baseDir}/';
    return '${_paths.pathOfNames(fsnames.pathOf(prefix.substring(0, cut - 1)))}/';
  }

  /// The lock file every change of the bucket's volumes holds; a stripe
  /// number after the stripes of the objects' keys.
  static const int volumeStripe = stripeCount;

  /// The lock files of all keys.
  static final Set<int> keyStripes = {for (var i = 0; i < stripeCount; i++) i};
}
