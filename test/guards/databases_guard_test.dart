// vm-only: reads the sources of lib with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// Firefox 126 leaves `indexedDB.databases()` unanswered while any database
/// delete is blocked. Cellar owns the databases it asks about, so its records
/// are the truth; read one database's version by opening that name.
final _databasesCall = RegExp(r'\bdatabases\s*\(');

/// Whether [line] is code that calls `databases()`. A comment line is not
/// code.
bool callsDatabases(String line) {
  final code = line.trimLeft();
  if (code.startsWith('//')) return false;
  return _databasesCall.hasMatch(code);
}

/// Every line under [root] that calls `databases()`, as `path:line: text`,
/// sorted by path then line.
List<String> databasesSites([String root = 'lib']) {
  final found = <(String, int, String)>[];
  final directory = Directory(root);
  if (directory.existsSync()) {
    for (final entity in directory.listSync(recursive: true)) {
      if (entity is! File) continue;
      final path = entity.path.replaceAll(r'\', '/');
      if (!path.endsWith('.dart')) continue;
      final lines = entity.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (callsDatabases(lines[i])) {
          found.add((path, i + 1, '$path:${i + 1}: ${lines[i].trim()}'));
        }
      }
    }
  }
  found.sort((a, b) {
    final byPath = a.$1.compareTo(b.$1);
    return byPath != 0 ? byPath : a.$2.compareTo(b.$2);
  });
  return [for (final (_, _, line) in found) line];
}

void main() {
  test('the pattern matches a databases call and skips a comment', () {
    expect(
      callsDatabases('final infos = await _indexedDb.databases().toDart;'),
      isTrue,
    );
    expect(
      callsDatabases('  final infos = await indexedDB.databases();'),
      isTrue,
    );
    expect(
      callsDatabases('// indexedDB.databases() hangs on Firefox 126'),
      isFalse,
    );
    expect(callsDatabases('final databases = 1;'), isFalse);
  });

  test('no Dart under lib calls databases()', () {
    final found = databasesSites();
    expect(
      found,
      isEmpty,
      reason:
          'read cellar records or open one database name instead:\n'
          '${found.join('\n')}',
    );
  });

  // Firefox before 126 has no `databases()`, and the suite runs on 111.
  test('a web test lists the databases only where it looked for the call', () {
    const looksFirst = {'test/platform/web/indexed_db_helpers.dart'};
    final users = <String>[];
    for (final entity in Directory('test/platform/web').listSync()) {
      if (entity is! File) continue;
      final path = entity.path.replaceAll(r'\', '/');
      if (!entity.readAsStringSync().contains('databasesNamed(')) continue;
      users.add(path);
    }
    expect(users, looksFirst);
    expect(
      File(looksFirst.single).readAsStringSync(),
      contains('if (listsDatabases) return databasesNamed(name);'),
    );
    expect(
      databasesSites('test/platform/web'),
      isEmpty,
      reason: 'call databasesOf or databaseExists',
    );
  });
}
