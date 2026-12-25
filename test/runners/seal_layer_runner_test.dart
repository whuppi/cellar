// vm-only: the file system lane needs a folder.
@TestOn('vm')
library;

import 'package:test/test.dart';

import '../batteries/seal_format_battery.dart';
import '../batteries/sealed_layer_battery.dart';
import '../batteries/sealed_objects_battery.dart';
import '../harness/in_memory_backend.dart';
import '../harness/part_stacks.dart';
import '../platform/native/file_system_sealed_objects_battery.dart';

void main() {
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
  }
  registerFileSystemSealedObjectsTests();
}
