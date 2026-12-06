/// Runs the stress batteries on the VM: two processes or isolates on one real
/// folder for thousands of commits. They carry the `stress` tag, so
/// `--exclude-tags=stress` skips them for a fast local run.
library;

import '../stress/file_system_soak_battery.dart';

void main() {
  registerFileSystemSoakTests();
}
