// Writes test/fixtures/old_states/v1_0_0.json again: the release's real code
// makes every state of runner/bin/states.dart.in. Run it by hand after that
// file changes; CELLAR_COMPAT_SCRATCH must name a folder for its temp packages.
// `make test-cross-version` compares the committed file with a fresh run.
library;

import 'dart:io';

import 'native/old_states.dart';

Future<void> main() async {
  final folder = Directory(
    Platform.environment['CELLAR_COMPAT_SCRATCH'] ??
        (throw StateError('set CELLAR_COMPAT_SCRATCH to a folder')),
  ).absolute.createTempSync('old_states_');
  try {
    final states = await makeOldStates('v1.0.0', folder.path);
    File(oldStatesPath)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(encodeOldStates(states));
    stdout.writeln('$oldStatesPath: ${states.length} states');
  } finally {
    folder.deleteSync(recursive: true);
  }
}
