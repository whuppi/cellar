/// Runs every battery that opens a store an earlier build wrote: the committed
/// stores of the releases, the states a cut of 1.0.0 leaves, and the rung that
/// renames an earlier build's files. They take as long as every other battery
/// of the filesystem together, so they are a file of their own, and
/// `dart test` runs it beside native_file_system_runner_test.dart.
///
/// Both files are isolates of one process, so no battery of either may change
/// what a process has once, such as its current folder.
library;

import '../platform/native/compat_fixtures_battery.dart';
import '../platform/native/cut_1_0_0_battery.dart';
import '../platform/native/format_1_fixtures_battery.dart';
import '../platform/native/names_rung_battery.dart';
import '../platform/native/old_states_battery.dart';
import '../platform/native/sealed_format_native.dart';

void main() {
  registerCompatFixturesTests();
  registerShortened100Tests();
  registerCut100Tests();
  registerNamesRungTests();
  registerNamesRungTests(windowsStyle: true);
  registerOldStatesTests();
  registerSealedFormatNativeTests();
  registerFormat1FixtureTests();
}
