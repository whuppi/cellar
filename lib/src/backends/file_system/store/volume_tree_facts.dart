import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';

/// What a copy reads of a tree: its files with their facts, and its folders,
/// each by its path below the tree.
typedef VolumeTreeFacts = ({Map<String, FileFacts> files, Set<String> folders});

/// The size and modification time of every file under [folder] and every
/// folder below it, by path below it, read through [context]. A folder that is gone
/// by the time it is listed has none. Folders count: an empty one is a volume's
/// incarnation or a key's folder, which a copy must not lose.
Future<VolumeTreeFacts> volumeTreeFacts(
  StoreContext context,
  String folder,
) async {
  final root = folder;
  final files = <String, FileFacts>{};
  final folders = <String>{};
  try {
    await for (final entry in context.os.listFolder(folder, recursive: true)) {
      final below = entry.path.substring(root.length);
      if (!entry.isFile) {
        folders.add(below);
        continue;
      }
      final stat = await context.os.statFile(entry.path);
      if (stat != null) files[below] = stat;
    }
  } on FileSystemException catch (error, stack) {
    if (!await context.os.folderExists(folder)) {
      return (files: <String, FileFacts>{}, folders: <String>{});
    }
    Error.throwWithStackTrace(error, stack);
  }
  return (files: files, folders: folders);
}

/// Whether two trees hold the same folders, and the same files with the same
/// sizes and modification times.
bool sameVolumeTreeFacts(VolumeTreeFacts a, VolumeTreeFacts b) {
  if (a.folders.length != b.folders.length ||
      !a.folders.containsAll(b.folders)) {
    return false;
  }
  if (a.files.length != b.files.length) return false;
  for (final MapEntry(:key, :value) in a.files.entries) {
    final other = b.files[key];
    if (other == null ||
        other.size != value.size ||
        other.modified != value.modified) {
      return false;
    }
  }
  return true;
}
