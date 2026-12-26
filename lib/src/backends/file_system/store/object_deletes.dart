import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show nameOf, parentOf;
import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    as fsnames;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_clock.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/object_listing.dart';
import 'package:cellar/src/backends/file_system/store/object_pairs.dart';
import 'package:cellar/src/backends/file_system/store/own_files.dart';
import 'package:cellar/src/backends/file_system/store/owners.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_flush.dart';
import 'package:cellar/src/backends/file_system/store/store_opening.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;

/// What one prefix delete took out of the store and has still to flush.
final class _Removed {
  /// The folders that lost an entry some other way than by a rename.
  final Set<String> changed = {};

  /// The folders that lost a folder to the trash.
  final Set<String> parents = {};

  /// The folders in the trash.
  final List<String> asides = [];
}

/// Deletes an object or a prefix.
final class ObjectDeletes {
  /// Made once by the backend, after the parts it works with.
  ObjectDeletes({
    required this._clock,
    required this._context,
    required this._flusher,
    required this._gate,
    required this._listing,
    required this._opening,
    required this._ownFiles,
    required this._pairs,
    required this._paths,
  });
  final CommitClock _clock;
  final StoreContext _context;
  final StoreFlush _flusher;
  final CommitGate _gate;
  final ObjectListing _listing;
  final StoreOpening _opening;
  final OwnFiles _ownFiles;
  final ObjectPairs _pairs;
  final StorePaths _paths;

  /// What `FileSystemBackend.delete` does.
  Future<void> delete(String key, {String? ifMatch}) async {
    _context.checkNotDisposed();
    final file = _paths.file(key);
    await _opening.writing(
      key,
      () => _gate.queue.run(
        file,
        // A bucket whose folder is missing holds no object: nothing to
        // delete, and an etag asked for is not there.
        () => _gate.changing(
          _ownFiles.stripesOf(key),
          ifAbsent: () {
            if (ifMatch != null) {
              throw PreconditionFailedError(key, expected: ifMatch);
            }
          },
          (change) async {
            if (OwnFiles.mayBe(key)) await _ownFiles.refuse(key);
            await _pairs.checkCondition(
              file,
              ifAbsent: false,
              ifMatch: ifMatch,
            );
            final sidecar = _paths.sidecarOf(file);
            // The body goes first and is flushed before the sidecar: a sidecar
            // without a body is ignored, while a body without its sidecar would
            // be an object that lost its metadata. Without the flushes a
            // returned delete can come back after a power cut.
            final facts = await _context.os.statFile(file);
            if (facts != null) {
              await _clock.count(change, counts: !keys.isStateKey(key));
              _context.reports.changing(key, before: facts.size);
              var after = facts.size;
              try {
                await change.os.deleteFile(file);
                after = 0;
                await _flusher.folders({parentOf(file)});
              } finally {
                _context.reports.changed(key, before: facts.size, after: after);
              }
            }
            if (await _context.os.fileExists(sidecar)) {
              await change.os.deleteFile(sidecar);
              await _flusher.folders({parentOf(sidecar)});
            }
          },
        ),
      ),
    );
  }

  /// What `FileSystemBackend.deletePrefix` does.
  Future<void> deletePrefix(String prefix) async {
    _context.checkNotDisposed();
    // Holds every path under the prefix, so a commit of one lands before the
    // delete starts or after it ends, never between its sidecar and its
    // rename; and every stripe, so no other instance commits meanwhile.
    await _opening.writing(
      prefix,
      () => _gate.queue.runPrefix(
        _gate.queuePrefixOf(prefix),
        () => _gate.changing(
          [for (var i = 0; i < CommitGate.stripeCount; i++) i],
          ifAbsent: () {},
          (change) async {
            // Before the work and after it: a count that began in between is
            // spoiled by the second, also when the work fails part way.
            _context.reports.unknown(prefix);
            try {
              await _clock.count(change);
              await underPrefix(change, prefix);
            } finally {
              _context.reports.unknown(prefix);
            }
          },
        ),
      ),
    );
  }

  /// Removes the objects under [prefix]. The caller holds every stripe.
  Future<void> underPrefix(MayChange change, String prefix) async {
    // Empty prefix = clear everything — but delete the CHILDREN, never
    // the base directory itself: the root carries OS attributes (the
    // backup exclusion) that a delete-and-recreate would silently lose.
    // Each folder that lost an entry is flushed once, after every delete,
    // so a returned delete cannot come back after a power cut.
    // Loose files go through [removeFiles], which keeps a body from losing
    // its sidecar before the body itself is gone.
    final removed = _Removed();
    if (prefix.isEmpty) {
      if (await _context.os.folderExists(_context.baseDir)) {
        // The folder of cellar's own files stays: a lock file that is deleted
        // while another instance holds it open would exclude nobody.
        final entries = [
          await for (final entry in _context.os.listFolder(
            _context.baseDir,
            recursive: false,
          ))
            if (!_paths.isReservedName(entry.path) && _paths.isKeyName(entry))
              entry,
        ];
        await removeFiles(change, [
          for (final entry in entries)
            if (entry.isFile) entry.path,
        ]);
        for (final entry in entries) {
          if (!entry.isFile) await _removeTree(change, entry.path, removed);
        }
      }
      await _finish(change, removed);
      return;
    }
    // A prefix that ends with '/' is exactly one folder.
    if (prefix.endsWith('/')) {
      await _removeTree(
        change,
        _paths.folderOfNames(
          fsnames.pathOf(prefix.substring(0, prefix.length - 1)),
        ),
        removed,
      );
      await _finish(change, removed);
      return;
    }
    // Bare prefix — RAW semantics: the object at `prefix` itself, the
    // subtree under `prefix/`, and every sibling entry sharing the
    // partial segment (photos → photos_old/, photos2, photos2.meta.json).
    final cut = prefix.lastIndexOf('/') + 1;
    final startNames = cut == 0
        ? const <String>[]
        : fsnames.pathOf(prefix.substring(0, cut - 1));
    final parent = _paths.folderOfNames(startNames);
    if (!await _context.os.folderExists(parent)) return;
    final partial = prefix.substring(cut);
    final listed = [
      await for (final entry in _context.os.listFolder(
        parent,
        recursive: false,
      ))
        entry,
    ];
    final entries = [
      for (final entry in listed)
        if (_entryMatches(entry, startNames, prefix, partial) ||
            await _isOlderObjectUnder(entry, startNames, prefix))
          entry,
    ];
    await removeFiles(change, [
      for (final entry in entries)
        if (entry.isFile) entry.path,
      ...await _pieceFilesUnder(prefix, startNames, listed),
    ]);
    for (final entry in entries) {
      if (!entry.isFile) await _removeTree(change, entry.path, removed);
    }
    await _finish(change, removed);
  }

  /// Whether the entry [entry] of the folder [startNames] is reached as a whole
  /// by the bare prefix [prefix]: a file whose key starts with [prefix], or a
  /// folder whose decoded segment starts with [partial]. A split piece is never
  /// reached as a whole: its keys decide, in [_pieceFilesUnder].
  bool _entryMatches(
    FolderEntry entry,
    List<String> startNames,
    String prefix,
    String partial,
  ) {
    final name = nameOf(entry.path);
    if (startNames.isEmpty && name == keys.reservedFolderName) return false;
    if (entry.isFile) {
      final key = _paths.keyOfFileName(name, startNames);
      return key != null && key.startsWith(prefix);
    }
    if (fsnames.isSplitPiece(name)) return false;
    final segment = fsnames.segmentOf([name]);
    return segment != null && segment.startsWith(partial);
  }

  /// Whether the file [entry] is an object an earlier build stored under a
  /// metadata file's name, and [prefix] reaches its key. [_entryMatches] takes
  /// such a file for the metadata of the shorter key.
  Future<bool> _isOlderObjectUnder(
    FolderEntry entry,
    List<String> startNames,
    String prefix,
  ) async {
    final name = nameOf(entry.path);
    if (!entry.isFile || !name.endsWith(keys.sidecarSuffix)) return false;
    final key = _paths.keyOfBody(name, startNames);
    return key != null &&
        key.startsWith(prefix) &&
        await _ownFiles.whose(entry.path) == FileOf.caller;
  }

  /// The body and sidecar paths of the keys [prefix] reaches through a split
  /// piece folder among [listed]: a piece's folder can hold other keys, so only
  /// the keys the walk finds are removed, never the folder whole.
  Future<List<String>> _pieceFilesUnder(
    String prefix,
    List<String> startNames,
    List<FolderEntry> listed,
  ) async {
    final pieces = {
      for (final entry in listed)
        if (!entry.isFile && fsnames.isSplitPiece(nameOf(entry.path)))
          nameOf(entry.path),
    };
    if (pieces.isEmpty) return const [];
    final files = <String>[];
    await for (final walked in _listing.keysUnder(prefix)) {
      final names = fsnames.pathOf(walked.key);
      if (names.length <= startNames.length ||
          !pieces.contains(names[startNames.length])) {
        continue;
      }
      final body = _paths.file(walked.key);
      files.add(body);
      final sidecar = _paths.sidecarOf(body);
      if (await _context.os.fileExists(sidecar)) files.add(sidecar);
    }
    return files;
  }

  /// Deletes [files] in two phases, each ending with one flush of every
  /// folder it removed from: first every file that is not a sidecar, then
  /// the sidecars. A power cut then never keeps a sidecar's removal and
  /// loses its body's, which would leave an object that lost its metadata,
  /// and the cost is two flushes per folder, however many files there are.
  /// A write temp that refuses to go stays, since it is not an object. A file
  /// with a sidecar's name and a sidecar of its own is an object an earlier
  /// build stored, and goes in the first phase.
  Future<void> removeFiles(MayChange change, List<String> files) async {
    final all = files.toSet();
    final sidecars = {
      for (final file in files)
        if (file.endsWith(keys.sidecarSuffix) &&
            !all.contains(_paths.sidecarOf(file)))
          file,
    };
    for (final phase in [
      [
        for (final file in files)
          if (!sidecars.contains(file)) file,
      ],
      sidecars.toList(),
    ]) {
      for (final file in phase) {
        try {
          await change.os.deleteFile(file);
        } on FileSystemException catch (error, stack) {
          // A write temp is no object, and one that cannot be deleted is in
          // use (Windows refuses a file its writer has open): it is left to
          // its writer, which commits after this delete or removes it, and
          // to the sweep of old temps at open when the writer died. POSIX
          // refuses nothing, so there the temp of another instance's write is
          // deleted here, or goes to the trash with its folder, and that write
          // fails with a WriteError and stores nothing. A buffered write of
          // this instance holds its key, so this delete waits for it.
          if (!_paths.isWriteTemp(file)) {
            Error.throwWithStackTrace(error, stack);
          }
        }
      }
      await _flusher.folders({for (final file in phase) parentOf(file)});
    }
  }

  /// Takes the object folder [folder] and everything below it out of the
  /// store: into the trash in one rename, which [_Removed] records for
  /// [_finish].
  ///
  /// Where the rename is refused (Windows, while a file in the folder is open),
  /// and where an earlier build's names are still kept, the files go one by one
  /// in the order of [removeFiles]. A folder of kept names can lie in two
  /// folders on the disk, and a rename would take only one of them.
  Future<void> _removeTree(
    MayChange change,
    String folder,
    _Removed removed,
  ) async {
    if (!await _context.os.folderExists(folder)) return;
    final dir = folder.endsWith('/')
        ? folder.substring(0, folder.length - 1)
        : folder;
    final parent = parentOf(dir);
    if (!_context.kept.isEmpty) {
      removed.changed.add(parent);
      return _removeFileByFile(change, dir);
    }
    final aside = '${_paths.trashFolder}/${Owners.randomName()}';
    try {
      await _flusher.namesOf(await change.os.createFolder(_paths.trashFolder));
      await change.os.renameFolder(dir, aside);
    } on FileSystemException {
      removed.changed.add(parent);
      return _removeFileByFile(change, dir);
    }
    removed.parents.add(parent);
    removed.asides.add(aside);
  }

  /// Makes the renames of [removed] durable with one flush, then deletes the
  /// folders in the trash.
  ///
  /// The flush is a full one at both levels. A flush at the bucket's level
  /// would order the renames before the removals too: the full one is more than
  /// a disk with a barrier needs, and holds on a volume that has no barrier but
  /// has a full flush, such as FAT. A power cut before it leaves each
  /// folder whole at its old name or whole in the trash. After it no folder can
  /// come back, so the order in which the system removes the files of one does
  /// not matter: a removal that outlived its folder's rename would leave
  /// objects without their metadata. The sweep removes what a cut or a failure
  /// leaves in the trash.
  Future<void> _finish(MayChange change, _Removed removed) async {
    final _Removed(:changed, :parents, :asides) = removed;
    if (asides.isNotEmpty) {
      await _flusher.foldersInFull({_paths.trashFolder, ...parents});
    }
    await _flusher.folders(changed.difference(parents));
    if (asides.isEmpty) return;
    for (final aside in asides) {
      try {
        await change.os.deleteFolder(aside, recursive: true);
      } on FileSystemException {
        // Nothing in the trash is an object: the sweep removes what is left.
      }
    }
    await _flusher.folders({_paths.trashFolder});
  }

  /// Removes the folder [dir] of the reserved folder in place, and adds its
  /// parent to [changed]. It holds no object, so the order in which its files
  /// go does not matter, and it may be the trash itself.
  Future<void> removeReservedTree(
    MayChange change,
    String dir,
    Set<String> changed,
  ) async {
    if (!await _context.os.folderExists(dir)) return;
    changed.add(parentOf(dir));
    try {
      await change.os.deleteFolder(dir, recursive: true);
    } on FileSystemException {
      await _removeFileByFile(change, dir);
    }
  }

  /// Removes the files below [dir] in the order of [removeFiles], which flushes
  /// the folders that lost one, then the folders. A file that is held open
  /// (Windows) leaves a tombstone, and the folder stays for a later sweep.
  Future<void> _removeFileByFile(MayChange change, String dir) async {
    await removeFiles(change, [
      await for (final entry in _context.os.listFolder(dir, recursive: true))
        if (entry.isFile) entry.path,
    ]);
    try {
      await change.os.deleteFolder(dir, recursive: true);
    } on FileSystemException {
      // Some files may have been tombstoned and still hold the dir open.
      // Sweep will pick them up later.
    }
  }
}
