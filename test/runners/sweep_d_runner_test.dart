/// Lane D's batteries alone, while the whole tree does not build. It goes when
/// native_file_system_runner_test.dart builds again.
@TestOn('vm')
library;

import 'package:test/test.dart';

import '../platform/native/chunk_upgrade_battery.dart';
import '../platform/native/compat_encryptor_battery.dart';
import '../platform/native/compat_fixtures_battery.dart';
import '../platform/native/cut_1_0_0_battery.dart';
import '../platform/native/encrypted_metadata_spec_battery.dart';
import '../platform/native/file_system_migrations_battery.dart';
import '../platform/native/record_of_body_battery.dart';

void main() {
  registerCompatFixturesTests();
  runChunkUpgradeTests();
  registerFileSystemMigrationsTests();
  registerCut100Tests();
  registerShortened100Tests();
  registerEncryptedMetadataSpecTests();
  registerRecordOfBodyTests();
  registerTransferredFileTests();
  registerCompatEncryptorTests();
}
