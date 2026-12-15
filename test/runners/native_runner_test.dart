/// Runs every platform-blind battery on the VM. The SAME batteries run
/// in real Chrome via web_runner_test.dart — one spec, two worlds, a
/// platform-dependent result is a red build, not an unknown.
///
/// The list lives in native_batteries.dart, which the phone's app calls too.
///
/// Platform-bound suites (real filesystem, Blob URLs) are quarantined
/// in test/platform/ and never appear here.
library;

import 'native_batteries.dart';

void main() {
  registerNativeBatteries();
}
