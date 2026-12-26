// vm-only: the batteries of the file system lane need a folder.
@TestOn('vm')
library;

import 'package:test/test.dart';

import '../harness/real_folder_model.dart';
import '../platform/native/ask_law_battery.dart';
import '../platform/native/cellar_at_path_battery.dart';
import '../platform/native/encryption_refusal_battery.dart';
import '../platform/native/file_system_checksum_battery.dart';
import '../platform/native/file_system_conditions_battery.dart';
import '../platform/native/file_system_conformance_battery.dart';
import '../platform/native/file_system_every_call_battery.dart';
import '../platform/native/file_system_key_namespace_battery.dart';
import '../platform/native/file_system_materialize_name_battery.dart';
import '../platform/native/file_system_order_battery.dart';
import '../platform/native/file_system_same_key_battery.dart';
import '../platform/native/file_system_spec_battery.dart';
import '../platform/native/frozen_strings_battery.dart';
import '../platform/native/locked_files_battery.dart';
import '../platform/native/materialize_behavior_battery.dart';
import '../platform/native/plaintext_handles_battery.dart';

/// The batteries that the sweep of the encryption's old names changes on the
/// file system, alone, each in a group named by its file.
void main() {
  group('[real_folder_model]', () {
    for (final maxTouched in [4, 1024]) {
      for (final enforce in [false, true]) {
        group('touched $maxTouched, enforced $enforce', () {
          runRealFolderModel(
            encrypted: true,
            maxTouched: maxTouched,
            enforceOnWrite: enforce,
          );
        });
      }
    }
  });
  group('[ask_law]', registerAskLawNativeTests);
  group('[cellar_at_path]', registerCellarAtPathTests);
  group('[encryption_refusal]', registerEncryptionRefusalTests);
  group('[file_system_checksum]', registerFileSystemChecksumTests);
  group('[file_system_conditions]', registerFileSystemConditionsTests);
  group('[file_system_conformance]', () {
    registerFileSystemConformanceTests();
    registerFileSystemConformanceTests(windowsStyle: true);
  });
  group('[file_system_every_call]', registerFileSystemEveryCallTests);
  group('[file_system_key_namespace]', registerFileSystemKeyNamespaceTests);
  group(
    '[file_system_materialize_name]',
    registerFileSystemMaterializeNameTests,
  );
  group('[file_system_order]', registerFileSystemOrderTests);
  group('[file_system_same_key]', registerFileSystemSameKeyTests);
  group('[file_system_spec]', registerFileSystemSpecTests);
  group('[frozen_strings]', registerFrozenStringsTests);
  group('[locked_files]', registerLockedFilesTests);
  group('[materialize_behavior]', registerMaterializeBehaviorTests);
  group('[plaintext_handles]', registerPlaintextHandlesTests);
}
