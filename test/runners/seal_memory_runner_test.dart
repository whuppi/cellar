/// The store of memory under the encryption layer, on the VM and in a browser.
/// It goes when the old tests are swept and native_batteries.dart and
/// web_batteries.dart build again.
library;

import 'package:cellar/testing.dart';
import 'package:test/test.dart';

import '../batteries/cellar_names_stamp_battery.dart';
import '../batteries/move_rewriting_battery.dart';
import '../batteries/sealed_move_time_battery.dart';
import '../batteries/sealed_objects_battery.dart';
import '../batteries/sealed_transfers_battery.dart';
import '../harness/in_memory_backend.dart';
import '../harness/kit_time.dart';
import '../harness/timeouts.dart';

void main() {
  for (final (label, suite) in [
    (
      'InMemoryBackend',
      StorageBackendConformance(
        create: InMemoryBackend.new,
        timeFactor: kitTimeFactor,
      ),
    ),
    (
      'EncryptedBackend over InMemory',
      StorageBackendConformance(
        create: () => sealedBox(InMemoryBackend()),
        timeFactor: kitTimeFactor,
      ),
    ),
  ]) {
    group('StorageBackend conformance — $label', () {
      for (final check in suite.checks) {
        test(
          check.name,
          check.run,
          timeout: t((check.timeout.inSeconds / kitTimeFactor).ceil()),
        );
      }
    });
  }
  runMoveRewritingBattery('InMemoryBackend', InMemoryBackend.new);
  runCellarNamesStampBattery('InMemoryBackend', InMemoryBackend.new);
  SealedStore memory() => (store: InMemoryBackend(), close: () async {});
  runSealedObjectsBattery('InMemoryBackend', memory);
  runSealedTransfersBattery('InMemoryBackend', memory);
  runSealedMoveTimeBattery();
}
