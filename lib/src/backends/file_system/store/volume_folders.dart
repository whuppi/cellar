import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show nameOf, parentOf;
import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    as fsnames;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/backup_setting.dart';
import 'package:cellar/src/backends/file_system/store/commit_clock.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/owners.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_flush.dart';
import 'package:cellar/src/backends/file_system/store/store_opening.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/backends/file_system/store/volume_tree_facts.dart';
import 'package:cellar/src/contract/capabilities/volume_host.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/volume.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;

/// The volumes a [VolumeFolders] hosts. A host of its own, not the backend
/// itself, since the backend's `delete` is an object's.
final class FileSystemVolumes implements VolumeHost {
  /// The host over [VolumeFolders].
  FileSystemVolumes(this._backend);

  final VolumeFolders _backend;

  @override
  Future<Volume> create(String key, {VolumeForm? form}) async {
    if (form != null && form != VolumeForm.directory) {
      throw CapabilityMissingError(
        key: key,
        capability: 'volumes',
        backend: 'FileSystemBackend',
        needed:
            'a volume on the filesystem is a folder, not an IndexedDB database',
      );
    }
    return _backend._volumeCreate(key);
  }

  @override
  Future<Set<VolumeForm>> forms() async => const {VolumeForm.directory};

  @override
  Future<List<String>> keys(String prefix) => _backend.keysUnder(prefix);

  @override
  Future<int?> size(String key) => _backend._volumeSize(key);

  @override
  Future<void> delete(String key) => _backend.delete(key);

  @override
  Future<void> copyTo(String key, VolumeHost dest, String destKey) async {
    await _backend._volumeCopyTo(key, _destination(dest), destKey);
  }

  @override
  Future<void> moveTo(String key, VolumeHost dest, String destKey) async {
    await _backend._volumeMoveTo(key, _destination(dest), destKey);
  }

  static VolumeFolders _destination(VolumeHost dest) {
    if (dest is FileSystemVolumes) return dest._backend;
    throw ArgumentError.value(
      dest,
      'dest',
      'a filesystem volume can only be copied or moved to a filesystem host',
    );
  }
}

/// The volumes of a bucket: folders an engine writes to by itself.
///
/// A volume is a folder under the reserved folder, where no key can lie and
/// no object operation looks: `volumes/<key>/.v<16 hex>/`. The `.v…` folder
/// is the volume's incarnation; its name is made once, when the volume comes
/// into being, and a delete removes the folder, so an engine still open on
/// it can never touch the volume a later `create` makes. The engine gets the
/// folder `data` inside it. A folder is a volume by the file `made` that cellar
/// writes last in it, never by its name alone: an engine that makes its old
/// path again makes a folder with no `made`, which is nobody's volume. It is
/// listed nowhere, blocks nothing, and the sweep at open removes it.
///
/// Every change of the volume space of a bucket holds one lock file,
/// `locks/10`, for its whole length: volume changes are rare, and one lock makes
/// the key's folders, which other keys share, safe to remove.
final class VolumeFolders {
  /// Made once by the backend, after the parts it works with.
  VolumeFolders({
    required this._backup,
    required this._clock,
    required this._context,
    required this._flusher,
    required this._gate,
    required this._opening,
    required this._owners,
    required this._paths,
  });
  final BackupSetting _backup;
  final CommitClock _clock;
  final StoreContext _context;
  final StoreFlush _flusher;
  final CommitGate _gate;
  final StoreOpening _opening;
  final Owners _owners;
  final StorePaths _paths;

  /// The folder of the key's incarnations: every volume change of the key
  /// happens in it.
  String folderOf(String key) => _volumeFolderOf(fsnames.pathOf(key));

  /// The folder of the volume whose key has the names [names], named as an
  /// object's folders are, so that two keys never share a folder on a disk
  /// that folds case.
  String _volumeFolderOf(List<String> names) =>
      '${_paths.volumesFolder}/${names.join('/')}';

  /// Runs [body] as a change holding the volume lock of this bucket.
  Future<T> _underVolumeLock<T>(
    Future<T> Function(MayChange change) body, {
    FutureOr<T> Function()? ifAbsent,
  }) => _gate.changing([CommitGate.volumeStripe], body, ifAbsent: ifAbsent);

  /// Runs [body] holding the volume lock of this bucket and of [other]. Two
  /// buckets are locked in the order of their folders' names, so two changes
  /// that name the same two buckets in opposite order never wait on each
  /// other; two instances of one folder hold its lock once. [body] is given the
  /// proof for this bucket, then the one for [other]: for two spellings of one
  /// folder, that proof is issued under the same lock by [other]'s own checked
  /// disk, so each path goes through the door of the store it lies in.
  Future<T> _underVolumeLocks<T>(
    VolumeFolders other,
    Future<T> Function(MayChange change, MayChange otherChange) body,
  ) async {
    if (identical(other, this) || await _isSameFolder(other)) {
      return _underVolumeLock(
        (change) async => body(change, await other._gate.underSameLocks()),
      );
    }
    if (_context.baseDir.compareTo(other._context.baseDir) < 0) {
      return _underVolumeLock(
        (change) =>
            other._underVolumeLock((otherChange) => body(change, otherChange)),
      );
    }
    return other._underVolumeLock(
      (otherChange) => _underVolumeLock((change) => body(change, otherChange)),
    );
  }

  /// Whether [other] is this store's folder under another spelling: the same
  /// text, or two folders that both exist and that the system says are one.
  Future<bool> _isSameFolder(VolumeFolders other) async {
    if (other._context.baseDir == _context.baseDir) return true;
    try {
      return await _context.os.folderExists(_context.baseDir) &&
          await _context.os.folderExists(other._context.baseDir) &&
          await _context.os.sameFile(_context.baseDir, other._context.baseDir);
    } on FileSystemException {
      return false;
    }
  }

  /// The path of the first incarnation of [key], by name, or null when the
  /// key has none. More than one exists only where file locks do not: the
  /// first by name is the volume, and the others are left as they are.
  Future<String?> _incarnationOf(String key) async {
    for (final wrapper in await _wrappersOf(key)) {
      if (await _isVolume(wrapper)) return wrapper;
    }
    return null;
  }

  /// Whether the folder [wrapper], named as an incarnation, is one.
  Future<bool> _isVolume(String wrapper) =>
      _context.os.fileExists(StorePaths.volumeMarkerOf(wrapper));

  /// The paths of every folder of [key] that is named as an incarnation, with
  /// a marker or not, sorted by name.
  Future<List<String>> _wrappersOf(String key) async {
    final folder = folderOf(key);
    final names = <String>[];
    try {
      await for (final entry in _context.os.listFolder(
        folder,
        recursive: false,
      )) {
        final name = nameOf(entry.path);
        if (!entry.isFile && StorePaths.isVolumeWrapperName(name)) {
          names.add(name);
        }
      }
    } on FileSystemException catch (error, stack) {
      if (!await _context.os.folderExists(folder)) return const [];
      Error.throwWithStackTrace(error, stack);
    }
    names.sort();
    return [for (final name in names) '$folder/$name'];
  }

  Future<Volume> _volumeCreate(String key) async {
    _context.checkNotDisposed();
    keys.validateNewKey(key);
    final path = await _opening.writing(key, () async {
      await _backup.ensure();
      return _underVolumeLock((change) async {
        final existing = await _incarnationOf(key);
        if (existing != null) {
          await _ensureData(change, existing);
          return existing;
        }
        final fresh = '${folderOf(key)}/.v${Owners.randomName()}';
        await _opening.ensureFormatMark(held: change);
        await _makeVolume(change, fresh);
        await _clock.count(change);
        // With no file locks another instance may have made one meanwhile: both
        // answer the first by name, when each made its own before the other
        // looks here.
        return await _incarnationOf(key) ?? fresh;
      });
    });
    return VolumeDirectory(
      key: key,
      path: _context.os.systemPath(StorePaths.volumeDataOf(path)),
    );
  }

  /// Makes the volume folder [wrapper]: the engine's folder, then the marker,
  /// the last name made, then one flush of both and of the names above them. A
  /// cut before the marker leaves a folder that is no volume.
  Future<void> _makeVolume(MayChange change, String wrapper) async {
    final data = StorePaths.volumeDataOf(wrapper);
    final marker = StorePaths.volumeMarkerOf(wrapper);
    await change.os.createFolder(data);
    await change.os.writeFile(marker, _markerBytes);
    await _context.os.flush(
      files: [marker],
      folders: _flusher.chainOf(data),
      level: _context.durability,
    );
  }

  /// What `made` holds. It is never read by this build.
  static final Uint8List _markerBytes = Uint8List.fromList(const [0x31, 0x0a]);

  /// Makes the engine's folder of the volume [wrapper] again when it is gone:
  /// an engine that removes the folder it was given has emptied its volume, and
  /// a power cut may keep the marker's name without the folder's.
  Future<void> _ensureData(MayChange change, String wrapper) async {
    final data = StorePaths.volumeDataOf(wrapper);
    if (await _context.os.folderExists(data)) return;
    await change.os.createFolder(data);
    await _flusher.chain(data);
  }

  /// The keys of the volumes under [prefix], sorted.
  Future<List<String>> keysUnder(String prefix) async {
    _context.checkNotDisposed();
    keys.validatePrefix(prefix);
    return _opening.reading(prefix, () async {
      final cut = prefix.lastIndexOf('/') + 1;
      final full = prefix.substring(0, cut);
      final startNames = full.isEmpty
          ? const <String>[]
          : fsnames.pathOf(full.substring(0, full.length - 1));
      final found = <String>{};
      // An incarnation is never entered: what an engine keeps in it is not a
      // key. Any other folder may hold more keys below it. The names of a
      // folder's path are the names its key is decoded from, split pieces
      // included.
      Future<void> walk(String folder, List<String> names) async {
        final folders = <FolderEntry>[];
        try {
          await for (final entry in _context.os.listFolder(
            folder,
            recursive: false,
          )) {
            if (!entry.isFile) folders.add(entry);
          }
        } on FileSystemException catch (error, stack) {
          if (!await _context.os.folderExists(folder)) return;
          Error.throwWithStackTrace(error, stack);
        }
        for (final entry in folders) {
          final name = nameOf(entry.path);
          if (StorePaths.isVolumeWrapperName(name)) {
            final key = names.isEmpty ? null : fsnames.keyOf(names);
            if (key != null && await _isVolume(entry.path)) found.add(key);
          } else {
            await walk(entry.path, [...names, name]);
          }
        }
      }

      final start = _volumeFolderOf(startNames);
      if (await _context.os.folderExists(start)) await walk(start, startNames);
      return [
        for (final key in found.toList()..sort())
          if (key.startsWith(prefix)) key,
      ];
    });
  }

  /// The bytes of the volume at [key], or null when it has none. A volume that
  /// goes while its files are counted has no size: the key is looked up again.
  Future<int?> _volumeSize(String key) async {
    _context.checkNotDisposed();
    keys.validateKey(key);
    return _opening.reading(key, () async {
      while (true) {
        final incarnation = await _incarnationOf(key);
        if (incarnation == null) return null;
        final bytes = await volumeTreeSize(_context, incarnation);
        if (bytes != null) return bytes;
      }
    });
  }

  /// Deletes the volume at [key]: one rename to the trash under the volume
  /// lock, and the removal of the tree with no lock held. A folder of the key
  /// that is no volume goes with it where it can ([isVolumeRemains]): an engine
  /// that holds a file open in one does not refuse the delete, which has nothing
  /// to do with it, and the sweep at open removes the folder.
  Future<void> delete(String key) async {
    _context.checkNotDisposed();
    keys.validateKey(key);
    final trashed = <String>[];
    try {
      await _opening.writing(
        key,
        () => _underVolumeLock(ifAbsent: () {}, (change) async {
          final unmarked = <String>[];
          for (final wrapper in await _wrappersOf(key)) {
            if (await _isVolume(wrapper)) {
              trashed.add(await _trashIncarnation(change, key, wrapper));
            } else {
              unmarked.add(wrapper);
            }
          }
          for (final wrapper in unmarked) {
            try {
              if (!await isVolumeRemains(_context, wrapper)) continue;
              trashed.add(await _trashIncarnation(change, key, wrapper));
            } on VolumeInUseError {
              // Left for the sweep at open.
            } on FileSystemException {
              // Left for the sweep at open.
            }
          }
          if (trashed.isNotEmpty) await _clock.count(change);
        }),
      );
    } finally {
      // The removal of a tree is long work, and no lock is held for it.
      for (final trash in trashed) {
        await _discardTrash(trash);
      }
    }
  }

  /// Takes the incarnation folder [incarnation] of [key] out of the volume
  /// space: one rename to the trash, flushed, and the key's empty folders
  /// removed. Answers the folder's place in the trash, which [_discardTrash]
  /// removes once the caller has let go of the lock. A rename the system
  /// refuses because a file is open in the folder (Windows) throws
  /// [VolumeInUseError] with nothing changed. The caller holds the volume
  /// lock.
  Future<String> _trashIncarnation(
    MayChange change,
    String key,
    String incarnation,
  ) async {
    final trash = '${_paths.trashFolder}/${nameOf(incarnation).substring(2)}';
    await _flusher.namesOf(await change.os.createFolder(_paths.trashFolder));
    try {
      await change.os.renameFolder(incarnation, trash);
    } on FileSystemException catch (error, stack) {
      if (_context.os.isFolderInUse(error)) throw VolumeInUseError([key]);
      Error.throwWithStackTrace(error, stack);
    }
    await _flusher.folders({parentOf(incarnation), _paths.trashFolder});
    await _removeEmptyKeyFolders(change, key);
    return trash;
  }

  /// Removes what [_trashIncarnation] put in the trash, with no lock held. A
  /// removal that fails leaves the folder there for the sweep at open, and the
  /// volume is gone all the same. A build that may not change the store leaves
  /// the trash where it is.
  Future<void> _discardTrash(String trash) async {
    try {
      final change = await _gate.mayFillOrNull();
      if (change == null) return;
      await change.os.deleteFolder(trash, recursive: true);
      await _flusher.folders({_paths.trashFolder});
    } on FileSystemException {
      // The sweep at open removes it.
    }
  }

  /// Removes the folders of [key] that no incarnation and no other key's
  /// folder keeps, from the key's own up to the volumes folder, and flushes
  /// the one that lost the last of them. The caller holds the volume lock, so
  /// no other change makes a folder here while it empties.
  Future<void> _removeEmptyKeyFolders(MayChange change, String key) async {
    var folder = folderOf(key);
    while (folder.length > _paths.volumesFolder.length) {
      var removed = true;
      try {
        await change.os.deleteFolder(folder, recursive: false);
      } on FileSystemException {
        // A folder gone already counts as removed; one that is still there
        // stops the climb.
        removed = await isGoneNow(_context.os, folder);
      }
      if (!removed) break;
      folder = parentOf(folder);
    }
    await _flusher.folders({folder});
  }

  Future<void> _volumeCopyTo(
    String key,
    VolumeFolders dest,
    String destKey,
  ) async {
    _context.checkNotDisposed();
    dest._context.checkNotDisposed();
    keys.validateKey(key);
    keys.validateNewKey(destKey);
    await _opening.writing(key, () async {
      final source = await _incarnationOf(key);
      if (source == null) throw ObjectNotFoundError(key);
      if (await dest._incarnationOf(destKey) != null) {
        throw KeyConflictError(destKey, conflictsWith: destKey);
      }
      await dest._backup.ensure();
      final staging = await _stage(key, source, dest);
      try {
        await dest._underVolumeLock((change) async {
          await dest._adopt(change, staging, destKey);
          await dest._clock.count(change);
        });
      } catch (error, stack) {
        await dest._discardStaging(staging);
        Error.throwWithStackTrace(error, stack);
      }
    });
  }

  /// Copies the files of [source], the incarnation of [key], into a new folder
  /// in the staging folder of [dest], flushes it, and answers its path. Every
  /// file's size and modification time are taken before and after, and a
  /// change in any of them (an engine wrote meanwhile) removes the copy and
  /// throws [VolumeInUseError]: it is a net, not a promise, since a live engine
  /// can change a file after the second look. A link, a pipe, or a file whose
  /// name no path can say fails the copy too, and is never left out of it. The folder is left in place
  /// on every other failure for [_discardStaging] by the caller.
  Future<String> _stage(String key, String source, VolumeFolders dest) async {
    final before = await volumeTreeFacts(_context, source);
    await dest._owners.take();
    final staging = '${dest._paths.stagingFolder}/${dest._owners.tempName()}';
    final fill = await dest._gate.mayFill();
    try {
      final created = await fill.os.createFolder(staging);
      final folders = <String>{staging, ...created};
      final copied = <String>[];
      final entries = [
        await for (final entry in _context.os.listFolder(
          source,
          recursive: true,
        ))
          entry,
      ]..sort((a, b) => a.path.compareTo(b.path));
      for (final entry in entries) {
        final below = entry.path.substring(source.length);
        // A pipe is never opened: a read of one waits for its writer.
        if (before.unread.contains(below)) continue;
        final path = '$staging$below';
        if (entry.isFile) {
          try {
            await fill.os.copyFile(entry.path, path);
          } on FileSystemException catch (error, stack) {
            // A file gone since it was listed: the check after the copy sees
            // the change and refuses the copy.
            if (!await isGoneNow(_context.os, entry.path)) {
              Error.throwWithStackTrace(error, stack);
            }
            continue;
          }
          copied.add(path);
        } else {
          await fill.os.createFolder(path);
          folders.add(path);
        }
      }
      final after = await volumeTreeFacts(_context, source);
      if (!sameVolumeTreeFacts(before, after)) {
        // A folder that is gone was deleted meanwhile, which is no engine's
        // write.
        if (!await _context.os.folderExists(source)) {
          throw ObjectNotFoundError(key);
        }
        throw VolumeInUseError([key]);
      }
      refuseUnread(_context, source, after);
      if (!await _isVolume(staging)) {
        throw FileSystemException('The copy holds no volume marker', staging);
      }
      await dest._context.os.flush(
        files: copied,
        folders: [for (final folder in folders) folder],
        level: dest._context.durability,
      );
      await dest._flusher.folders({
        dest._paths.stagingFolder,
        for (final folder in created) parentOf(folder),
      });
      return staging;
    } catch (error, stack) {
      await dest._discardStaging(staging);
      // Another instance deleted the volume while it was copied: the key has
      // none now, and the listing or the copy that failed says nothing more.
      if (error is FileSystemException &&
          !await _context.os.folderExists(source)) {
        throw ObjectNotFoundError(key);
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Renames the staged folder [staging] into place as the new incarnation of
  /// [destKey] and flushes both folders. The caller holds the volume lock. A
  /// volume at the key already is a conflict, found under the lock. A staged
  /// folder that is gone (another instance's sweep, with no file locks) is a
  /// [WriteError] for [destKey]: nothing is put in place.
  Future<void> _adopt(MayChange change, String staging, String destKey) async {
    if (await _incarnationOf(destKey) != null) {
      throw KeyConflictError(destKey, conflictsWith: destKey);
    }
    final removed = WriteError(
      destKey,
      cause: 'the staged copy was removed before it was put in place',
    );
    if (!await _context.os.folderExists(staging)) throw removed;
    final folder = folderOf(destKey);
    await change.os.createFolder(folder);
    // The destination's chain is on the disk before the staged folder takes
    // its name: a crash must not lose the folder the volume is moved into.
    await _flusher.chain(folder);
    try {
      await change.os.renameFolder(staging, '$folder/.v${Owners.randomName()}');
    } on FileSystemException catch (error, stack) {
      if (!await _context.os.folderExists(staging)) throw removed;
      Error.throwWithStackTrace(error, stack);
    }
    await _flusher.folders({folder, _paths.stagingFolder});
  }

  /// Removes the staged folder [staging]; a failure is ignored, and the sweep
  /// at open removes what stays.
  Future<void> _discardStaging(String staging) async {
    try {
      final change = await _gate.mayCleanUp();
      if (change == null) return;
      if (await _context.os.folderExists(staging)) {
        await change.os.deleteFolder(staging, recursive: true);
      }
    } on FileSystemException {
      // Left for the sweep at open.
    }
  }

  Future<void> _volumeMoveTo(
    String key,
    VolumeFolders dest,
    String destKey,
  ) async {
    _context.checkNotDisposed();
    dest._context.checkNotDisposed();
    keys.validateKey(key);
    keys.validateNewKey(destKey);
    // Folders that a lock was let go of before their removal.
    final trashed = <(VolumeFolders, String)>[];
    String? staged;
    try {
      await _opening.writing(key, () async {
        if (await _incarnationOf(key) == null) throw ObjectNotFoundError(key);
        await dest._backup.ensure();
        final crossing = await _underVolumeLocks(
          dest,
          (change, destChange) =>
              _moveLocked(change, destChange, key, dest, destKey),
        );
        if (crossing == null) return;
        // The two folders are on different filesystems: a copy that commits,
        // then a delete of the source. The copy is made with no lock held;
        // under the locks only what must be checked and renamed is done.
        final copy = staged = await _stage(key, crossing, dest);
        await _underVolumeLocks(dest, (change, destChange) async {
          final now = await _incarnationOf(key);
          if (now == null) throw ObjectNotFoundError(key);
          if (now != crossing) throw VolumeInUseError([key]);
          await dest._adopt(destChange, copy, destKey);
          // Every file and folder of the copy is flushed, its marker included.
          await dest._flusher.orderBefore(then: _context.baseDir);
          await dest._clock.count(destChange);
          try {
            trashed.add((this, await _trashIncarnation(change, key, crossing)));
            await _clock.count(change);
          } on VolumeInUseError catch (error, stack) {
            // The source cannot go from under an engine: take the committed
            // copy back, so the move has changed nothing.
            final made = await dest._incarnationOf(destKey);
            if (made != null) {
              trashed.add((
                dest,
                await dest._trashIncarnation(destChange, destKey, made),
              ));
            }
            Error.throwWithStackTrace(error, stack);
          }
        });
      });
    } finally {
      final left = staged;
      if (left != null) await dest._discardStaging(left);
      for (final (owner, trash) in trashed) {
        await owner._discardTrash(trash);
      }
    }
  }

  /// Counts a move: one change of this bucket, and one of [dest] when it is
  /// another bucket. A move within one bucket counts once.
  Future<void> _countMove(
    MayChange change,
    MayChange destChange,
    VolumeFolders dest,
  ) async {
    await _clock.count(change);
    if (identical(dest, this) || await _isSameFolder(dest)) return;
    await dest._clock.count(destChange);
  }

  /// The move of `_volumeMoveTo`, run holding the volume lock of both buckets:
  /// one rename of the incarnation folder to a new incarnation under [destKey].
  /// Answers null when it is done, and the path of the source's incarnation
  /// when the system says the two folders are on different filesystems and
  /// the volume must be copied.
  Future<String?> _moveLocked(
    MayChange change,
    MayChange destChange,
    String key,
    VolumeFolders dest,
    String destKey,
  ) async {
    final source = await _incarnationOf(key);
    if (source == null) throw ObjectNotFoundError(key);
    if (await dest._incarnationOf(destKey) != null) {
      throw KeyConflictError(destKey, conflictsWith: destKey);
    }
    final folder = dest.folderOf(destKey);
    final target = '$folder/.v${Owners.randomName()}';
    await destChange.os.createFolder(folder);
    await dest._flusher.chain(folder);
    try {
      await change.os.renameFolderInto(dest._context.os, source, target);
    } on FileSystemException catch (error, stack) {
      if (_context.os.isFolderInUse(error)) throw VolumeInUseError([key]);
      if (!_context.os.isCrossDevice(error)) {
        Error.throwWithStackTrace(error, stack);
      }
      // The copy that follows can refuse: no folder of the key stays for it.
      await dest._removeEmptyKeyFolders(destChange, destKey);
      return source;
    }
    await _flusher.folders({parentOf(source)});
    await dest._flusher.folders({folder});
    await _removeEmptyKeyFolders(change, key);
    await _countMove(change, destChange, dest);
    return null;
  }
}
