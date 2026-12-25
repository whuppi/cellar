import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show parentOf;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/durability.dart';

/// Makes names durable: the folders of a commit, and once the bucket's own.
final class StoreFlush {
  /// Made once by the backend, after the parts it works with.
  StoreFlush({required this._context, required this._paths});
  final StoreContext _context;
  final StorePaths _paths;

  /// Flushes the parent of each folder in [created], so the new folders'
  /// own entries are on the disk.
  Future<void> namesOf(List<String> created) =>
      folders({for (final folder in created) parentOf(folder)});

  /// The folders whose entries name [folder] durably: [folder] and each folder
  /// above it up to and including the bucket. A commit that returns success
  /// flushes this chain last, since a folder that exists may have been created
  /// by a call whose flush never finished, so its name is not trusted.
  List<String> chainOf(String folder) {
    final chain = <String>[];
    var current = folder;
    while (true) {
      if (current != _context.baseDir &&
          !current.startsWith('${_context.baseDir}/')) {
        throw StateError(
          '${_context.os.systemPath(folder)} is not inside ${_context.os.systemPath(_context.baseDir)}',
        );
      }
      chain.add(current);
      if (current == _context.baseDir) return chain;
      current = parentOf(current);
    }
  }

  /// Flushes the chain of [folder], see [chainOf]. A folder of the chain that
  /// is gone fails the flush: a commit must not return success over it.
  Future<void> chain(String folder) => _context.os.flush(
    files: const [],
    folders: chainOf(folder),
    level: _context.durability,
  );

  /// The once-per-instance pass of [baseNames]. It is cleared when it
  /// fails, so the next commit runs it again.
  Future<void>? baseNamesFlushed;

  /// Flushes the names of the bucket and of each folder above it, and the
  /// entries of the reserved folder, which name the owners and locks folders.
  /// Once per instance and whether or not this instance created the folders,
  /// since an earlier open's folders carry no proof of durability. The pass
  /// runs upward from the bucket's parent and stops, without failing, at the
  /// first folder above the bucket that the system refuses to flush (see
  /// [FileSystemOs.isFlushRefusal]).
  Future<void> baseNames() async {
    final attempt = baseNamesFlushed ??= _runBaseNames();
    try {
      await attempt;
    } catch (error, stack) {
      if (identical(baseNamesFlushed, attempt)) baseNamesFlushed = null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  Future<void> _runBaseNames() async {
    // The bucket's pair takes one call, strict to its rule. Each folder above
    // the bucket takes its own call: the pass runs once per instance, so each
    // of those device flushes is paid once, not per commit.
    // A folder the store has not made yet has no name to flush: the commit
    // that makes it flushes its chain.
    final pair = [
      for (final folder in [_paths.reservedFolder, _context.baseDir])
        if (await _context.os.folderExists(folder)) folder,
    ];
    if (pair.isNotEmpty) {
      await _context.os.flush(
        files: const [],
        folders: pair,
        level: _context.durability,
      );
    }
    var folder = _context.baseDir;
    while (true) {
      final parent = parentOf(folder);
      if (parent == folder) return;
      try {
        await _context.os.flush(
          files: const [],
          folders: [parent],
          level: _context.durability,
        );
      } on FileSystemException catch (error, stack) {
        // Above the bucket only: nothing more can be done for the name of a
        // folder the system refuses to flush. The bucket and below fail with
        // the error.
        if (_context.os.isFlushRefusal(error)) return;
        Error.throwWithStackTrace(error, stack);
      }
      folder = parent;
    }
  }

  /// Completes when everything this bucket has flushed so far survives any power
  /// cut that a later change in [then] survives; [then] is null for a place that
  /// is no folder here. The caller is about to remove the only other copy.
  ///
  /// At `strict` it is on the media already, and at `relaxed` the flushes keep
  /// the order on one device. Elsewhere one full flush carries it: it puts on
  /// the media all that was flushed on the bucket's device before, whatever
  /// folder it names.
  Future<void> orderBefore({required String? then}) async {
    if (_context.durability == Durability.strict) return;
    if (await _context.os.keepsOrder(_context.baseDir, then: then)) return;
    await foldersInFull({_context.baseDir});
  }

  /// Flushes [folders] in full, whatever the bucket's level: what is removed
  /// next must not outlive the names flushed here.
  ///
  /// Where the system says it has no full flush for the volume, a `relaxed`
  /// bucket flushes at its own level, as its commits do there. A `strict` one
  /// fails, since it promises what that volume cannot do.
  Future<void> foldersInFull(Set<String> folders) async {
    try {
      await this.folders(folders, level: Durability.strict);
    } on FileSystemException catch (error, stack) {
      if (_context.durability == Durability.strict ||
          !_context.os.isFlushRefusal(error)) {
        Error.throwWithStackTrace(error, stack);
      }
      await this.folders(folders);
    }
  }

  /// Flushes [folders] at [level], by default the bucket's, skipping any that
  /// is gone: a folder a delete removed has no entries left to flush.
  Future<void> folders(Set<String> folders, {Durability? level}) async {
    final present = [
      for (final folder in folders)
        if (await _context.os.folderExists(folder)) folder,
    ];
    while (present.isNotEmpty) {
      try {
        await _context.os.flush(
          files: const [],
          folders: present,
          level: level ?? _context.durability,
        );
        return;
      } on FileSystemException catch (error, stack) {
        // A folder another instance removed after the check has nothing to
        // make durable: the others are flushed without it. Any other failure
        // is the flush's own and is thrown.
        final failed = error.path;
        if (failed == null ||
            !present.contains(failed) ||
            !await isGoneNow(_context.os, failed)) {
          Error.throwWithStackTrace(error, stack);
        }
        present.remove(failed);
      }
    }
  }
}
