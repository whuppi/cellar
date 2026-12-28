/// The IndexedDB old-format ladder: the list of readers and the one doorway
/// the main path may reach them through.
library;

import 'package:cellar/src/backends/indexed_db/format/from_1/indexed_db_from_1_reader.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart';
import 'package:meta/meta.dart';

export 'from_1/indexed_db_from_1_names.dart' show indexedDbFrom1FilesStore;

/// Every registered IndexedDB format reader, oldest first.
const List<OldObjectReader> indexedDbReaders = [IndexedDbFrom1Reader()];

/// The format numbers of the readers the ladder probed, in order. A test
/// reads it to prove a reader below a store's `born` is skipped without a
/// probe.
@visibleForTesting
final List<int> indexedDbLadderProbes = [];

/// Opens the readers that hold any record of the store, newest first, and
/// returns the engine over them, or null when the store holds no old object.
///
/// A reader whose format is below [born] is skipped without a probe: a
/// store created at a later format cannot hold an earlier one. A reader whose
/// stores the database does not have is skipped too, since a database that
/// no cellar build made holds no record of that layout. A `born` that is
/// missing or too low costs extra probes, never a wrong read; one above the truth
/// would hide old objects, so no build writes one.
Future<OldObjectsEngine?> openOldObjects(
  OldObjectsHost host, {
  required int born,
}) async {
  final db = await host.rungDatabase('');
  final present = <OldObjectReader>[];
  for (final reader in indexedDbReaders.reversed) {
    if (reader.format < born) continue;
    final names = db.objectStoreNames;
    if (!reader.spaces.every((space) => names.contains(space))) continue;
    indexedDbLadderProbes.add(reader.format);
    if (await reader.holdsAny(db)) present.add(reader);
  }
  return present.isEmpty ? null : OldObjectsEngine(host, present);
}
