// vm-only: reads the tests with dart:io.
@TestOn('vm')
/// A test kills an isolate through `RestingIsolate` alone. Before Dart 3.15 a
/// kill that lands inside `NativeFinalizer.attach` crashes a JIT process
/// (https://github.com/dart-lang/sdk/issues/64897), so a kill at any moment
/// makes a test that fails now and then. The compiled program
/// `test/harness/killed_locks.dart` is the one place for those.
library;

import 'dart:io';

import 'package:test/test.dart';

import 'import_scan.dart';

/// The files that may call `Isolate.kill`.
const _mayKill = {
  'test/harness/resting_isolate.dart',
  'test/harness/killed_locks.dart',
};

/// A kill of an isolate: with a priority or with nothing. A process is killed
/// with a `ProcessSignal`.
final _kill = RegExp(r'\.kill\(\s*(?:priority\s*:|\))');

void main() {
  test('an isolate is told from a process', () {
    for (final isolate in [
      'a.kill();',
      'a.kill(priority: Isolate.immediate);',
      'a.kill(\n  priority: Isolate.beforeNextEvent,\n);',
    ]) {
      expect(_kill.hasMatch(isolate), isTrue, reason: isolate);
    }
    expect(_kill.hasMatch('p.kill(ProcessSignal.sigkill);'), isFalse);
    expect(_kill.hasMatch('rested.killAtRest();'), isFalse);
  });

  test('a test kills an isolate through RestingIsolate alone', () {
    final files = [
      ...dartFilesUnder('test'),
      ...dartFilesUnder('example_flutter/integration_test'),
    ];
    final found = {
      for (final path in files)
        if (path != 'test/guards/isolate_kill_guard_test.dart' &&
            _kill.hasMatch(File(path).readAsStringSync()))
          path,
    };
    expect(found, _mayKill);
  });
}
