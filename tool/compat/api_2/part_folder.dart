/// The folder side of the `partStore` fixtures: the bucket folder a fixture pack
/// unpacks to holds `records/` and `parts/`, the files of a CompatPartStore
/// (compat_part_store.dart). Native only: the runner and the battery use it,
/// the web driver never does.
library;

import 'dart:io';
import 'dart:typed_data';

import 'compat_part_store.dart';

/// The store the bucket folder [dir] holds, or an empty store when the folder is
/// absent.
CompatPartStore loadPartFolder(String dir) {
  final root = Directory(dir);
  if (!root.existsSync()) return CompatPartStore();
  final entries = <String, Uint8List>{};
  for (final entity in root.listSync(recursive: true)) {
    if (entity is! File) continue;
    final relative = entity.path
        .substring(root.path.length + 1)
        .replaceAll(r'\', '/');
    entries[relative] = entity.readAsBytesSync();
  }
  return CompatPartStore.fromEntries(entries);
}

/// Writes [store] as the files of the bucket folder [dir], in place of the
/// records and parts it holds.
void savePartFolder(CompatPartStore store, String dir) {
  for (final kind in ['records', 'parts']) {
    final folder = Directory('$dir/$kind');
    if (folder.existsSync()) folder.deleteSync(recursive: true);
  }
  for (final entry in store.entries.entries) {
    final file = File('$dir/${entry.key}');
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(entry.value);
  }
}
