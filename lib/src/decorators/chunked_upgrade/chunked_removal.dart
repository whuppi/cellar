/// The removal record of an old chunk object. Step 1 turns the object's
/// manifest into the record, which makes the object gone to every reader.
/// Steps 2 and 3 take the chunks under the key and then the record. Only the
/// engine calls these; the caller holds the key's door.
library;

import 'package:cellar/src/contract/errors.dart' show StorageError;
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_old_objects.dart';
import 'package:cellar/src/rules/reserved_metadata.dart' show metaRemoved;

/// The value [metaRemoved] holds in a removal record.
const String removalValue = '1';

/// Whether [info], the object at a manifest's key, is a removal record: no
/// body and exactly the one name.
bool isRemovalRecord(ObjectInfo info) =>
    info.size == 0 &&
    info.metadata.length == 1 &&
    info.metadata[metaRemoved] == removalValue;

/// Step 1: the manifest at [manifestKey], as [info] read it, becomes the
/// record. It holds only while the manifest is unchanged, where the store has
/// conditions.
Future<void> markRemoved(
  StorageBackend old,
  String manifestKey,
  ObjectInfo info,
) => old.replaceMetadata(
  manifestKey,
  metadata: const {metaRemoved: removalValue},
  ifMatch: old.capabilities.conditions ? info.etag : null,
);

/// Steps 2 and 3 for the record of [key], which [record] read. Answers false
/// when a store error left chunks or the record behind; the record then
/// stays for the next try.
Future<bool> removeRecorded(
  StorageBackend old,
  OldChunkReader reader,
  String key,
  ObjectInfo record,
) async {
  try {
    if (!await reader.reapChunks(old, key)) return false;
    await old.delete(
      reader.manifestKey(key),
      ifMatch: old.capabilities.conditions ? record.etag : null,
    );
  } on StorageError {
    return false;
  }
  return true;
}
