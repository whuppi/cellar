// vm-only: the VM side of the switch of the law of blocks. A browser cannot read
// the environment, so the battery spawns this file, which reads it.
library;

import 'dart:io';

/// Sends `BLOCK_LAW` to the battery, as a string that is empty when it is unset.
/// The Makefile sets it, and says what it may be. [channel] is the hybrid channel
/// package:test hands the file; its type is not named here, so the package is not
/// a dependency of this file.
void hybridMain(dynamic channel) {
  (channel as dynamic).sink.add(Platform.environment['BLOCK_LAW'] ?? '');
}
