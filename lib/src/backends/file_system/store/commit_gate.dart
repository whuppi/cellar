import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    as fsnames;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/key_locks.dart';
import 'package:cellar/src/foundation/key_hash.dart';
import 'package:cellar/src/foundation/key_queue.dart';

/// A read of a key's pair (its body and its sidecar) that saw the pair change in
/// each of its rounds. It is never an answer: a read without the key's stripe
/// lock is run again under it ([CommitGate.readingPair]), and a read under the
/// lock, which nothing can change, turns it into a [ReadError].
final class Contended implements Exception {
  /// A read of [key] that gave up for [cause].
  Contended(this.key, this.cause);

  /// The key whose pair changed.
  final String key;

  /// What changed, for the error.
  final String cause;
}

/// The proof that a body runs under the lock files it asked [CommitGate] for.
/// Only the gate makes one, so what needs the locks held (`CommitClock.count`)
/// asks for it, and cannot be called without them.
final class HeldStripes {
  const HeldStripes._();
}

/// Who may change what, and when: the key queue of this instance, and the
/// sixteen stripe locks and the volume lock that every instance shares.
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
  /// (`CommitClock.count`, which asks for the [HeldStripes] of this call), and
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
    try {
      _context.onNotice?.call(
        'The filesystem of ${_context.os.systemPath(_context.baseDir)} has no file locks: other processes or '
        'isolates that write to it are not coordinated with this one.',
      );
    } catch (_) {
      // A notice is told, never a reason to fail a write.
    }
  }

  /// Takes the stripe lock of [key] without waiting and answers its release,
  /// or null when a writer holds the lock. The caller already holding the
  /// stripe (a commit cleaning its own folder) passes [alreadyHeld].
  Future<Future<void> Function()?> holdStripeIfFree(
    String key, {
    int? alreadyHeld,
  }) async {
    final stripe = stripeOf(key);
    if (alreadyHeld == stripe) return () async {};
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

  // ── Volumes ──
  //
  // A volume is a folder under the reserved folder, where no key can lie and
  // no object operation looks: `volumes/<key>/.v<16 hex>/`. The `.v…` folder
  // is the volume's incarnation; its name is made once, when the volume comes
  // into being, and a delete removes the folder, so an engine still open on
  // it can never touch the volume a later `create` makes. Every change of the
  // volume space of a bucket holds one lock file, `locks/10`, for its whole
  // length: volume changes are rare, and one lock makes the key's folders,
  // which other keys share, safe to remove.

  /// The lock file every change of the bucket's volumes holds; a stripe
  /// number after the stripes of the objects' keys.
  static const int volumeStripe = stripeCount;
}
