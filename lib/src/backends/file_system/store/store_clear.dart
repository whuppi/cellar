import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show nameOf, parentOf;
import 'package:cellar/src/backends/file_system/format/file_system_format.dart'
    show formatMarkName;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_clock.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/failure_mapping.dart';
import 'package:cellar/src/backends/file_system/store/object_deletes.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_flush.dart';
import 'package:cellar/src/backends/file_system/store/store_opening.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/backends/file_system/store/volume_folders.dart';
import 'package:cellar/src/contract/errors.dart';

/// Empties a bucket.
final class StoreClear {
  /// Made once by the backend, after the parts it works with.
  StoreClear({
    required this._clock,
    required this._context,
    required this._deletes,
    required this._flusher,
    required this._gate,
    required this._opening,
    required this._paths,
    required this._failures,
    required this._volumes,
  });
  final CommitClock _clock;
  final StoreContext _context;
  final ObjectDeletes _deletes;
  final StoreFlush _flusher;
  final CommitGate _gate;
  final StoreOpening _opening;
  final StorePaths _paths;
  final FailureMapping _failures;
  final VolumeFolders _volumes;

  /// What `clear` of the clearer of `FileSystemBackend` does.
  Future<void> clear() async {
    _context.checkNotDisposed();
    final present = await _failures.opening(
      () => _context.os.folderExists(_context.baseDir),
    );
    if (!present) return;
    await _opening.ready('');
    final refused = <String>[];
    for (final key in await _volumes.keysUnder('')) {
      try {
        await _volumes.delete(key);
      } on VolumeInUseError catch (error) {
        refused.addAll(error.keys);
      }
    }
    await _failures.write('', () async {
      _context.reports.unknown('');
      try {
        await _gate.queue.runPrefix(
          '${_context.baseDir}/',
          () => _gate.changing(
            [for (var i = 0; i <= CommitGate.stripeCount; i++) i],
            ifAbsent: () {},
            (change) async {
              await _deletes.underPrefix(change, '');
              await _context.os.clearingReserved(
                () => _clearReserved(change, refused),
              );
              await _clock.count(change);
            },
          ),
        );
      } finally {
        _context.reports.unknown('');
      }
    });
    _opening.forget();
    if (refused.isNotEmpty) throw VolumeInUseError(refused);
  }

  /// Removes everything in the reserved folder except the lock files, the
  /// owners folder, the commit counter and the format mark, which a clear
  /// never changes, and keeps the folders of refused volumes.
  Future<void> _clearReserved(MayChange change, List<String> refused) async {
    if (!await _context.os.folderExists(_paths.reservedFolder)) return;
    final changed = <String>{};
    final kept = {for (final key in refused) _volumes.folderOf(key)};
    final files = <String>[];
    await for (final entry in _context.os.listFolder(
      _paths.reservedFolder,
      recursive: false,
    )) {
      final name = nameOf(entry.path);
      if (name == 'locks' ||
          name == StorePaths.ownersFolderName ||
          name == StorePaths.clockName ||
          name == formatMarkName) {
        continue;
      }
      if (entry.isFile) {
        files.add(entry.path);
      } else if (name == StorePaths.volumesFolderName && kept.isNotEmpty) {
        await _pruneVolumeFolder(change, entry.path, kept, changed);
      } else {
        await _deletes.removeReservedTree(change, entry.path, changed);
      }
    }
    await _deletes.removeFiles(change, files);
    await _flusher.folders(changed);
  }

  /// Removes what is under [folder] except the [keep] paths and what lies
  /// inside them.
  Future<void> _pruneVolumeFolder(
    MayChange change,
    String folder,
    Set<String> keep,
    Set<String> changed,
  ) async {
    final entries = <FolderEntry>[];
    try {
      await for (final entry in _context.os.listFolder(
        folder,
        recursive: false,
      )) {
        entries.add(entry);
      }
    } on FileSystemException catch (error, stack) {
      if (!await _context.os.folderExists(folder)) return;
      Error.throwWithStackTrace(error, stack);
    }
    for (final entry in entries) {
      if (keep.any((k) => entry.path == k || entry.path.startsWith('$k/'))) {
        continue;
      }
      if (!entry.isFile && keep.any((k) => k.startsWith('${entry.path}/'))) {
        await _pruneVolumeFolder(change, entry.path, keep, changed);
        continue;
      }
      if (entry.isFile) {
        try {
          await change.os.deleteFile(entry.path);
          changed.add(parentOf(entry.path));
        } on FileSystemException {
          // Left for the sweep if it cannot be removed.
        }
      } else {
        await _deletes.removeReservedTree(change, entry.path, changed);
      }
    }
  }
}
