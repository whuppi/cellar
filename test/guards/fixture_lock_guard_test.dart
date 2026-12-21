// vm-only: reads the fixtures and their lock with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import '../fixtures/stores/indexed_db/format_1/at_1.0.0/sha256.dart';

/// The fixture-set wall (G6's replacement): the fixture set only grows.
///
/// A fixture that existed at the last release is never missing and never
/// changed: every file under `test/fixtures/stores/` is listed with its
/// sha256 in `test/fixtures/stores/lock.sha256`, and a new file is added to
/// that lock in the same change that adds the fixture. Every fixture still
/// opens, reads byte for byte and drains (G3, in the fixture batteries).
const _lockPath = 'test/fixtures/stores/lock.sha256';
const _fixturesRoot = 'test/fixtures/stores';

Map<String, String> _current() {
  final out = <String, String>{};
  for (final entity in Directory(_fixturesRoot).listSync(recursive: true)) {
    if (entity is! File) continue;
    final path = entity.path.replaceAll(r'\', '/');
    if (path == _lockPath) continue;
    final relative = path.substring('$_fixturesRoot/'.length);
    out[relative] = sha256Hex(entity.readAsBytesSync());
  }
  return out;
}

Map<String, String> _locked() {
  final out = <String, String>{};
  for (final raw in File(_lockPath).readAsLinesSync()) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final parts = line.split(RegExp(r'\s+'));
    if (parts.length != 2) fail('bad lock line: $raw');
    out[parts[1]] = parts[0];
  }
  return out;
}

void main() {
  test('the fixture set only grows: every locked fixture is present and '
      'unchanged, and every fixture is locked', () {
    final locked = _locked();
    final current = _current();
    final problems = <String>[];
    for (final entry in locked.entries) {
      final hash = current[entry.key];
      if (hash == null) {
        problems.add('missing: ${entry.key}');
      } else if (hash != entry.value) {
        problems.add('changed: ${entry.key} (${entry.value} -> $hash)');
      }
    }
    for (final path in current.keys) {
      if (!locked.containsKey(path)) {
        problems.add('unlocked new fixture: $path');
      }
    }
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  test('the lock holds every fixture file', () {
    expect(_locked().keys.toSet(), _current().keys.toSet());
  });
}
