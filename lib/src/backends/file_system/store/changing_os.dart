import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/contract/durability.dart';

/// The disk's mutating calls, for a body that holds its `MayChange`. Reads keep
/// going through the store's context, so every change of the store is visible
/// as a call on `MayChange.os`.
final class ChangingOs {
  /// Made by `CommitGate` only, over the store's checked disk.
  ChangingOs(this._os);

  final SpecCheckedFileSystemOs _os;

  /// Removes the file at [path].
  Future<void> deleteFile(String path) => _os.deleteFile(path);

  /// Renames [fromPath] over [toPath], replacing it, without a flush the
  /// caller has not asked for.
  Future<void> renameOverPlain(String fromPath, String toPath) =>
      _os.renameOverPlain(fromPath, toPath);

  /// Flushes [files] and [folders] at [level], so a rename made after it
  /// survives a power cut the way the rename's order says.
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) => _os.flush(files: files, folders: folders, level: level);

  /// Renames [fromPath] over [toPath], atomically.
  Future<void> renameOver(String fromPath, String toPath) =>
      _os.renameOver(fromPath, toPath);

  /// Renames the folder [fromPath] to [toPath].
  Future<void> renameFolder(String fromPath, String toPath) =>
      _os.renameFolder(fromPath, toPath);

  /// Removes the tombstones a Windows delete left under [baseDir].
  Future<void> sweepTombstones(String baseDir) => _os.sweepTombstones(baseDir);

  /// Excludes the folder [directoryPath] from backup, answering whether it did.
  Future<bool> excludeFromBackup(String directoryPath) =>
      _os.excludeFromBackup(directoryPath);

  /// Takes over the backup exclusion of the folder [directoryPath].
  Future<void> takeOverBackupExclusion(String directoryPath) =>
      _os.takeOverBackupExclusion(directoryPath);

  /// Removes the backup exclusion cellar set on the folder [directoryPath].
  Future<void> removeOwnExclusion(String directoryPath) =>
      _os.removeOwnExclusion(directoryPath);

  /// Creates the folder [path] and its missing parents.
  Future<List<String>> createFolder(String path) => _os.createFolder(path);

  /// Writes [bytes] as the whole content of the file [path].
  Future<void> writeFile(String path, Uint8List bytes) =>
      _os.writeFile(path, bytes);

  /// Opens the file [path] for writing, replacing it as it is written.
  Future<FileWriter> openWrite(String path) => _os.openWrite(path);

  /// Copies the file [fromPath] to [toPath].
  Future<void> copyFile(String fromPath, String toPath) =>
      _os.copyFile(fromPath, toPath);

  /// Removes the folder [path], and its content when [recursive].
  Future<void> deleteFolder(String path, {required bool recursive}) =>
      _os.deleteFolder(path, recursive: recursive);

  /// Makes [linkPath] a hard link to [existingPath].
  Future<void> hardLink(String existingPath, String linkPath) =>
      _os.hardLink(existingPath, linkPath);

  /// Replaces the content of the file [path] with [bytes].
  Future<void> overwriteFile(String path, Uint8List bytes) =>
      _os.overwriteFile(path, bytes);

  /// Moves the folder [fromPath] into [target] as [toPath], across buckets.
  Future<void> renameFolderInto(
    SpecCheckedFileSystemOs target,
    String fromPath,
    String toPath,
  ) => _os.renameFolderInto(target, fromPath, toPath);

  /// Sets the modification time of [path] to [time].
  Future<void> setModified(String path, DateTime time) =>
      _os.setModified(path, time);
}
