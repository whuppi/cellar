// vm-only: reads the tests with dart:io.
@TestOn('vm')
/// A test starts a program of its own through `startDartProgram` alone, which
/// says why. The tools of `dart` (`compile`, `analyze`, `pub`) run to their end
/// and are never killed, so the files named here start them directly.
library;

import 'dart:io';

import 'package:test/test.dart';

import 'import_scan.dart';

const _mayStartDart = {
  'test/guards/archive_guard_test.dart',
  'test/guards/migration_samples_guard_test.dart',
  'test/harness/dart_program.dart',
  'test/platform/native/held_locks_battery.dart',
};

void main() {
  test('a test starts a Dart program through startDartProgram alone', () {
    expect({
      for (final path in dartFilesUnder('test'))
        if (path != 'test/guards/dart_program_guard_test.dart' &&
            File(path).readAsStringSync().contains('resolvedExecutable'))
          path,
    }, _mayStartDart);
  });
}
