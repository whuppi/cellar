// Every test is bounded by `t(N)`, and the bounds agree with the row guard:
//
//   - no file builds a `Timeout` (a factor, a duration or `Timeout.none`)
//     outside the harness file, so `t` is the only door;
//   - no `ignore-timeouts` marker; no tag or preset in dart_test.yaml states a
//     timeout; the Makefile has one `--timeout` and `CI` chooses none;
//   - the default bound in dart_test.yaml and `defaultSeconds` are one number;
//   - `longestSeconds` is at most the `inner_limit_seconds` of each test check in
//     tool/support.yaml, and `suite_load_timeout` fits in `inner_limit_seconds` times
//     the smallest `slowdown` of a runner, since a suite load is not multiplied.
//
// io-exempt: reads test sources, tool/support.yaml and dart_test.yaml from disk.

@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

const _harness = 'test/harness/timeouts.dart';

/// This file names the patterns it looks for, so it is not scanned.
const _self = 'test/guards/test_bounds_test.dart';

/// The checks of tool/support.yaml that run tests, each with an inner limit.
const _testChecks = [
  'test-unit',
  'test-web',
  'test-example',
  'verify-example',
  'test-device',
];

final _timeoutCall = RegExp(r'\bTimeout(\.factor|\.none)?\(|\bTimeout\.none\b');

/// The files under [dir] whose path, with `/` separators, [want] accepts.
Iterable<String> _files(String dir, bool Function(String path) want) sync* {
  for (final entity in Directory(dir).listSync(recursive: true)) {
    // One separator on every platform: Windows lists with `\`.
    final path = entity.path.replaceAll(r'\', '/');
    if (entity is File && want(path)) yield path;
  }
}

bool _isSource(String path) =>
    path.endsWith('.dart') ||
    path.endsWith('.sh') ||
    path.endsWith('.yaml') ||
    path.endsWith('Makefile');

/// The lines under the top-level key [header], up to the next top-level key.
List<String> _block(List<String> lines, String header) {
  final start = lines.indexOf(header);
  if (start < 0) return const [];
  final block = <String>[];
  for (final line in lines.skip(start + 1)) {
    if (line.isNotEmpty && !line.startsWith(' ') && !line.startsWith('#')) {
      break;
    }
    block.add(line);
  }
  return block;
}

/// The seconds of a duration as dart_test.yaml writes it: `N` then `s` or `m`.
int _seconds(String value) {
  final match = RegExp(r'^(\d+)([sm])$').firstMatch(value);
  if (match == null) throw FormatException('not a duration: $value');
  final n = int.parse(match.group(1)!);
  return match.group(2) == 'm' ? n * 60 : n;
}

void main() {
  test('only t(N) makes a Timeout, never a Duration or Timeout.none', () {
    final found = <String>[];
    for (final path in _files('test', _isSource)) {
      if (path == _harness || path == _self) continue;
      for (final (index, line) in File(path).readAsLinesSync().indexed) {
        if (_timeoutCall.hasMatch(line)) found.add('$path:${index + 1}');
      }
    }
    expect(
      found,
      isEmpty,
      reason:
          'use t(N) from $_harness: a Timeout of its own does not scale '
          'with the row\'s SLOW',
    );
  });

  test('no marker ignores a bound, and dart_test.yaml states one bound', () {
    final sources = [
      ..._files('test', _isSource),
      ..._files('tool', _isSource),
      ..._files('lib', _isSource),
      ..._files('example', _isSource),
      'Makefile',
      'dart_test.yaml',
    ];
    final found = [
      for (final path in sources)
        if (path != _self &&
            File(path).readAsStringSync().contains('ignore-timeouts'))
          path,
    ];
    expect(
      found,
      isEmpty,
      reason: 'a bound is t(N); no ignore-timeouts marker',
    );

    final lines = File('dart_test.yaml').readAsLinesSync();
    expect(
      lines.where((line) => RegExp(r'^\s+timeout:').hasMatch(line)),
      isEmpty,
      reason: 'a tag or a preset states a timeout',
    );
    expect(lines.where((line) => line.startsWith('timeout:')), hasLength(1));
  });

  test('the Makefile has one --timeout, and CI chooses none', () {
    final lines = File('Makefile').readAsLinesSync();
    expect(lines.where((line) => line.contains('--timeout')), hasLength(1));
    expect(
      lines.where(
        (line) => line.contains('TIMEOUT') && line.contains(r'$(if $(CI)'),
      ),
      isEmpty,
    );
  });

  test('the default bound is one number in two files', () {
    expect(
      File('dart_test.yaml').readAsLinesSync(),
      contains('timeout: 0.1666x'),
    );
    expect(
      File(_harness).readAsLinesSync(),
      contains('const int defaultSeconds = 5;'),
    );
  });

  test('longestSeconds bounds every test check, and the suite load fits', () {
    final longest = RegExp(r'const int longestSeconds = (\d+);')
        .firstMatch(File(_harness).readAsStringSync());
    expect(longest, isNotNull, reason: '$_harness holds longestSeconds');
    final longestSeconds = int.parse(longest!.group(1)!);

    final support = File('tool/support.yaml').readAsLinesSync();

    final limits = <int>[];
    for (final line in _block(support, 'checks:')) {
      final name = RegExp(r'^  ([a-z][a-z0-9-]*):').firstMatch(line)?.group(1);
      if (name == null || !_testChecks.contains(name)) continue;
      final limit = RegExp(r'inner_limit_seconds: (\d+)').firstMatch(line);
      expect(
        limit,
        isNotNull,
        reason:
            'tool/support.yaml: $name runs tests and states no inner_limit_seconds',
      );
      final value = int.parse(limit!.group(1)!);
      expect(
        value,
        greaterThanOrEqualTo(longestSeconds),
        reason:
            '$name: inner_limit_seconds $value is under longestSeconds '
            '$longestSeconds',
      );
      limits.add(value);
    }
    expect(limits, isNotEmpty, reason: 'no test check in tool/support.yaml');

    final slows = <int>[];
    for (final line in _block(support, 'runners:')) {
      if (!RegExp(r'^  [a-z0-9.-]+:').hasMatch(line)) continue;
      final slow = RegExp(r'slowdown: (\d+)').firstMatch(line);
      expect(slow, isNotNull, reason: 'a runner states no slowdown: $line');
      slows.add(int.parse(slow!.group(1)!));
    }
    expect(slows, isNotEmpty, reason: 'no runner in tool/support.yaml');

    final load = RegExp(
      r'^suite_load_timeout: (\S+)$',
      multiLine: true,
    ).firstMatch(File('dart_test.yaml').readAsStringSync());
    expect(load, isNotNull, reason: 'dart_test.yaml states suite_load_timeout');
    final loadSeconds = _seconds(load!.group(1)!);
    final room =
        limits.reduce((a, b) => a < b ? a : b) *
        slows.reduce((a, b) => a < b ? a : b);
    expect(
      loadSeconds,
      lessThanOrEqualTo(room),
      reason:
          'suite_load_timeout ${loadSeconds}s does not fit in the '
          'smallest inner_limit_seconds times the smallest slowdown ($room s)',
    );
  });
}
