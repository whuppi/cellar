import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    as fsnames;
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/failure_mapping.dart'
    show openFailureOf;
import 'package:cellar/src/contract/errors.dart' show StorageError;
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/foundation/callbacks.dart';

/// Where the folder of [bucket] lies: its name on the disk, whether a folder
/// that holds buckets has it, and what the app is told of its place. A folder
/// that holds buckets is given with its last `/`.
///
/// The name on the disk is the bucket's name through the file system's name
/// rule. Only a Windows device name changes.
final class BucketFolders {
  /// The folders of [bucket].
  BucketFolders(this.bucket);

  /// The bucket's name, as the app gave it.
  final String bucket;

  /// The disk the folders lie on.
  final os = currentFileSystemOs();

  String get _encoded => fsnames.fileNameOf(bucket);

  /// Whether there is a folder at [path]. A look that the system refuses is a
  /// failed open that names the bucket: without it nobody knows which folder is
  /// the bucket's.
  Future<bool> _isThere(String path) async {
    try {
      return await os.folderExists(path);
    } on FileSystemException catch (error, stack) {
      Error.throwWithStackTrace(
        openFailureOf(bucket, error, isFull: os.isStoreFull(error)),
        stack,
      );
    }
  }

  /// The folder of the bucket inside [bucketsFolder]. For a name the rule
  /// leaves as it is, nothing is looked at. When [adoptPlain] is set and the
  /// encoded folder is missing while the plain name exists (a store an earlier
  /// build made on a system that takes the name), the plain folder is renamed
  /// to the encoded one; when that rename fails, the plain folder stays in use,
  /// since it works on this system.
  Future<String> folderIn(
    String bucketsFolder, {
    required bool adoptPlain,
  }) async {
    final target = '$bucketsFolder$_encoded';
    final plain = '$bucketsFolder$bucket';
    if (target == plain) return plain;
    if (!adoptPlain || await _isThere(target) || !await _isThere(plain)) {
      return target;
    }
    try {
      await os.renameFolder(plain, target);
      return target;
    } on FileSystemException {
      return plain;
    }
  }

  /// The folder the bucket has inside [bucketsFolder], under its encoded name
  /// or else the plain name an earlier build gave it, or null when it has none.
  /// It only looks: nothing is made or renamed.
  Future<String?> heldIn(String bucketsFolder) async {
    for (final name in {_encoded, bucket}) {
      final folder = '$bucketsFolder$name';
      if (await _isThere(folder)) return folder;
    }
    return null;
  }

  /// [heldIn], or null when the system refuses the look, for a look made only to
  /// tell: nothing is known of the folder then, so nothing is told of it.
  Future<String?> _heldIfKnown(String bucketsFolder) async {
    try {
      return await heldIn(bucketsFolder);
    } on StorageError {
      return null;
    }
  }

  /// Tells [onNotice] that the bucket, opened at [opened], is not yet under
  /// [noBackup], when that is given; then of each folder it has in one of
  /// [others]. [noBackup] and [others] are folders that hold buckets. Two
  /// spellings of one folder are one place. A folder the system refuses to look
  /// into is left out: telling never fails an open.
  Future<void> tellOfPlaces(
    void Function(StorageNotice notice) onNotice, {
    required String opened,
    required String? noBackup,
    required List<String> others,
  }) async {
    String shown(String folder) => os.systemPath(os.baseOf(folder));
    final here = shown(opened);
    final told = {here};
    if (noBackup != null) {
      final there = shown('$noBackup$_encoded');
      tell(
        () => onNotice(
          StorageNotice(
            'cellar: the bucket "$bucket" is at $here, outside the no-backup '
            'folder. Where the system cannot leave a single folder out, the '
            'bucket stays in its backup until that folder is moved to $there '
            'while nothing has the store open',
          ),
        ),
      );
    }
    for (final other in others) {
      final held = await _heldIfKnown(other);
      if (held == null || !told.add(shown(held))) continue;
      tell(
        () => onNotice(
          StorageNotice(
            'cellar: the bucket "$bucket" was opened at $here. Another folder of '
            'that bucket is at ${shown(held)}, and its objects are not in the '
            'bucket',
          ),
        ),
      );
    }
  }
}
