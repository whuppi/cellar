// vm-only: reads the sources of lib/src with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// A read of the wall clock or of elapsed time, called or passed by reference
/// (`DateTime.now` as a default value is a read too).
final _clockRead = RegExp(r'DateTime\.now\b|\bStopwatch\b');

/// The files that may read the clock: the seam, and the test support in
/// `lib/src/testing`, which a test fixes with a clock of its own.
bool _mayRead(String path) =>
    path == 'lib/src/foundation/clock.dart' ||
    path == 'lib/src/foundation/monotonic/monotonic_io.dart' ||
    path.startsWith('lib/src/testing/');

/// Every line under lib/src, as `path:line: text`, that reads the clock
/// outside the seam. A comment line is not a read.
List<String> clockReads(Directory root) {
  final found = <String>[];
  for (final entity in root.listSync(recursive: true)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    final path = entity.path.replaceAll(r'\', '/');
    if (_mayRead(path)) continue;
    final lines = entity.readAsLinesSync();
    for (var i = 0; i < lines.length; i++) {
      final code = lines[i].trimLeft();
      if (code.startsWith('//')) continue;
      if (_clockRead.hasMatch(code)) found.add('$path:${i + 1}: $code');
    }
  }
  found.sort();
  return found;
}

/// The files that delete by age, and every file of a folder that does. Each read
/// of the clock in them is a read a deletion may act on, so it is refused unless
/// its line says why.
const _deletingPaths = [
  'lib/src/cellar/lifecycle/',
  'lib/src/backends/file_system/file_system_backend_io.dart',
  'lib/src/backends/file_system/store/',
  'lib/src/backends/indexed_db/indexed_db_backend_web.dart',
  'lib/src/backends/indexed_db/store/',
];

final List<String> _deletingFiles = [
  for (final path in _deletingPaths)
    if (path.endsWith('.dart'))
      path
    else if (Directory(path).existsSync())
      for (final entity in Directory(path).listSync(recursive: true))
        if (entity is File && entity.path.endsWith('.dart'))
          entity.path.replaceAll(r'\', '/'),
]..sort();

final _clockCall = RegExp(r'\b_?now\(\)');

/// Every line of [_deletingFiles] that calls a clock and carries no
/// `clock-ok: <reason>` mark, as `path:line: text`. A comment line is not a
/// call and is not read. The marked lines are returned by [markedClockCalls].
List<String> unmarkedClockCalls() {
  final found = <String>[];
  for (final path in _deletingFiles) {
    final lines = File(path).readAsLinesSync();
    for (var i = 0; i < lines.length; i++) {
      final code = lines[i].trimLeft();
      if (code.startsWith('//')) continue;
      if (!_clockCall.hasMatch(code)) continue;
      if (RegExp(r'clock-ok:\s*\S').hasMatch(code)) continue;
      found.add('$path:${i + 1}: $code');
    }
  }
  return found;
}

/// The lines of [_deletingFiles] that call a clock and carry a mark.
List<String> markedClockCalls() {
  final found = <String>[];
  for (final path in _deletingFiles) {
    final lines = File(path).readAsLinesSync();
    for (var i = 0; i < lines.length; i++) {
      if (_clockCall.hasMatch(lines[i]) &&
          RegExp(r'clock-ok:\s*\S').hasMatch(lines[i])) {
        found.add('$path:${i + 1}: ${lines[i].trimLeft()}');
      }
    }
  }
  return found;
}

/// The unmarked clock calls the tree has today: none, since every deleting
/// age rule reads `deletionNow` and every other read carries `clock-ok:`. A
/// line is never added here.
const _expectedUnmarked = <String>[];

void main() {
  test('a deletion reads the clock only through one function, and every other '
      'read says why', () {
    final found = unmarkedClockCalls();
    expect(
      found,
      _expectedUnmarked,
      reason:
          'the unmarked clock calls in the deleting files must be exactly the '
          'expected list:\n${found.join('\n')}\nmarked:\n'
          '${markedClockCalls().join('\n')}',
    );
  });

  test('no file under lib/src reads the clock outside lib/src/foundation/clock.dart', () {
    final found = clockReads(Directory('lib/src'));
    expect(
      found,
      isEmpty,
      reason:
          'read time through lib/src/foundation/clock.dart:\n${found.join('\n')}',
    );
  });
}
