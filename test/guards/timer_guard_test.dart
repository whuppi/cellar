// vm-only: reads lib, test and example sources and the timer table with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// A timer lives only where tool/timer_sites.tsv says. The table is the mark:
/// a new timer anywhere is a red diff in one reviewed file, and no line of
/// code carries a comment or an ignore to allow it.
///
/// The guard fails on a match with no row, on a row whose count differs, on a
/// row that matches nothing, and on any timer site under a `from_N/` folder,
/// where no row can exist.
const _tablePath = 'tool/timer_sites.tsv';

/// This file names the patterns, so it is not scanned.
const _self = 'test/guards/timer_guard_test.dart';

/// The folders the guard reads.
const _roots = ['lib', 'test', 'example', 'tool', 'example_flutter'];

/// A named pattern of the guard. A [notInLib] pattern is matched everywhere
/// but lib/, where the clock guard owns `Stopwatch`.
final class _Pattern {
  _Pattern(this.name, String expression, {this.notInLib = false})
    : expression = RegExp(expression);

  final String name;
  final RegExp expression;
  final bool notInLib;
}

/// A timer, a delay, or a helper that hides one; a hand-made bound; a timer
/// inside injected JavaScript; and a Stopwatch in test or tool code. The
/// optional type argument of a call is `<...>`, one level of nesting deep: a
/// wider form would match a declaration such as `Future<T> name<T>(` across
/// its `>`.
final List<_Pattern> _patterns = [
  _Pattern(
    'timer',
    r'\bTimer\s*\(|\bTimer\.periodic\b|\bTimer\.run\b|'
        r'\bcreateTimer\b|\bcreatePeriodicTimer\b',
  ),
  _Pattern('delayed', r'\bFuture(<(?:[^<>()]|<[^<>()]*>)*>)?\.delayed\b'),
  _Pattern('future', r'\bFuture(<(?:[^<>()]|<[^<>()]*>)*>)?\('),
  _Pattern(
    'helper',
    r'\bpumpEventQueue\b|'
        r'\bStream(<(?:[^<>()]|<[^<>()]*>)*>)?\.periodic\b|'
        r'\bsleep\(',
  ),
  _Pattern('timeout', r'(?<![\w$])\.?timeout\('),
  _Pattern('js-timer', r'setTimeout|setInterval'),
  _Pattern('stopwatch', r'\bStopwatch\b', notInLib: true),
];

/// One timer site: the file, its 1-based line, the pattern's name, how many
/// times the pattern matched that line, and the line's text.
typedef _Hit = ({
  String path,
  int line,
  String pattern,
  int count,
  String text,
});

/// One row of the table: path, pattern, count, reason.
typedef _Row = ({String path, String pattern, int count, String reason});

final _fromLayoutFolder = RegExp(r'/from_\d+/');

bool _isOldLayout(String path) => _fromLayoutFolder.hasMatch(path);

final Set<String> _patternNames = {for (final p in _patterns) p.name};

/// The rows of the table. A malformed row, an unknown pattern, a repeated
/// key or a `from_N/` path fails the guard here.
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
    final (path, pattern, countText, reason) = (
      parts[0],
      parts[1],
      parts[2],
      parts[3],
    );
    if (_isOldLayout(path)) {
      fail('no row can name a from_N/ path: $raw');
    }
    if (!_patternNames.contains(pattern)) {
      fail('unknown pattern "$pattern" in $_tablePath: $raw');
    }
    final count = int.tryParse(countText);
    if (count == null || count < 1) {
      fail('the count is a positive integer: $raw');
    }
    if (!keys.add((path, pattern))) {
      fail('the table has two rows for $path $pattern');
    }
    out.add((path: path, pattern: pattern, count: count, reason: reason));
  }
  return out;
}

/// Every match of every pattern in the Dart sources under [_roots], a
/// comment line skipped, sorted by path then line.
List<_Hit> _scan() {
  final hits = <_Hit>[];
  for (final root in _roots) {
    for (final entity in Directory(root).listSync(recursive: true)) {
      if (entity is! File) continue;
      final path = entity.path.replaceAll(r'\', '/');
      if (!path.endsWith('.dart') || path == _self) continue;
      final inLib = path.startsWith('lib/');
      final lines = entity.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (lines[i].trimLeft().startsWith('//')) continue;
        for (final pattern in _patterns) {
          if (pattern.notInLib && inLib) continue;
          final count = pattern.expression.allMatches(lines[i]).length;
          if (count == 0) continue;
          hits.add((
            path: path,
            line: i + 1,
            pattern: pattern.name,
            count: count,
            text: lines[i].trim(),
          ));
        }
      }
    }
  }
  hits.sort((a, b) {
    final byPath = a.path.compareTo(b.path);
    if (byPath != 0) return byPath;
    final byLine = a.line.compareTo(b.line);
    if (byLine != 0) return byLine;
    return a.pattern.compareTo(b.pattern);
  });
  return hits;
}

void main() {
  test('the patterns match every timer form and skip what is not one', () {
    const hits = [
      ('Future<void>.delayed(', 'delayed'),
      ('Future<List<int>>.delayed(', 'delayed'),
      ('Future<void>(() {})', 'future'),
      ('Future(() {})', 'future'),
      ('Timer(', 'timer'),
      ('Timer.run(', 'timer'),
      ('Timer.periodic(', 'timer'),
      ('pumpEventQueue(times: 50)', 'helper'),
      ('Stream<int>.periodic(', 'helper'),
      ('x.timeout(', 'timeout'),
      ('timeout(d)', 'timeout'),
      ('setTimeout(', 'js-timer'),
      ('Zone.current.createTimer(', 'timer'),
    ];
    for (final (line, want) in hits) {
      final matched = [
        for (final pattern in _patterns)
          if (pattern.expression.hasMatch(line)) pattern.name,
      ];
      expect(matched, [want], reason: 'must match: $line');
    }

    const misses = [
      'Future<T> name<T>(',
      'Future<void> f() async',
      'Future.value(1)',
      'Future.microtask(',
      'scheduleMicrotask(',
      'final timeout = d;',
      'timeout: d',
    ];
    for (final line in misses) {
      final matched = [
        for (final pattern in _patterns)
          if (pattern.expression.hasMatch(line)) pattern.name,
      ];
      expect(matched, isEmpty, reason: 'must not match: $line');
    }
  });

  test('a timer lives only where tool/timer_sites.tsv says, and never in '
      'from_N/', () {
    final rows = _rows();
    final hits = _scan();

    final found = <(String, String), List<_Hit>>{};
    final problems = <String>[];

    for (final hit in hits) {
      if (_isOldLayout(hit.path)) {
        problems.add(
          'refused in from_N/: ${hit.path}:${hit.line}: '
          '${hit.pattern}: ${hit.text}',
        );
        continue;
      }
      found.putIfAbsent((hit.path, hit.pattern), () => []).add(hit);
    }

    final byKey = {for (final row in rows) (row.path, row.pattern): row};

    for (final entry in found.entries) {
      final pattern = entry.key.$2;
      final row = byKey[entry.key];
      if (row == null) {
        for (final hit in entry.value) {
          problems.add('${hit.path}:${hit.line}: ${hit.pattern}: ${hit.text}');
        }
        continue;
      }
      final total = entry.value.fold<int>(0, (sum, hit) => sum + hit.count);
      if (row.count == total) continue;
      problems.add(
        '${row.path}: $pattern: the table says ${row.count}, found $total:',
      );
      for (final hit in entry.value) {
        problems.add('  ${hit.path}:${hit.line}: ${hit.text}');
      }
    }

    for (final row in rows) {
      if (!found.containsKey((row.path, row.pattern))) {
        problems.add(
          '${row.path}: ${row.pattern}: the row matched nothing (remove it)',
        );
      }
    }

    expect(
      problems,
      isEmpty,
      reason:
          '${problems.length} timer site problem(s):\n${problems.join('\n')}',
    );
  });
}
