// vm-only: reads lib, test and example sources and the real-time table with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// A real wait lives only where tool/real_time_sites.tsv says. The table is
/// the mark: a new caller of a named real wait is a red diff in one reviewed
/// file, never a scattered delay.
const _tablePath = 'tool/real_time_sites.tsv';

/// This file names the wait functions, so it is not scanned.
const _self = 'test/guards/real_time_guard_test.dart';

/// The folders the guard reads.
const _roots = ['lib', 'test', 'example', 'example_flutter'];

/// The two files that declare the named real waits.
const _declarations = {
  'lib/src/testing/kit/real_time.dart',
  'test/harness/real_time.dart',
};

/// The named waits of the testing library.
final Map<String, RegExp> _functions = {
  for (final name in [
    'clockMovesOn',
    'clockReadsLaterThan',
    'givenTime',
    'sampleEvery',
  ])
    name: RegExp('\\b$name\\s*\\('),
};

/// One call site: the file, its 1-based line, the function and the line.
typedef _Hit = ({String path, int line, String function, String text});

/// One row of the table: path, function, count, reason.
typedef _Row = ({String path, String function, int count, String reason});

/// The rows of the table. A malformed row, an unknown function, a repeated
/// key or a row naming a declaration file fails the guard here.
List<_Row> _rows() {
  final file = File(_tablePath);
  if (!file.existsSync()) fail('$_tablePath is missing');
  final out = <_Row>[];
  final keys = <(String, String)>{};
  for (final raw in file.readAsLinesSync()) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final parts = raw.split('\t');
    if (parts.length != 4) {
      fail('a table row has four tab-separated columns: $raw');
    }
    final (path, function, countText, reason) = (
      parts[0],
      parts[1],
      parts[2],
      parts[3],
    );
    if (_declarations.contains(path)) {
      fail('no row names a declaration file: $raw');
    }
    if (!_functions.containsKey(function)) {
      fail('unknown function "$function" in $_tablePath: $raw');
    }
    final count = int.tryParse(countText);
    if (count == null || count < 1) {
      fail('the count is a positive integer: $raw');
    }
    if (!keys.add((path, function))) {
      fail('the table has two rows for $path $function');
    }
    out.add((path: path, function: function, count: count, reason: reason));
  }
  return out;
}

/// Every call of every named wait in the Dart sources under [_roots], a
/// comment line skipped, sorted by path then line.
List<_Hit> _scan() {
  final hits = <_Hit>[];
  for (final root in _roots) {
    final directory = Directory(root);
    if (!directory.existsSync()) continue;
    for (final entity in directory.listSync(recursive: true)) {
      if (entity is! File) continue;
      final path = entity.path.replaceAll(r'\', '/');
      if (!path.endsWith('.dart') ||
          path == _self ||
          _declarations.contains(path)) {
        continue;
      }
      final lines = entity.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (lines[i].trimLeft().startsWith('//')) continue;
        for (final MapEntry(key: function, value: expression)
            in _functions.entries) {
          final count = expression.allMatches(lines[i]).length;
          for (var n = 0; n < count; n++) {
            hits.add((
              path: path,
              line: i + 1,
              function: function,
              text: lines[i].trim(),
            ));
          }
        }
      }
    }
  }
  hits.sort((a, b) {
    final byPath = a.path.compareTo(b.path);
    if (byPath != 0) return byPath;
    final byLine = a.line.compareTo(b.line);
    if (byLine != 0) return byLine;
    return a.function.compareTo(b.function);
  });
  return hits;
}

void main() {
  test('a named real wait is called only where tool/real_time_sites.tsv says', () {
    final rows = _rows();
    final hits = _scan();

    final found = <(String, String), List<_Hit>>{};
    for (final hit in hits) {
      found.putIfAbsent((hit.path, hit.function), () => []).add(hit);
    }

    final byKey = {for (final row in rows) (row.path, row.function): row};
    final problems = <String>[];

    for (final entry in found.entries) {
      final row = byKey[entry.key];
      if (row == null) {
        for (final hit in entry.value) {
          problems.add('${hit.path}:${hit.line}: ${hit.function}: ${hit.text}');
        }
        continue;
      }
      if (row.count == entry.value.length) continue;
      problems.add(
        '${row.path}: ${row.function}: the table says ${row.count}, '
        'found ${entry.value.length}:',
      );
      for (final hit in entry.value) {
        problems.add('  ${hit.path}:${hit.line}: ${hit.text}');
      }
    }

    for (final row in rows) {
      if (!found.containsKey((row.path, row.function))) {
        problems.add(
          '${row.path}: ${row.function}: the row matched nothing (remove it)',
        );
      }
    }

    expect(
      problems,
      isEmpty,
      reason:
          '${problems.length} real-time site problem(s):\n${problems.join('\n')}',
    );
  });
}
