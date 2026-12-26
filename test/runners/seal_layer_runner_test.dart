// vm-only: the file system lane needs a folder.
@TestOn('vm')
library;

import 'package:test/test.dart';

import '../batteries/chunk_buffer_battery.dart';
import '../batteries/cellar_names_stamp_battery.dart';
import '../batteries/move_rewriting_battery.dart';
import '../batteries/seal_format_battery.dart';
import '../batteries/sealed_layer_battery.dart';
import '../batteries/sealed_objects_battery.dart';
import '../batteries/sealed_transfers_battery.dart';
import '../harness/in_memory_backend.dart';
import '../harness/part_stacks.dart';
import '../platform/native/file_system_record_rewrite_battery.dart';
import '../platform/native/file_system_sealed_move_crash_battery.dart';
import '../platform/native/file_system_sealed_objects_battery.dart';

void main() {
  runChunkBufferBattery();
  runSealFormatBattery();
  for (final (name, create) in <(String, SealedStore Function())>[
    ('InMemoryBackend', () => (store: InMemoryBackend(), close: () async {})),
    (
      'PartStoreBackend over MemoryPartStore',
      () => (store: partStoreBackend(partSize: 1024), close: () async {}),
    ),
  ]) {
    runSealedObjectsBattery(name, create);
    runSealedLayerBattery(name, create);
    if (name.startsWith('PartStore')) {
      runSealedTransfersBattery(name, create);
      runMoveRewritingBattery(name, () => create().store);
      runCellarNamesStampBattery(name, () => create().store);
    }
  }
  runSealedRecordRoomBattery();
  registerFileSystemSealedObjectsTests();
  registerFileSystemSealedMoveCrashTests();
  registerFileSystemRecordRewriteTests();
}
