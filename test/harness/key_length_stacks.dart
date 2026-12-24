/// The stacks the key length battery runs over on every platform. The runners
/// call [runPureKeyLengthBatteries]; a stack that needs a platform is
/// registered by the runner that has it, with [runKeyLengthBattery].
library;

import 'package:cellar/backend.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show ChunkedBackendUpgrade, chunkedBackendUpgradeDrained;

import '../batteries/key_length_battery.dart';
import 'fake_encryptor.dart';
import 'in_memory_backend.dart';
import 'part_stacks.dart';

/// Runs the length checks over every stack that needs no platform.
void runPureKeyLengthBatteries() {
  runKeyLengthBattery(
    'InMemoryBackend',
    () async => keyLengthStackOf(InMemoryBackend()),
  );
  runKeyLengthBattery(
    'PartStoreBackend over MemoryPartStore',
    () async => keyLengthStackOf(partStoreBackend()),
  );
  runKeyLengthBattery(
    'EncryptedBackend over InMemory',
    () async => keyLengthStackOf(
      EncryptedBackend(
        inner: InMemoryBackend(),
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('key-length-key'),
      ),
    ),
  );
  runKeyLengthBattery('ChunkedBackendUpgrade over InMemory', () async {
    final oldStore = InMemoryBackend();
    final current = InMemoryBackend();
    final upgrade = ChunkedBackendUpgrade(oldStore: oldStore, current: current);
    await chunkedBackendUpgradeDrained(upgrade);
    return (
      backend: upgrade,
      close: () async {
        await upgrade.dispose();
        await oldStore.dispose();
        await current.dispose();
      },
    );
  });
}
