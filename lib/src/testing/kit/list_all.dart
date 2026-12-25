import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';

/// Every object of [backend] under [prefix] with its metadata: the walk of
/// `listPage` with information. For tests that read a whole backend. An object
/// whose information is null is taken for a corrupt encrypted one: it is
/// listed with its stored size and `encrypted` true.
Future<List<ObjectInfo>> listAll(StorageBackend backend, String prefix) async {
  final infos = <ObjectInfo>[];
  String? cursor;
  do {
    final page = await backend.listPage(
      prefix,
      cursor: cursor,
      limit: 256,
      withInfo: true,
    );
    for (final entry in page.entries) {
      infos.add(
        entry.info ??
            ObjectInfo(
              key: entry.key,
              size: entry.storedBytes,
              storedBytes: entry.storedBytes,
              lastModified: entry.lastModified,
              encrypted: true,
            ),
      );
    }
    cursor = page.cursor;
  } while (cursor != null);
  return infos;
}

/// Test support: `backend.list(prefix)`, the walk of [listAll]. It is not a
/// contract method, and a `Cellar` or a `StorageScope` keeps its own `list`.
extension ListAllForTests on StorageBackend {
  /// Every object under [prefix] with its metadata: [listAll] of this backend.
  Future<List<ObjectInfo>> list(String prefix) => listAll(this, prefix);
}
