import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    as fsnames;
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';

/// The folder of [bucket] inside [bucketsFolder], which ends in a `/`: the
/// bucket's name through the file system's name rule. Only a Windows device
/// name changes, so for every other bucket nothing is looked at. When
/// [adoptPlain] is set and the encoded folder is missing while the plain name
/// exists (a store an earlier build made on a system that takes the name), the
/// plain folder is renamed to the encoded one; when that rename fails, the
/// plain folder stays in use, since it works on this system.
Future<String> fileSystemBucketFolder(
  String bucketsFolder,
  String bucket, {
  required bool adoptPlain,
}) async {
  final encoded = fsnames.fileNameOf(bucket);
  if (encoded == bucket) return '$bucketsFolder$bucket';
  final os = currentFileSystemOs();
  final plain = '$bucketsFolder$bucket';
  final target = '$bucketsFolder$encoded';
  if (!adoptPlain ||
      await os.folderExists(target) ||
      !await os.folderExists(plain)) {
    return target;
  }
  try {
    await os.renameFolder(plain, target);
    return target;
  } on FileSystemException {
    return plain;
  }
}
