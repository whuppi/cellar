import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:math';

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show parentOf;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart'
    show keptUntilReleased;
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_flush.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;

/// The owners a sweep found dead while it removes their temps, and those of
/// them with a temp it left.
final class DeadOwners {
  /// The owners found dead.
  final Set<String> owners = {};

  /// Those of them with a leftover that could not be removed.
  final Set<String> kept = {};
}

/// How long a leftover whose owner file is missing waits, by its own time, before
/// a sweep that was given a time removes it.
const Duration lostOwnerGrace = Duration(hours: 24);

/// The owner of this instance, whose id every leftover carries, and what is
/// known of the others: an owner lives while its lock is held.
///
/// Every instance has an owner: its id, 16 lower-case hex characters, which
/// names each write temp, staging folder and handle folder it leaves (so each
/// such name carries its owner). The owner's file is `.cellar/owners/<id>`:
/// the instance creates it and takes its lock at its first operation that
/// leaves anything behind, and holds the lock for life; `dispose` removes the
/// file and gives the lock up. A sweep asks the owner's lock without waiting:
/// a lock that is taken means the owner lives, and its leftovers stay however
/// old they look; a free lock means the owner is gone, so its file goes and
/// its leftovers go with it. The file goes only under its own lock
/// ([FileSystemOs.deleteFreeLock]), and an owner that was granted the lock
/// looks for the file's name before it relies on it: a sweep can delete a file
/// that is made and not locked yet. An age decides for one leftover alone, one
/// whose owner file is missing ([lostOwnerGrace]). Where the system has no file
/// locks an owner cannot be told from a gone one: the opening step removes the
/// leftovers of every other instance, and no other sweep removes any.
/// The first commit on such a system gives the notice that says so.
final class Owners {
  /// Made once by the backend, after the parts it works with.
  Owners({
    required this._context,
    required this._flusher,
    required this._paths,
    required this.nonce,
    required this.id,
  });
  final StoreContext _context;
  final StoreFlush _flusher;
  final StorePaths _paths;

  static final Random _random = Random.secure();

  /// Sixteen random lower-case hex characters.
  static String randomName() => [
    for (var i = 0; i < 8; i++)
      _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();

  /// The nonces of one instance: 16 lower-case hex characters counted up from
  /// zero. Within an instance a nonce never repeats; the owner's id tells the
  /// instances apart.
  static String Function() countingNonce() {
    var next = 0;
    return () => (next++).toRadixString(16).padLeft(16, '0');
  }

  /// The nonces of this instance, see [countingNonce].
  final String Function() nonce;

  /// The name of a new write temp, a staging folder: the owner's id, then a
  /// nonce, 32 lower-case hex characters. See [take].
  String tempName() => '$id${nonce()}';

  /// A new write temp of the file at [path], in its folder. The temp carries
  /// no part of the file's name, so its length never depends on the key's.
  String tempBeside(String path) =>
      '${parentOf(path)}/${keys.writeTempSuffix}${tempName()}';

  /// Gives up this instance's owner file and its lock. Only a bucket made again
  /// needs it: the owner file went with the folder. `StoreClear.clear` keeps
  /// the lock, since the owner files of live instances are not its to remove.
  Future<void> forget() async {
    _owning = null;
    final lock = _ownerLock;
    _ownerLock = null;
    await lock?.release();
  }

  /// Whether the owner [owner] is provably gone: its owner file exists and its
  /// lock is free. A sweep that finds one records it in [sweeping], and
  /// the sweep removes its file once every leftover of it is gone
  /// ([forgetDead]). A missing owner file is never gone. Where this very
  /// question finds that the system has no file locks, the rule of such a
  /// system decides: at an opening ([atOpen]) every other owner counts as gone,
  /// and none does later.
  Future<bool> isGone(String owner, {required bool atOpen}) async {
    final path = '${_paths.ownersFolder}/$owner';
    if (!await _context.os.fileExists(path)) return false;
    if (!(await _context.os.isLockFree(path) ?? atOpen)) return false;
    sweeping?.owners.add(owner);
    return true;
  }

  /// Whether the file of [owner] is there. For a leftover that a sweep kept a
  /// moment ago this says that its owner lives.
  Future<bool> hasFile(String owner) =>
      _context.os.fileExists('${_paths.ownersFolder}/$owner');

  /// Whether a leftover of [owner] may go: its owner is gone ([isGone]), or its
  /// owner file is missing, a sweep was given a time, and the leftover has not
  /// changed for [lostOwnerGrace] before that time. Nothing is forgotten for a
  /// lost owner: there is no file to forget.
  Future<bool> isGoneOrLost(
    String owner, {
    required DateTime modified,
    required DateTime? deletionNow,
    required bool atOpen,
  }) async {
    if (await isGone(owner, atOpen: atOpen)) return true;
    if (deletionNow == null) return false;
    if (await _context.os.fileExists('${_paths.ownersFolder}/$owner')) {
      return false;
    }
    return modified.add(lostOwnerGrace).isBefore(deletionNow);
  }

  /// The dead owners of the sweep that runs now, null outside a sweep.
  DeadOwners? sweeping;

  /// Removes the owner file of each dead owner that has no temp left, once the
  /// sweep is done with them all. One whose lock is held by now is not dead: its
  /// owner was between the making of the file and the lock when it was asked.
  Future<void> forgetDead(DeadOwners dead) async {
    for (final owner in dead.owners.difference(dead.kept)) {
      try {
        await _context.os.deleteFreeLock('${_paths.ownersFolder}/$owner');
      } on FileSystemException {
        // Left for the next sweep: the file has no lock and no temp.
      }
    }
  }

  /// The id of this instance: 16 lower-case hex characters.
  final String id;

  String get _ownerPath => '${_paths.ownersFolder}/$id';

  /// The attempt to take the owner file in flight or done. Callers share one
  /// attempt; a failed attempt is cleared, so the next operation tries again.
  Future<void>? _owning;
  StoreLock? _ownerLock;

  /// Creates this instance's owner file and takes its lock. Where the system
  /// has no file locks it does nothing.
  Future<void> take() async {
    final attempt = _owning ??= _takeOwnership();
    try {
      await attempt;
    } catch (error, stack) {
      if (identical(_owning, attempt)) _owning = null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  Future<void> _takeOwnership() async {
    if (!_context.os.lockSupported) return;
    if (!await _context.os.folderExists(_paths.reservedFolder)) {
      await _context.os.createFolder(_paths.reservedFolder);
    }
    if (!await _context.os.folderExists(_paths.ownersFolder)) {
      await _context.os.createFolder(_paths.ownersFolder);
    }
    for (var round = 1; ; round++) {
      try {
        _ownerLock = keptUntilReleased(await _context.os.lockFile(_ownerPath));
        // The owner file is flushed, with its folder chain, before any temp of
        // this instance is made. Where the folder flush is durable, a power cut
        // cannot keep a temp and lose its owner's entry. Where it is not (a
        // relaxed flush on a disk that orders but does not persist entries), a
        // power cut can, and the sweep removes that temp once it has gone
        // unchanged for lostOwnerGrace. The chain names the owners folder and
        // the reserved folder whether this instance made them or found them.
        //
        // The flush opens the file by its name, so it is also the look that the
        // locked file still has one: nobody else makes a file of this name, and
        // while the lock is held no sweep deletes it.
        await _context.os.flush(
          files: [_ownerPath],
          folders: _flusher.chainOf(_paths.ownersFolder),
          level: _context.durability,
        );
        return;
      } catch (error, stack) {
        // A failed attempt gives up the lock it took, so the next one takes it
        // afresh; the error reported is the attempt's own.
        final taken = _ownerLock;
        _ownerLock = null;
        if (taken != null) {
          try {
            await taken.release();
          } on Object {
            // Left to the next open: the owner file's lock is not kept past the
            // instance's life either way.
          }
        }
        // A sweep of another instance deleted the file between its making and
        // its lock: it is made again.
        if (round < _ownFileRounds &&
            error is FileSystemException &&
            _context.os.isAbsent(error)) {
          continue;
        }
        Error.throwWithStackTrace(error, stack);
      }
    }
  }

  /// How often [_takeOwnership] makes the file again. A sweep must fall between
  /// the making and the lock each time for one more round.
  static const int _ownFileRounds = 16;

  /// The owner a leftover's name carries: the 16 characters before its last 16,
  /// when the name ends in 32 lower-case hex characters; null otherwise.
  static String? ownerOf(String path) {
    final match = _ownedEnd.firstMatch(path);
    if (match == null) return null;
    return path.substring(match.start, match.start + 16);
  }

  static final RegExp _ownedEnd = RegExp('[0-9a-f]{32}\$');

  /// Whether the owner [owner] is gone: its lock is free. A gone owner's file
  /// goes with its lock, since no instance can take that id again.
  Future<bool> removeIfDead(String owner) =>
      _context.os.deleteFreeLock('${_paths.ownersFolder}/$owner');

  /// Gives the owner lock up and removes the owner file: no sweep can judge
  /// this owner alive after it. A failure to remove the file is left to the
  /// sweep.
  /// With [keepFile], the owner file stays for the sweep: a call in flight
  /// still uses the owner's name.
  Future<void> giveUp({bool keepFile = false}) async {
    final lock = _ownerLock;
    _ownerLock = null;
    if (lock != null) {
      // Windows cannot delete a file while its lock handle is open, and the
      // owner id is never reused, so releasing first is safe.
      await lock.release();
      if (keepFile) return;
      try {
        await _context.os.deleteFile(_ownerPath);
      } on FileSystemException {
        // Left for the sweep: no sweep can judge this owner alive now.
      }
    }
  }
}
