import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/failure_mapping.dart';
import 'package:cellar/src/backends/file_system/store/object_pairs.dart';
import 'package:cellar/src/backends/file_system/store/own_files.dart';
import 'package:cellar/src/backends/file_system/store/owners.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_opening.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/key_queue.dart';

/// Hands out objects as files of their own.
///
/// `handles/<owner>/<n>/<name>`, under the reserved folder, `<name>` being the
/// key's last segment (see [StorePaths.handleNameOf]): one folder per
/// backend object, one per handle, so a handle never names another's file.
/// The folder of an instance is named by its owner and is removed by a sweep
/// of another instance only when that owner is gone.
final class Handles {
  /// Made once by the backend, after the parts it works with.
  Handles({
    required this._context,
    required this._failures,
    required this._gate,
    required this._opening,
    required this._ownFiles,
    required this._owners,
    required this._pairs,
    required this._paths,
  });
  final StoreContext _context;
  final FailureMapping _failures;
  final CommitGate _gate;
  final StoreOpening _opening;
  final OwnFiles _ownFiles;
  final Owners _owners;
  final ObjectPairs _pairs;
  final StorePaths _paths;

  /// What `materialize` of the materializer of `FileSystemBackend` does.
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) async {
    _context.checkNotDisposed();
    final file = _paths.file(key);
    await _opening.reading(key, () async {
      if (OwnFiles.mayBe(key)) await _ownFiles.refuse(key);
      if (await _context.os.fileExists(file)) return;
      await _gate.checkEpoch();
      throw ObjectNotFoundError(key);
    });

    // The handle is counted before anything is awaited, so the lease cannot
    // be removed between its creation and the handle's folder.
    live++;
    try {
      await (privateCopy
          ? _opening.writing(key, _holdHandles)
          : _opening.reading(key, _holdHandles));
      final folder = '$_handleFolder/${_handleCounter++}';
      final path = '$folder/${_paths.handleNameOf(key)}';
      final MaterializedFile? handle;
      try {
        handle = privateCopy
            ? await _copyHandle(key, file, folder, path)
            : await _linkHandle(key, file, folder, path);
      } catch (error, stack) {
        await _removeHandle(folder, path);
        Error.throwWithStackTrace(error, stack);
      }
      if (handle != null) return handle;
      await _removeHandle(folder, path);
      // Still counted here: a failure of the open reaches the catch below,
      // which uncounts the handle once.
      final held = await _holdDescriptor(key, file);
      await _uncountHandle(key);
      if (held != null) {
        return MaterializedFile(
          path: _context.os.systemPath(held.path),
          uri: _context.os.fileUri(held.path),
          key: key,
          isSnapshot: true,
          dispose: held.close,
        );
      }
      _noticeMissingLinks();
      return MaterializedFile(
        path: _context.os.systemPath(file),
        uri: _context.os.fileUri(file),
        key: key,
        isSnapshot: false,
        dispose: () async {},
      );
    } catch (error, stack) {
      await _uncountHandle(key);
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// What `materializeStream` of the materializer of `FileSystemBackend` does.
  Future<MaterializedFile> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) async {
    _context.checkNotDisposed();
    return _opening.writingFrom(
      key,
      stream,
      (source) => _fillHandle(key, source),
    );
  }

  /// A handle of a new file that [source] fills; a fill that fails leaves
  /// neither the file nor its folder.
  Future<MaterializedFile> _fillHandle(
    String key,
    Stream<List<int>> source,
  ) async {
    live++;
    final folder = '$_handleFolder/${_handleCounter++}';
    final path = '$folder/${_paths.handleNameOf(key)}';
    try {
      await _holdHandles();
      try {
        await _context.os.createFolder(folder);
        final sink = await _context.os.openWrite(path);
        try {
          await for (final chunk in source) {
            await sink.add(chunk);
          }
          await sink.close();
        } catch (error, stack) {
          try {
            await sink.close();
          } on FileSystemException {
            // The sink may already be broken; removing the file is what
            // matters.
          }
          Error.throwWithStackTrace(error, stack);
        }
      } catch (error, stack) {
        await _removeHandle(folder, path);
        Error.throwWithStackTrace(error, stack);
      }
      return _handle(key, folder, path);
    } catch (error, stack) {
      await _uncountHandle(key);
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Takes one handle, of [key], off the count and lets the lease follow. A
  /// failure of the lease here is not this handle's: with other handles still
  /// counted it is the making of their lease, which their own call asks for
  /// again.
  Future<void> _uncountHandle(String key) async {
    live--;
    try {
      await _holdHandles();
    } on FileSystemException {
      // The handle that needs the lease asks for it itself.
    }
    // The backend ended while this handle was live: its last handle lets the
    // owner go. Before that end the owner is the backend's to give up, which
    // waits for its late calls: this handle does not.
    final left = _ownerLeft;
    if (left != null && live == 0) {
      await _failures.write(key, () => _owners.giveUp(keepFile: left.keepFile));
    }
  }

  ({bool keepFile})? _ownerLeft;

  /// Leaves the owner to the handles that are still open: the last one gives it
  /// up. Called once, when the backend has ended and no call of it runs.
  void leaveOwner({required bool keepFile}) =>
      _ownerLeft = (keepFile: keepFile);

  /// Hands out a copy of the object's file in the handle folder [folder]: a
  /// write, so a full disk stops it as it stops any other.
  Future<MaterializedFile> _copyHandle(
    String key,
    String file,
    String folder,
    String path,
  ) async {
    await _opening.writing(key, () async {
      await _context.os.createFolder(folder);
      await _pairs.copyBody(file, key, path, _context.os.copyFile);
    });
    return _handle(key, folder, path);
  }

  /// Hands out a hard link of the object's file in the handle folder
  /// [folder]; null when the filesystem or the system makes no links and the
  /// object's file exists, so the caller falls back to the object's own path.
  Future<MaterializedFile?> _linkHandle(
    String key,
    String file,
    String folder,
    String path,
  ) => _opening.reading(key, () async {
    _context.checkNotStopped();
    await _context.os.createFolder(folder);
    try {
      await _context.os.hardLink(file, path);
    } on FileSystemException {
      if (!await _context.os.fileExists(file)) {
        await _gate.checkEpoch();
        throw ObjectNotFoundError(key);
      }
      return null;
    }
    return _handle(key, folder, path);
  });

  /// Opens the object's file and keeps it open, for the handle that a refused
  /// link falls back to; null when the system gives an open file no path.
  Future<HeldFile?> _holdDescriptor(String key, String file) =>
      _opening.reading(key, () async {
        try {
          return await _context.os.holdOpen(file);
        } on FileSystemException catch (error, stack) {
          if (!await _context.os.fileExists(file)) {
            await _gate.checkEpoch();
            throw ObjectNotFoundError(key);
          }
          Error.throwWithStackTrace(error, stack);
        }
      });

  MaterializedFile _handle(String key, String folder, String path) {
    return MaterializedFile(
      path: _context.os.systemPath(path),
      uri: _context.os.fileUri(path),
      key: key,
      isSnapshot: true,
      dispose: () async {
        await _removeHandle(folder, path);
        await _uncountHandle(key);
      },
    );
  }

  /// Removes the handle's file and its folder, not recursively. A failure is
  /// swallowed: on Windows a file that a program holds open without delete
  /// sharing cannot be removed, and the sweep removes it later.
  Future<void> _removeHandle(String folder, String path) async {
    try {
      await _context.os.deleteFile(path);
      await _context.os.deleteFolder(folder, recursive: false);
    } on FileSystemException {
      // Left for the sweep.
    }
  }

  /// Tells `onNotice`, once, that the handle is the object's own path: the
  /// filesystem makes no hard links and the system gives an open file no path.
  void _noticeMissingLinks() {
    if (_linksNoticed) return;
    _linksNoticed = true;
    tell(
      () => _context.onNotice?.call(
        StorageNotice(
          'The filesystem of ${_context.os.systemPath(_context.baseDir)} makes no hard links and this system '
          'gives an open file no path: the path that materialize hands out is '
          'the stored file itself, so a write of the key changes it and a '
          'delete of the key removes it.',
        ),
      ),
    );
  }

  String get _handleFolder => '${_paths.handlesFolder}/${_owners.id}';

  int _handleCounter = 0;

  /// The handles handed out and not yet let go of.
  int live = 0;
  bool _linksNoticed = false;
  bool _handlesHeld = false;

  /// Serialises the creation and the removal of this instance's handle folder,
  /// so a dispose that takes the count to zero never removes the folder a new
  /// handle just made.
  final KeyQueue _handlesQueue = KeyQueue();

  /// Makes this instance's handle folder exist while a handle is counted, and
  /// removes it once none is.
  Future<void>
  _holdHandles() => _handlesQueue.run(_paths.handlesFolder, () async {
    if (live > 0 && !_handlesHeld) {
      await _owners.take();
      if (!await _context.os.folderExists(_paths.handlesFolder)) {
        await _context.os.createFolder(_paths.handlesFolder);
      }
      await _context.os.createFolder(_handleFolder);
      _handlesHeld = true;
    } else if (live == 0 && _handlesHeld) {
      _handlesHeld = false;
      try {
        await _context.os.deleteFolder(_handleFolder, recursive: false);
      } on FileSystemException {
        // Left for the sweep: a folder that holds a handle still is not empty,
        // and the next sweep of a gone owner removes what is left.
      }
    }
  });
}
