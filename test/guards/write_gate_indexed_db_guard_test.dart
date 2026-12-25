/// The IndexedDB write gate: the browser's three changes (a `readwrite`
/// transaction, a database delete and a versioned open) are made only by the
/// primitives of `store/idb_requests.dart`, which take a `MayChange`, and a
/// `MayChange` is made only by `store/idb_connection.dart`.
library;

import 'dart:io';

import 'package:test/test.dart';

const _root = 'lib/src/backends/indexed_db';

final _readwrite = RegExp(r"'readwrite'");
final _delete = RegExp(r'deleteDatabase\(');
final _versionedOpen = RegExp(r'indexedDb\.open\([^)]*,');
final _tokenMaker = RegExp(r'MayChange\._\(');
final _testMaker = RegExp(r'\bmayChangeOverForTests\(');

/// The sources under [_root], as (path, text).
Iterable<(String, String)> _sources() sync* {
  for (final entity in Directory(_root).listSync(recursive: true)) {
    if (entity is File && entity.path.endsWith('.dart')) {
      yield (entity.path, entity.readAsStringSync());
    }
  }
}

/// The lines of [text] that match [pattern], as `path:line`.
Iterable<String> _hits(String path, String text, RegExp pattern) sync* {
  final lines = text.split('\n');
  for (var i = 0; i < lines.length; i++) {
    if (pattern.hasMatch(lines[i])) yield '$path:${i + 1}';
  }
}

bool _isPrimitives(String path) => path.endsWith('store/idb_requests.dart');

bool _isConnection(String path) => path.endsWith('store/idb_connection.dart');

void main() {
  test('a readwrite transaction, a delete and a versioned open are made in '
      'idb_requests.dart only', () {
    final problems = <String>[];
    for (final (path, text) in _sources()) {
      if (_isPrimitives(path)) continue;
      problems.addAll(_hits(path, text, _readwrite));
      problems.addAll(_hits(path, text, _delete));
      problems.addAll(_hits(path, text, _versionedOpen));
    }
    expect(
      problems,
      isEmpty,
      reason: 'a raw change outside the gated primitives',
    );
  });

  test('a MayChange is made by idb_connection.dart only', () {
    final problems = <String>[
      for (final (path, text) in _sources())
        if (!_isConnection(path)) ..._hits(path, text, _tokenMaker),
    ];
    expect(problems, isEmpty, reason: 'a token made outside the connection');
  });

  test('the test-only token maker is called by no library file but the '
      'connection', () {
    final problems = <String>[];
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      if (entity.path.endsWith('store/idb_connection.dart')) continue;
      problems.addAll(
        _hits(entity.path, entity.readAsStringSync(), _testMaker),
      );
    }
    expect(problems, isEmpty, reason: 'a library file makes a token for tests');
  });
}
