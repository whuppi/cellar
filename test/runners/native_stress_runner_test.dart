/// Runs the stress batteries on the VM: two processes or isolates on one real
/// folder for thousands of commits, and calls that collide on one name. They
/// carry the `stress` tag, so `--exclude-tags=stress` skips them for a fast
/// local run.
library;

import '../stress/file_system_collision_battery.dart';
import '../stress/file_system_soak_battery.dart';

void main() {
  registerFileSystemCollisionTests();
  registerFileSystemSoakTests();
}
