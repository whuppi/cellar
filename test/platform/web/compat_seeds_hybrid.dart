// vm-only: the VM side of the browser suite's seed set. The browser cannot read
// the environment, so the browser suite spawns this file, which reads the two
// settings and sends them back as strings. The seed spec is parsed in the
// browser suite, by the same function the VM runners use.
library;

import 'dart:io';

/// Sends `CELLAR_COMPAT_SEEDS` and `CELLAR_COMPAT_ROTATING` back to the
/// browser suite, as a map of two strings (empty when unset). [channel] is the
/// hybrid channel package:test hands the file; its type is not named here, so
/// the package is not a dependency of this file.
void hybridMain(dynamic channel) {
  (channel as dynamic).sink.add(<String, String>{
    'spec': Platform.environment['CELLAR_COMPAT_SEEDS'] ?? '',
    'rotating': Platform.environment['CELLAR_COMPAT_ROTATING'] ?? '',
  });
}
