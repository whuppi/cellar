import 'dart:js_interop';

import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/contract/errors.dart' show CorruptedObjectError;

import 'indexed_db_from_1_names.dart';
import 'indexed_db_from_1_records.dart';
import 'indexed_db_from_1_rows.dart';

/// What [raw], the row at the manifest key of [key], says, or null when it is
/// absent or no manifest.
From1Record? manifestAt(String key, JSAny? raw) =>
    raw != null && isManifestShape(raw) ? parseOld(key, raw) : null;

/// The object whose manifest is [raw], the row at the manifest key of [key],
/// damaged or not; null for a removal record and for no manifest.
OldObject? standingManifestAt(String key, JSAny? raw) {
  try {
    final manifest = manifestAt(key, raw);
    return manifest == null || manifest.removed ? null : manifest.object();
  } on CorruptedObjectError catch (error) {
    return damagedObject(key, raw!, error);
  }
}

/// The object of [row], the plain record at [key], damaged or not.
OldObject plainAt(String key, JSAny row) {
  try {
    return parsePlain(key, row).object();
  } on CorruptedObjectError catch (error) {
    return damagedObject(key, row, error);
  }
}

/// Deletes the damaged record of [key]: its manifest row, else its plain one.
/// A record that reads again by now is left. The chunks a damaged manifest
/// named have no name any more, and go with the reap that follows.
void removeDamagedIn(OldTx tx, String key, void Function(bool removed) then) {
  void deleteAt(String rowKey) {
    tx.delete(indexedDbFrom1FilesStore, rowKey.toJS);
    then(true);
  }

  rowIn(tx, indexedDbFrom1FilesStore, manifestKey(key), (raw) {
    final manifest = standingManifestAt(key, raw);
    if (manifest != null) {
      if (manifest.damage == null) return then(false);
      return deleteAt(manifestKey(key));
    }
    rowIn(tx, indexedDbFrom1FilesStore, key, (row) {
      final damaged =
          row != null && isPlainShape(row) && plainAt(key, row).damage != null;
      if (!damaged) return then(false);
      deleteAt(key);
    });
  });
}
