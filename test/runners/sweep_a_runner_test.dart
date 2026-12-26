// The batteries of lane A of the encryption sweep, until the tree builds whole.
import '../batteries/encrypted_battery.dart';
import '../batteries/encrypted_one_commit_battery.dart';
import '../batteries/encryption_mark_clear_battery.dart';
import '../batteries/header_read_battery.dart';
import '../batteries/later_minor_encryption_battery.dart';
import '../harness/in_memory_backend.dart';
import '../harness/part_stacks.dart';

void main() {
  runEncryptedBattery();
  runEncryptedOneCommitBattery(
    'InMemoryBackend',
    () => (store: InMemoryBackend(), close: () async {}),
  );
  runEncryptedOneCommitBattery(
    'PartStoreBackend over MemoryPartStore',
    () => (store: partStoreBackend(partSize: 1024), close: () async {}),
  );
  runHeaderReadBattery('InMemoryBackend', InMemoryBackend.new);
  runHeaderReadBattery(
    'PartStoreBackend over MemoryPartStore',
    () => partStoreBackend(partSize: 1024),
  );
  runEncryptionMarkClearBattery();
  registerLaterMinorEncryptionTests();
}
