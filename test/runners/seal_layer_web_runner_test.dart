/// The sealed layer over IndexedDB and the stores of memory, in a browser. It
/// goes when the old tests are swept and web_batteries.dart builds again.
@TestOn('browser')
library;

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../batteries/cellar_names_stamp_battery.dart';
import '../batteries/chunk_buffer_battery.dart';
import '../batteries/move_rewriting_battery.dart';
import '../batteries/seal_format_battery.dart';
import '../batteries/sealed_layer_battery.dart';
import '../batteries/sealed_objects_battery.dart';
import '../batteries/sealed_transfers_battery.dart';
import '../harness/part_stacks.dart';
import '../platform/web/chunk_buffer_web_battery.dart';

void main() {
  var counter = 0;
  IndexedDbBackend fresh() =>
      IndexedDbBackend(databaseName: 'cellar_seal_layer_${counter++}');
  SealedStore indexedDb() {
    final store = fresh();
    return (store: store, close: store.dispose);
  }

  SealedStore parts() =>
      (store: partStoreBackend(partSize: 1024), close: () async {});

  runChunkBufferBattery();
  registerChunkBufferWebBattery();
  runSealFormatBattery();
  runSealedRecordRoomBattery();
  for (final (name, create) in [
    ('IndexedDbBackend', indexedDb),
    ('PartStoreBackend over MemoryPartStore', parts),
  ]) {
    runSealedObjectsBattery(name, create);
    runSealedLayerBattery(name, create);
    runSealedTransfersBattery(name, create);
  }
  runMoveRewritingBattery('IndexedDbBackend', fresh);
  runCellarNamesStampBattery('IndexedDbBackend', fresh);
}
