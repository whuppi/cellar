import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show nameOf, parentOf;
import 'package:cellar/src/backends/file_system/format/file_system_format.dart'
    show formatMarkTempName;
import 'package:cellar/src/backends/file_system/format/file_system_ladder.dart'
    show isOlderSidecar;
import 'package:cellar/src/backends/file_system/format/file_system_names_rung.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/names_upgrade.dart';
import 'package:cellar/src/backends/file_system/store/object_pairs.dart';
import 'package:cellar/src/backends/file_system/store/older_temps.dart';
import 'package:cellar/src/backends/file_system/store/own_files.dart';
import 'package:cellar/src/backends/file_system/store/owners.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_flush.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/backends/file_system/store/volume_tree_facts.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/event_loop/loop_share.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;

/// What kept a folder from being removed: the file at `path`, or the folder
/// `path` itself, which the system did not remove for the reason `refusal`.
typedef InTheWay = ({String path, FileSystemException? refusal});

/// What [LeftoverSweep.removeEmptyFolders] left in the way, with the lock files
/// of all keys held.
enum Left {
  /// A temp that a live instance is filling.
  liveTemp,

  /// A file of cellar's of which it is not known whether a writer is at work on
  /// it: the system has no file locks, or the file of the temp's owner is gone.
  unknown,

  /// A file that no later try gets past: one that is not cellar's, or a temp of
  /// an earlier build that may be the only copy of an object.
  staying,
}

/// Removes what dead instances left: temps, metadata with no object, staged and
/// trashed volumes, folders that are no volume, handle folders. It removes what
/// a lock proves dead, and what has not changed for a day where no lock can tell:
/// a leftover whose owner file is missing, and an unmarked volume folder on a
/// system without file locks. On such a system the opening's sweep removes
/// every other instance's temps, staging folders and handles, and no other does.
final class LeftoverSweep {
  /// Made once by the backend, after the parts it works with.
  LeftoverSweep({
    required this._context,
    required this._flusher,
    required this._gate,
    required this._names,
    required this._ownFiles,
    required this._owners,
    required this._pairs,
    required this._paths,
  });
  final StoreContext _context;
  final StoreFlush _flusher;
  final CommitGate _gate;
  final NamesUpgrade _names;
  final OwnFiles _ownFiles;
  final Owners _owners;
  final ObjectPairs _pairs;
  final StorePaths _paths;

  late final OlderTemps _olderTemps = OlderTemps(
    context: _context,
    gate: _gate,
    paths: _paths,
  );

  /// How many metadata files of an earlier build with no object beside them
  /// the running sweep removed.
  int _olderRemoved = 0;

  /// Removes [folder] and the folders under it when none holds a file, and
  /// answers null when it did, else what stopped it. A file of any
  /// kind (a temp another writer is filling, a metadata file a move has just
  /// prepared) stops it where it is, unless it is a leftover of a crash that a
  /// lock proves dead: [_removeLeftover] removes that.
  Future<InTheWay?> removeEmptyFolders(
    MayChange change,
    DateTime? deletionNow,
    String folder,
  ) async {
    final entries = await _context.os
        .listFolder(folder, recursive: false)
        .toList();
    for (final entry in entries) {
      if (entry.isFile) {
        if (await _removeLeftover(
          change,
          deletionNow,
          entry.path,
          atOpen: false,
        )) {
          continue;
        }
        return (path: entry.path, refusal: null);
      }
      final stopped = await removeEmptyFolders(change, deletionNow, entry.path);
      if (stopped != null) return stopped;
    }
    try {
      await change.os.deleteFolder(folder, recursive: false);
    } on FileSystemException catch (error) {
      // Gone already, removed by another instance: that is the outcome wanted.
      if (await isGoneNow(_context.os, folder)) return null;
      return (path: folder, refusal: error);
    }
    return null;
  }

  /// What the file at [path] is, which [removeEmptyFolders] left while every
  /// key's lock was held.
  Future<Left> kindOf(String path) async {
    // One of an earlier build goes unless it may be the only copy.
    if (_context.os.isOlderWriteTemp(path)) return Left.staying;
    if (_paths.isWriteTemp(path)) {
      final owner = Owners.ownerOf(path);
      final lives =
          _context.os.lockSupported &&
          owner != null &&
          await _owners.hasFile(owner);
      return lives ? Left.liveTemp : Left.unknown;
    }
    // Metadata of cellar's with no object beside it goes where there are file
    // locks, unless its name gives no key.
    if (_context.os.lockSupported || !path.endsWith(keys.sidecarSuffix)) {
      return Left.staying;
    }
    final bytes = await _pairs.readFileIfPresent(path);
    return bytes == null || await _ownFiles.isLeftMetadata(path, bytes)
        ? Left.unknown
        : Left.staying;
  }

  /// Removes the file at [path] when it is a write temp or a metadata file
  /// with no object beside it and a lock proves its owner gone. Answers
  /// whether the file is gone. A file cellar cannot tell is its own is never
  /// removed; see [_removeIfOld].
  Future<bool> _removeLeftover(
    MayChange change,
    DateTime? deletionNow,
    String path, {
    required bool atOpen,
  }) async {
    if (_context.os.isOlderWriteTemp(path)) {
      return _olderTemps.remove(change, path);
    }
    final isTemp = _paths.isWriteTemp(path);
    final isOrphanMetadata =
        !isTemp &&
        path.endsWith(keys.sidecarSuffix) &&
        !await _context.os.fileExists(
          path.substring(0, path.length - keys.sidecarSuffix.length),
        );
    if (!isTemp && !isOrphanMetadata) return false;
    return _removeIfOld(
      change,
      deletionNow,
      path,
      isMetadata: isOrphanMetadata,
      atOpen: atOpen,
    );
  }

  /// Removes the file at [path], a write temp or a metadata file with no
  /// object beside it, when a lock proves it dead. A metadata file is read
  /// first, and removed only when its whole content is a sidecar as cellar
  /// writes one: a caller's object another program stored under such a key
  /// is kept. Answers whether the file is gone.
  Future<bool> _removeIfOld(
    MayChange change,
    DateTime? deletionNow,
    String path, {
    required bool isMetadata,
    required bool atOpen,
  }) async {
    final facts = await _context.os.statFile(path);
    if (facts == null) return true;
    if (!isMetadata) {
      return _removeTempIfOld(change, deletionNow, path, facts, atOpen: atOpen);
    }
    final body = path.substring(0, path.length - keys.sidecarSuffix.length);
    if (!body.startsWith('${_context.baseDir}/')) return false;
    if (!_context.os.lockSupported) {
      if (!atOpen) return false;
      if (await _context.os.fileExists(body)) return false;
      final bytes = await _pairs.readFileIfPresent(path);
      if (bytes == null) return true;
      if (!await _ownFiles.isLeftMetadata(path, bytes)) return false;
      await change.os.deleteFile(path);
      if (isOlderSidecar(bytes)) _olderRemoved++;
      return true;
    }
    final seen = await _pairs.readFileIfPresent(path);
    if (seen == null) return true;
    if (!await _ownFiles.isLeftMetadata(path, seen)) return false;
    final bodyKey = _paths.keyOfListedPath(body);
    if (bodyKey == null) return false;
    final release = await _gate.holdStripeIfFree(
      bodyKey,
      alreadyHeld: change.stripes,
    );
    if (release == null) return false;
    try {
      // Every commit and every delete of the key holds the same stripe lock
      // while it moves body and sidecar; under it they are a pair or leftover.
      if (await _context.os.fileExists(body)) return false;
      final again = await _pairs.readFileIfPresent(path);
      if (again == null) return true;
      if (!ObjectPairs.sameBytes(seen, again)) return false;
      await change.os.deleteFile(path);
      if (isOlderSidecar(seen)) _olderRemoved++;
      return true;
    } finally {
      await release();
    }
  }

  /// Removes a temp whose [owner] is gone: its lock is free, and the file is
  /// still the one [facts] describe. An owner that is alive, and this instance
  /// itself, keep their temps. Object temps and mark temps share this rule.
  Future<bool> _removeOwnedTempIfGone(
    MayChange change,
    DateTime? deletionNow,
    String path,
    FileFacts facts,
    String owner, {
    required bool atOpen,
  }) async {
    if (owner == _owners.id) return false;
    // A name that carries an owner whose owner file is missing is not provably
    // this build's: it stays.
    if (!await _owners.isGoneOrLost(
      owner,
      modified: facts.modified,
      deletionNow: deletionNow,
      atOpen: atOpen,
    )) {
      return false;
    }
    final dead = _owners.sweeping;
    final again = await _context.os.statFile(path);
    if (again == null) return true;
    if (!_pairs.sameBody(facts, again)) {
      dead?.kept.add(owner);
      return false;
    }
    await change.os.deleteFile(path);
    return true;
  }

  /// Removes a write temp when its owner is gone, or, for a temp with no
  /// owner, while holding the key's stripe lock and seeing the same file.
  Future<bool> _removeTempIfOld(
    MayChange change,
    DateTime? deletionNow,
    String path,
    FileFacts facts, {
    required bool atOpen,
  }) async {
    if (!_context.os.lockSupported) {
      if (!atOpen) return false;
      await change.os.deleteFile(path);
      return true;
    }
    final owner = Owners.ownerOf(path);
    if (owner != null) {
      return _removeOwnedTempIfGone(
        change,
        deletionNow,
        path,
        facts,
        owner,
        atOpen: atOpen,
      );
    }
    final key = _paths.keyOfWriteTemp(path);
    if (key == null) return false;
    final release = await _gate.holdStripeIfFree(
      key,
      alreadyHeld: change.stripes,
    );
    if (release == null) return false;
    try {
      final again = await _context.os.statFile(path);
      if (again == null) return true;
      if (!_pairs.sameBody(facts, again)) return false;
      await change.os.deleteFile(path);
      return true;
    } finally {
      await release();
    }
  }

  /// One whole sweep. [atOpen] says it is the opening step's, the only one that
  /// removes anything where the system has no file locks.
  Future<void> sweep({required bool atOpen, DateTime? deletionNow}) async {
    // One epoch check, here: a sweep an older build began before a raise may
    // finish, since it removes only names the spec lets any build remove.
    final change = await _gate.mayFillOrNull();
    if (change == null) return;
    final dead = _owners.sweeping = DeadOwners();
    try {
      if (_context.isDisposed) return;
      await change.os.sweepTombstones(_context.baseDir);
      if (_context.isDisposed) return;
      _olderRemoved = 0;
      await _sweepWriteTemps(change, deletionNow, atOpen: atOpen);
      if (_olderRemoved > 0) {
        final removed = _olderRemoved;
        tell(
          () => _context.onNotice?.call(
            StorageNotice(
              'cellar: removed $removed metadata files that an earlier build '
              'left with no object beside them',
            ),
          ),
        );
      }
      if (_context.isDisposed) return;
      await _sweepVolumeSpaces(change, deletionNow, atOpen: atOpen);
      if (_context.isDisposed) return;
      await _sweepUnmarkedVolumes(deletionNow, atOpen: atOpen);
      if (_context.isDisposed) return;
      await _sweepHandles(change, deletionNow, atOpen: atOpen);
      if (_context.isDisposed) return;
      if (atOpen) await _sweepMarkTemps(change, deletionNow);
    } finally {
      _owners.sweeping = null;
    }
    await _owners.forgetDead(dead);
  }

  /// What is directly in [folder], a folder of cellar's own, under a name the
  /// format lists. Every sweep of such a folder lists it here: anything else in
  /// it was put there by someone else and stays, with no notice, since nobody
  /// has to act on it.
  Future<List<FolderEntry>> _ownEntries(String folder) async => [
    await for (final entry in _context.os.listFolder(folder, recursive: false))
      if (_context.os.isOwnName(entry.path)) entry,
  ];

  /// Removes the format mark temps a crash left in the reserved folder, by the
  /// rule the object temps follow: a temp goes when its owner is gone. Only the
  /// opening runs it, before any write of this instance's mark.
  Future<void> _sweepMarkTemps(MayChange change, DateTime? deletionNow) async {
    if (!await _context.os.folderExists(_paths.reservedFolder)) return;
    final temps = [
      for (final entry in await _ownEntries(_paths.reservedFolder))
        if (entry.isFile && formatMarkTempName.hasMatch(nameOf(entry.path)))
          entry.path,
    ];
    for (final path in temps) {
      try {
        if (!_context.os.lockSupported) {
          await change.os.deleteFile(path);
          continue;
        }
        final facts = await _context.os.statFile(path);
        if (facts == null) continue;
        final owner = formatMarkTempName.firstMatch(nameOf(path))!.group(1)!;
        await _removeOwnedTempIfGone(
          change,
          deletionNow,
          path,
          facts,
          owner,
          atOpen: true,
        );
      } on FileSystemException {
        // Left for the next open.
      }
    }
  }

  /// Walks the objects' files, never the folder of cellar's own files: what an
  /// engine keeps in a volume is not cellar's to judge.
  ///
  /// The walk of the open sweep meets every name, so it also finds a plain one
  /// that an older build wrote after the upgrade: the names rung then runs once
  /// more, and the walk is taken again.
  Future<void> _sweepWriteTemps(
    MayChange change,
    DateTime? deletionNow, {
    required bool atOpen,
  }) async {
    if (!await _context.os.folderExists(_context.baseDir)) return;
    var (files, plain) = await _sweepWalk();
    // The names rung of this open already ran over these names, and a volume
    // that refused them is not asked again within the same open.
    if (atOpen && plain && !_names.ranThisOpen) {
      await _names.renameAll(marked: true);
      (files, _) = await _sweepWalk();
    }
    final onlyCopies = <String>[];
    var asked = 0;
    for (final path in files) {
      if (++asked % 256 == 0) {
        if (LoopShare.due() case final turn?) await turn;
      }
      if (_context.isDisposed) return;
      final isOlder = _context.os.isOlderWriteTemp(path);
      final isTemp = isOlder || _paths.isWriteTemp(path);
      if (!isTemp &&
          (!path.endsWith(keys.sidecarSuffix) ||
              files.contains(
                path.substring(0, path.length - keys.sidecarSuffix.length),
              ))) {
        continue;
      }
      try {
        if (isOlder) {
          if (!await _olderTemps.remove(change, path) &&
              _context.os.olderWriteDeletedFirst) {
            onlyCopies.add(path);
          }
          continue;
        }
        await _removeIfOld(
          change,
          deletionNow,
          path,
          isMetadata: !isTemp,
          atOpen: atOpen,
        );
      } on FileSystemException catch (error, stack) {
        // A sweep that was asked for says what it could not remove.
        if (!atOpen) Error.throwWithStackTrace(error, stack);
        // Left for the next sweep, and the owner's file with it: what cannot
        // be removed stops no operation, since no read ever answers it.
        final owner = isTemp ? Owners.ownerOf(path) : null;
        if (owner != null) _owners.sweeping?.kept.add(owner);
      }
    }
    if (atOpen) _olderTemps.tellOfOnlyCopies(onlyCopies);
  }

  /// Every file outside the reserved folder, and whether any name is plain.
  Future<(Set<String> files, bool plain)> _sweepWalk() async {
    final files = <String>{};
    var plain = false;
    void meet(FolderEntry entry) {
      plain = plain || FileSystemNamesRung.looksPlain(entry);
      if (entry.isFile) files.add(entry.path);
    }

    await for (final entry in _context.os.listFolder(
      _context.baseDir,
      recursive: false,
    )) {
      if (_paths.isReservedName(entry.path)) continue;
      meet(entry);
      if (entry.isFile) continue;
      await _context.os.listFolder(entry.path, recursive: true).forEach(meet);
    }
    return (files, plain);
  }

  /// Removes the handle folders of instances that are gone: a folder whose
  /// owner's lock is free. Where the system has no file locks, every other
  /// instance's folder goes at the opening step and none during a run. This
  /// instance's own folder stays.
  Future<void> _sweepHandles(
    MayChange change,
    DateTime? deletionNow, {
    required bool atOpen,
  }) async {
    if (!await _context.os.folderExists(_paths.handlesFolder)) return;
    final instances = [
      for (final entry in await _ownEntries(_paths.handlesFolder))
        if (!entry.isFile) entry.path,
    ];
    for (final key in instances) {
      if (_context.isDisposed) return;
      final owner = key.substring(_paths.handlesFolder.length + 1);
      if (owner == _owners.id) continue;
      try {
        if (_context.os.lockSupported) {
          final modified = await _context.os.statFolder(key);
          if (modified == null) continue;
          if (!await _owners.isGoneOrLost(
            owner,
            modified: modified,
            deletionNow: deletionNow,
            atOpen: atOpen,
          )) {
            continue;
          }
        } else if (!atOpen) {
          continue;
        }
        await change.os.deleteFolder(key, recursive: true);
      } on FileSystemException {
        // Left for the next sweep, and the owner's file with it.
        _owners.sweeping?.kept.add(owner);
      }
    }
  }

  /// Removes the contents of the trash and the staging folders, since nothing
  /// else puts anything there. What a delete left in the trash goes at once. A
  /// staging folder is another instance's copy that may still be filling it, so
  /// it goes only when its owner's lock is free (or, where the system has no
  /// file locks, at the opening step). A copy that is swept meanwhile finds its
  /// staged folder gone and fails. A file a dead engine's process still holds
  /// stays for the next sweep.
  Future<void> _sweepVolumeSpaces(
    MayChange change,
    DateTime? deletionNow, {
    required bool atOpen,
  }) async {
    for (final folder in [_paths.trashFolder, _paths.stagingFolder]) {
      if (!await _context.os.folderExists(folder)) continue;
      final entries = await _ownEntries(folder);
      if (folder == _paths.trashFolder && entries.isNotEmpty) {
        // An object folder in the trash may come from a delete that stopped
        // before it flushed its rename. A power cut that lost the rename and
        // kept a removal below would bring back a part of the folder.
        await _flusher.foldersInFull({folder});
      }
      for (final entry in entries) {
        if (_context.isDisposed) return;
        try {
          if (folder == _paths.stagingFolder) {
            if (!await _stagingGone(
              entry.path,
              atOpen: atOpen,
              deletionNow: deletionNow,
            )) {
              continue;
            }
          }
          if (entry.isFile) {
            await change.os.deleteFile(entry.path);
          } else {
            await change.os.deleteFolder(entry.path, recursive: true);
          }
        } on FileSystemException {
          // Left for the next open, and the owner's file with it.
          final owner = folder == _paths.stagingFolder
              ? Owners.ownerOf(entry.path)
              : null;
          if (owner != null) _owners.sweeping?.kept.add(owner);
        }
      }
      await _flusher.folders({folder});
    }
  }

  /// Removes the folders named as a volume that hold no marker, then the key
  /// folders that emptied. Such a folder is one an engine made again at its old
  /// path, or a create that a crash cut, and holds nothing beside `data`. One
  /// that does stays.
  ///
  /// The proof is the volume lock, which every create holds from its first
  /// folder to its flush: under it a folder without a marker is no create in
  /// flight. Only the opening asks, and it does not wait: a lock another
  /// instance holds leaves the work to the next open. Where the system has no
  /// file locks nothing proves it, so the folder goes only when nothing in it
  /// changed for [lostOwnerGrace] before [deletionNow], which the sweeps of a
  /// run are given and the opening is not.
  Future<void> _sweepUnmarkedVolumes(
    DateTime? deletionNow, {
    required bool atOpen,
  }) async {
    if (!atOpen && _context.os.lockSupported) return;
    try {
      final found = await _unmarkedUnder(_paths.volumesFolder);
      if (found.isEmpty) return;
      await _gate.changingOrNull(
        [CommitGate.volumeStripe],
        wait: Duration.zero,
        (change) async {
          for (final wrapper in found) {
            if (_context.isDisposed) return;
            await _removeUnmarked(change, wrapper, deletionNow);
          }
        },
      );
    } on FileSystemException {
      // The lock is held, or a folder cannot be read: left for the next open.
    }
  }

  /// The folders named as a volume under [folder] that hold no marker. A folder
  /// named as a volume is never entered.
  Future<List<String>> _unmarkedUnder(String folder) async {
    if (!await _context.os.folderExists(folder)) return const [];
    final folders = [
      for (final entry in await _ownEntries(folder))
        if (!entry.isFile) entry.path,
    ];
    final found = <String>[];
    for (final path in folders) {
      if (!StorePaths.isVolumeWrapperName(nameOf(path))) {
        found.addAll(await _unmarkedUnder(path));
      } else if (!await _context.os.fileExists(
        StorePaths.volumeMarkerOf(path),
      )) {
        found.add(path);
      }
    }
    return found;
  }

  /// Removes [wrapper] when it still holds nothing but the engine's folder
  /// ([isVolumeRemains]), and the key folders above it that emptied. The caller
  /// holds the volume lock.
  Future<void> _removeUnmarked(
    MayChange change,
    String wrapper,
    DateTime? deletionNow,
  ) async {
    try {
      // Asked here, since a system without locks is known by the first lock.
      if (!_context.os.lockSupported) {
        if (deletionNow == null) return;
        final changed = await _lastChangeIn(wrapper);
        if (changed == null ||
            !changed.add(lostOwnerGrace).isBefore(deletionNow)) {
          return;
        }
      }
      if (!await isVolumeRemains(_context, wrapper)) return;
      await change.os.deleteFolder(wrapper, recursive: true);
    } on FileSystemException {
      // An engine holds a file open in it: left for a later open.
      return;
    }
    var folder = parentOf(wrapper);
    while (folder.length > _paths.volumesFolder.length) {
      try {
        await change.os.deleteFolder(folder, recursive: false);
      } on FileSystemException {
        break;
      }
      folder = parentOf(folder);
    }
    await _flusher.folders({folder});
  }

  /// The latest modification time of [folder] and of everything in it, or null
  /// when it is gone.
  Future<DateTime?> _lastChangeIn(String folder) async {
    var last = await _timeOf(folder);
    if (last == null) return null;
    await for (final entry in _context.os.listFolder(folder, recursive: true)) {
      final time = await _timeOf(entry.path);
      if (time != null && time.isAfter(last!)) last = time;
    }
    return last;
  }

  /// Whether the staging folder at [path] belongs to an instance proven gone.
  Future<bool> _stagingGone(
    String path, {
    required bool atOpen,
    required DateTime? deletionNow,
  }) async {
    if (!_context.os.lockSupported) return atOpen;
    final owner = Owners.ownerOf(path);
    if (owner == null) return false;
    if (owner == _owners.id) return false;
    final modified = await _timeOf(path);
    if (modified == null) return false;
    return _owners.isGoneOrLost(
      owner,
      modified: modified,
      deletionNow: deletionNow,
      atOpen: atOpen,
    );
  }

  /// The modification time of the file or folder at [path], or null when it is
  /// gone.
  Future<DateTime?> _timeOf(String path) async {
    final file = await _context.os.statFile(path);
    if (file != null) return file.modified;
    return _context.os.statFolder(path);
  }
}
