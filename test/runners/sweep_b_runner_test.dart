/// The shared batteries of one lane of the encryption sweep, on the VM and in a
/// browser. It goes when native_batteries.dart and web_batteries.dart build
/// again.
library;

import '../batteries/ask_law_battery.dart';
import '../batteries/cellar_battery.dart';
import '../batteries/checksum_battery.dart';
import '../batteries/chunk_removal_battery.dart';
import '../batteries/chunk_rung_battery.dart';
import '../batteries/core_battery.dart';
import '../batteries/damaged_record_battery.dart';
import '../batteries/encryption_asked_battery.dart';
import '../batteries/lifecycle_battery.dart';
import '../batteries/locked_battery.dart';
import '../batteries/own_records_battery.dart';
import '../batteries/part_store_battery.dart';
import '../batteries/persistence_battery.dart';
import '../batteries/same_key_battery.dart';
import '../batteries/stack_battery.dart';
import '../batteries/state_scope_battery.dart';
import '../batteries/stored_bytes_battery.dart';
import '../batteries/testing_library_battery.dart';
import '../harness/checksum_stacks.dart';
import '../harness/damageable_store.dart';
import '../harness/in_memory_backend.dart';
import '../harness/key_length_stacks.dart';
import '../harness/part_stacks.dart';
import '../harness/same_key_stacks.dart';

void main() {
  runStackBattery();
  runAskLawBattery();
  runCellarBattery();
  runLifecycleBattery();
  runEncryptionAskedBattery(
    'InMemoryBackend',
    () => (backend: InMemoryBackend(), files: null),
  );
  runEncryptionAskedBattery(
    'PartStoreBackend over MemoryPartStore',
    () => (backend: partStoreBackend(), files: null),
  );
  runEncryptionAskedUpgradeBattery();
  registerLockedTests();
  runChunkRemovalBattery();
  runChunkRungBattery();
  for (final encrypted in [false, true]) {
    runOwnRecordsBattery(
      '${encrypted ? 'EncryptedBackend over ' : ''}PartStoreBackend',
      partStoreBackend,
      encrypted: encrypted,
    );
  }
  runPartStoreBattery();
  runPersistenceBattery();
  runPureStateScopeBatteries();
  runStateEncryptionBattery();
  runPureStoredBytesBatteries();
  runTestingLibraryBattery();
  runCoreBattery();
  runDamagedUpgradeBattery();
  runNewerPartRecordBattery();
  for (final conditions in [true, false]) {
    runDamagedRecordBattery(
      'PartStoreBackend over MemoryPartStore, conditions $conditions',
      () => damageablePartStore(conditions: conditions),
    );
  }

  // The shared stacks of the harness.
  runPureKeyLengthBatteries();
  runPureSameKeyBatteries();
  runSameKeyChunkBattery('over MemoryPartStore');
  for (final stack in pureChecksumStacks) {
    runChecksumBattery(stack.label, stack.create, encrypts: stack.encrypts);
  }
}
