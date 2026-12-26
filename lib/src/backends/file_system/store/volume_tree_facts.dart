import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show nameOf;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';

/// What a copy reads of a tree: its files with their facts, its folders, its
/// links, and what was listed and is no file or folder its path reaches, each by
/// its path below the tree.
typedef VolumeTreeFacts = ({
  Map<String, FileFacts> files,
  Set<String> folders,
  Set<String> links,
  Set<String> unread,
});

/// The size and modification time of every file under [folder] and every
/// folder below it, by path below it, read through [context]. A folder that is gone
/// by the time it is listed has none. Folders count: an empty one is a volume's
/// incarnation or a key's folder, which a copy must not lose.
///
/// What is listed and not found as a file or a folder went since, is a pipe or a
/// socket, or has a name that is no text: Linux takes any bytes in a name, and a
/// path made from the listing does not reach it. A copy cannot carry it.
Future<VolumeTreeFacts> volumeTreeFacts(
  StoreContext context,
  String folder,
) async {
  final root = folder;
  final files = <String, FileFacts>{};
  final folders = <String>{};
  final links = <String>{};
  final unread = <String>{};
  try {
    await for (final link in context.os.linksUnder(folder)) {
      links.add(link.substring(root.length));
    }
    await for (final entry in context.os.listFolder(folder, recursive: true)) {
      final below = entry.path.substring(root.length);
      if (!entry.isFile) {
        folders.add(below);
        if (!await context.os.folderExists(entry.path)) unread.add(below);
        continue;
      }
      final stat = await context.os.statFile(entry.path);
      if (stat == null) {
        unread.add(below);
      } else {
        files[below] = stat;
      }
    }
  } on FileSystemException catch (error, stack) {
    if (!await context.os.folderExists(folder)) {
      return (
        files: <String, FileFacts>{},
        folders: <String>{},
        links: <String>{},
        unread: <String>{},
      );
    }
    Error.throwWithStackTrace(error, stack);
  }
  return (files: files, folders: folders, links: links, unread: unread);
}

/// Throws when the tree at [folder] with the facts [facts] holds a link. A copied
/// link can point back into the tree, which a move then deletes, and a link left
/// out is lost.
void refuseLinks(StoreContext context, String folder, VolumeTreeFacts facts) {
  if (facts.links.isEmpty) return;
  throw FileSystemException(
    'The volume holds a link, which a copy cannot carry',
    context.os.systemPath('$folder${facts.links.first}'),
  );
}

/// Throws when the tree at [folder] with the facts [facts] holds something that
/// is no file or folder its path reaches.
void refuseUnread(StoreContext context, String folder, VolumeTreeFacts facts) {
  if (facts.unread.isEmpty) return;
  throw FileSystemException(
    'The volume holds something that is no file or folder with a readable '
    'name, which a copy cannot carry',
    context.os.systemPath('$folder${facts.unread.first}'),
  );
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

/// Whether [wrapper], a folder named as a volume that holds no marker, is what
/// a cut `create` or an engine that made its old path again leaves: nothing, or
/// the folder `data` alone, empty or with what the engine wrote in it. Anything
/// else beside `data` is not cellar's to delete: an earlier version let a caller
/// store an object there.
Future<bool> isVolumeRemains(StoreContext context, String wrapper) async {
  final data = nameOf(StorePaths.volumeDataOf(wrapper));
  await for (final entry in context.os.listFolder(wrapper, recursive: false)) {
    if (entry.isFile || nameOf(entry.path) != data) return false;
  }
  return true;
}

/// The bytes of the files under [folder] except the file [without]; 0 when the
/// folder is gone by the time it is listed.
Future<int> volumeTreeSize(
  StoreContext context,
  String folder, {
  required String without,
}) async {
  var total = 0;
  try {
    await for (final entry in context.os.listFolder(folder, recursive: true)) {
      if (entry.isFile && entry.path != without) {
        total += (await context.os.statFile(entry.path))?.size ?? 0;
      }
    }
  } on FileSystemException catch (error, stack) {
    if (!await context.os.folderExists(folder)) return 0;
    Error.throwWithStackTrace(error, stack);
  }
  return total;
}
