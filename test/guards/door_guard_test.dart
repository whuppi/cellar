/// The doors are the only way cellar changes a store. Two checks hold that in
/// the source, by a reading of every file: a raw IndexedDB store write sits
/// only in `_WriteTx`, and the bare file-system port type appears only on the
/// lines the backend's construction and the read-only format helpers need.
library;

import 'dart:io';

import 'package:test/test.dart';

/// Every non-comment line of the Dart files under [folder], with its path and
/// line number. Comment lines (`//`, `///`) are left out.
Iterable<(String, int, String)> _codeLines(String folder) sync* {
  final root = Directory(folder);
  final files = [
    for (final entity in root.listSync(recursive: true))
      if (entity is File && entity.path.endsWith('.dart')) entity.path,
  ]..sort();
  for (final path in files) {
    final lines = File(path).readAsLinesSync();
    for (var i = 0; i < lines.length; i++) {
      final text = lines[i].trimLeft();
      if (text.startsWith('//')) continue;
      yield (path, i + 1, lines[i]);
    }
  }
}

/// The line numbers (1-based) that lie inside the class [name] of [path],
/// from its declaration to its closing brace, counting braces.
Set<int> _classLines(String path, String name) {
  final lines = File(path).readAsLinesSync();
  final start = lines.indexWhere((line) => line.startsWith('class $name '));
  expect(start, isNot(-1), reason: 'no class $name in $path');
  final inside = <int>{};
  var depth = 0;
  var opened = false;
  for (var i = start; i < lines.length; i++) {
    inside.add(i + 1);
    for (final ch in lines[i].split('')) {
      if (ch == '{') {
        depth++;
        opened = true;
      } else if (ch == '}') {
        depth--;
      }
    }
    if (opened && depth == 0) break;
  }
  return inside;
}

/// A raw store write: a `put`, `delete` or `clear` called on an object store
/// handle, an object store returned by `store(...)` or `objectStore(...)`, or a
/// cursor. The receivers are the names the IndexedDB code gives its handles.
final _rawStoreWrite = RegExp(
  r'(?:\b(?:objects|reserved|parts|store|objectStore|space|cursor|c)'
  r'|\.(?:store|objectStore)\([^()]*\))\s*\.\s*(?:put|delete|clear)\('
  r'|\b(?:cursor|c)\.delete\(',
);

/// The bare file-system port type, as a whole word, and the selector that hands
/// out a bare port.
final _bareFileSystemOs = RegExp(r'\bFileSystemOs\b|\bcurrentFileSystemOs\(');

void main() {
  group('the IndexedDB door', () {
    test('a raw store write sits only inside _WriteTx', () {
      const web = 'lib/src/backends/indexed_db/indexed_db_backend_web.dart';
      final inside = _classLines(web, '_WriteTx');
      final rawInside = <String>[];
      final outside = <String>[];
      for (final (path, line, text) in _codeLines(
        'lib/src/backends/indexed_db',
      )) {
        if (!_rawStoreWrite.hasMatch(text)) continue;
        if (path == web && inside.contains(line)) {
          rawInside.add('$path:$line');
        } else {
          outside.add('$path:$line: ${text.trim()}');
        }
      }
      // The check reads real writes: _WriteTx holds the raw calls.
      expect(rawInside, isNotEmpty, reason: 'the pattern finds no raw write');
      expect(
        outside,
        isEmpty,
        reason: 'raw store writes outside _WriteTx:\n${outside.join('\n')}',
      );
    });
  });

  group('the file-system door', () {
    // The bare port type may appear on exactly these trimmed lines: the
    // backend's constructor and seam parameters, which wrap the port in the
    // door at once, the read-only format helpers' parameter, and the choice of
    // a bucket's folder, which runs before there is a store. Each entry is
    // (file, trimmed line, count of that line in the file).
    const allowed = [
      (
        'lib/src/backends/file_system/store/store_context.dart',
        'required FileSystemOs port,',
        1,
      ),
      (
        'lib/src/backends/file_system/bucket_folder.dart',
        'final os = currentFileSystemOs();',
        1,
      ),
      (
        'lib/src/backends/file_system/file_system_backend_io.dart',
        'FileSystemOs? os,',
        1,
      ),
      (
        'lib/src/backends/file_system/file_system_backend_io.dart',
        'port: os ?? currentFileSystemOs(),',
        1,
      ),
      (
        'lib/src/backends/file_system/file_system_backend_io.dart',
        'port: currentFileSystemOs(),',
        1,
      ),
      (
        'lib/src/backends/file_system/file_system_backend_io.dart',
        'required FileSystemOs port,',
        1,
      ),
      (
        'lib/src/backends/file_system/format/file_system_format.dart',
        'FileSystemOs os,',
        2,
      ),
    ];

    test('the bare port type appears only on the allowed lines', () {
      final found = <String, int>{};
      final stray = <String>[];
      for (final (path, line, text) in _codeLines(
        'lib/src/backends/file_system',
      )) {
        if (path.endsWith('spec_checked_os.dart') || path.contains('/os/')) {
          continue;
        }
        if (!_bareFileSystemOs.hasMatch(text)) continue;
        final trimmed = text.trim();
        final ok = allowed.any(
          (entry) => entry.$1 == path && entry.$2 == trimmed,
        );
        if (ok) {
          final key = '$path|$trimmed';
          found[key] = (found[key] ?? 0) + 1;
        } else {
          stray.add('$path:$line: $trimmed');
        }
      }
      expect(
        stray,
        isEmpty,
        reason:
            'bare FileSystemOs outside the allowed lines:\n'
            '${stray.join('\n')}',
      );
      for (final (file, text, count) in allowed) {
        expect(
          found['$file|$text'],
          count,
          reason:
              'the allowed line "$text" in $file appears a different '
              'number of times',
        );
      }
    });
  });
}
