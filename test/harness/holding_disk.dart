// vm-only: extends VolatileFileSystem, whose port file imports dart:io.
import 'package:cellar/cellar_lowlevel.dart' show Durability;

import 'hold.dart';
import 'volatile_file_system.dart';

/// A [VolatileFileSystem] that holds a rename, or the next file delete, until
/// the test releases it.
final class HoldingDisk extends VolatileFileSystem {
  Hold? _rename;
  bool Function(String from, String to)? _renameMatches;
  Hold? _delete;
  Hold? _flush;
  bool Function(List<String> files)? _flushMatches;

  /// Holds the first flush whose files [matches] is true for.
  Hold holdNextFlush(bool Function(List<String> files) matches) {
    _flushMatches = matches;
    return _flush = Hold();
  }

  /// Holds the first rename for which [matches] is true.
  Hold holdNextRename(bool Function(String from, String to) matches) {
    _renameMatches = matches;
    return _rename = Hold();
  }

  /// Holds the next [deleteFile] or [deleteFolder].
  Hold holdNextDelete() => _delete = Hold();

  Future<void> _holdDelete() async {
    final hold = _delete;
    if (hold != null) {
      _delete = null;
      await hold.arrive();
    }
  }

  @override
  Future<void> deleteFolder(String path, {required bool recursive}) async {
    await _holdDelete();
    await super.deleteFolder(path, recursive: recursive);
  }

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    final hold = _flush;
    if (hold != null && _flushMatches!(files)) {
      _flush = null;
      await hold.arrive();
    }
    await super.flush(files: files, folders: folders, level: level);
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) async {
    final hold = _rename;
    if (hold != null && _renameMatches!(fromPath, toPath)) {
      _rename = null;
      await hold.arrive();
    }
    await super.renameOver(fromPath, toPath);
  }

  @override
  Future<void> deleteFile(String path) async {
    await _holdDelete();
    await super.deleteFile(path);
  }
}
