/// The IndexedDB backend's public constructor takes no clock (P66): a clock is
/// a seam of the tests, reached through `indexedDbBackendWithSeams`, as the file
/// system's seam is. The web and the unsupported twin both declare that seam.
library;

import 'dart:io';

import 'package:test/test.dart';

const _web = 'lib/src/backends/indexed_db/indexed_db_backend_web.dart';
const _unsupported =
    'lib/src/backends/indexed_db/indexed_db_backend_unsupported.dart';

/// The text of the public constructor of [path]: from `IndexedDbBackend({` to
/// the `}) :` or `}) {` that closes its parameters, whichever comes first.
String _publicConstructor(String path) {
  final text = File(path).readAsStringSync();
  final start = text.indexOf('IndexedDbBackend({');
  expect(start, isNot(-1), reason: '$path has no public constructor');
  final ends = [
    text.indexOf('}) :', start),
    text.indexOf('}) {', start),
    text.indexOf('}) =>', start),
  ].where((at) => at != -1);
  expect(ends, isNotEmpty, reason: '$path: the constructor does not close');
  return text.substring(start, ends.reduce((a, b) => a < b ? a : b));
}

void main() {
  test('the public constructor of the web backend takes no clock', () {
    expect(_publicConstructor(_web), isNot(contains('clock')));
  });

  test('the unsupported twin takes no clock either', () {
    expect(_publicConstructor(_unsupported), isNot(contains('clock')));
  });

  test('neither class has a static member: a switch of the tests is a function '
      'of its own beside the class', () {
    for (final path in [_web, _unsupported]) {
      expect(
        [
          for (final line in File(path).readAsLinesSync())
            if (line.startsWith('  static ')) line.trim(),
        ],
        isEmpty,
        reason: '$path: a static of a public class is public for good',
      );
    }
  });

  test('both files declare indexedDbBackendWithSeams with a clock', () {
    for (final path in [_web, _unsupported]) {
      final text = File(path).readAsStringSync();
      expect(
        text,
        contains('indexedDbBackendWithSeams({'),
        reason: '$path declares no seam',
      );
    }
  });
}
