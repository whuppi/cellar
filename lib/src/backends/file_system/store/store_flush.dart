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

  /// Flushes [folders] at [level], by default the bucket's. One that is gone, or
  /// goes meanwhile, has no entries left to flush: see [_flushNames].
  Future<void> folders(Set<String> folders, {Durability? level}) =>
      _flushNames(const [], folders, level ?? _context.durability);

  /// Flushes the chain of [folder] and then [left], the folder a file was moved
  /// out of, in one call. A folder of the chain that is gone fails the flush, as
  /// in [chain]; [left] may go, see [_flushNames].
  Future<void> chainAndLeft(String folder, String left) {
    final chain = chainOf(folder);
    return _flushNames(chain, {
      if (!chain.contains(left)) left,
    }, _context.durability);
  }

  /// Flushes the folders [standing], which must be there, and [passing], which
  /// another call may remove at any moment: a write of a key that is an empty
  /// folder's path takes that folder away.
  ///
  /// What a folder that is gone had to make durable is now the loss of its own
  /// name: were it to come back after a power cut, the names in it would come
  /// back with it. So the nearest folder above it that is there is flushed in
  /// its place, once it is known to be gone. The look comes after the flush, not
  /// before it: a file that took the folder's name is opened and flushed as
  /// well as a folder is, and only the look tells the two apart.
  Future<void> _flushNames(
    List<String> standing,
    Set<String> passing,
    Durability level,
  ) async {
    var must = standing;
    var may = passing;
    while (must.isNotEmpty || may.isNotEmpty) {
      FileSystemException? failure;
      StackTrace? trace;
      try {
        await _context.os.flush(
          files: const [],
          folders: [...must, ...may],
          level: level,
        );
      } on FileSystemException catch (error, stack) {
        failure = error;
        trace = stack;
      }
      final gone = [
        for (final folder in may)
          if (!await _context.os.folderExists(folder)) folder,
      ];
      if (failure != null) {
        // Only the open of a folder that is gone excuses a failed flush, and
        // nothing was lost by that. Any other failure is the flush's own: it is
        // thrown, since the system may have dropped what it could not write.
        final excused =
            gone.contains(failure.path) ||
            (gone.isNotEmpty && _context.os.isAbsent(failure));
        if (!excused) Error.throwWithStackTrace(failure, trace!);
        may = may.difference(gone.toSet());
      } else {
        must = const [];
        may = {};
      }
      for (final folder in gone) {
        final above = await _standingAbove(folder);
        if (above != null && !must.contains(above)) may = {...may, above};
      }
    }
  }

  /// The nearest folder above [folder] that is there, the bucket at most; null
  /// when the bucket itself is gone.
  Future<String?> _standingAbove(String folder) async {
    var above = folder;
    while (above != _context.baseDir) {
      above = parentOf(above);
      if (await _context.os.folderExists(above)) return above;
    }
    return null;
  }
}
