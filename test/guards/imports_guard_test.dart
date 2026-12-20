// vm-only: reads lib and resolves its import paths with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import 'formats_table.dart';

/// G2 and wall 5: imports point one way.
///
/// A reader (a file under a `from_N/` folder) may import the main path; the
/// main path reaches a reader only through its owner's ladder. The format
/// table names each owner's one doorway: a file outside every `from_N/`
/// folder may import a reader only when it is that owner's listed ladder.
final _fromLayoutFolder = RegExp(r'/from_\d+/');

final _import = RegExp(r'''^\s*import\s+['"]([^'"]+)['"]''');

String _normalize(String path) {
  final out = <String>[];
  for (final part in path.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (out.isNotEmpty) out.removeLast();
    } else {
      out.add(part);
    }
  }
  return out.join('/');
}

String? _target(String from, String uri) {
  if (uri.startsWith('package:cellar/')) {
    return 'lib/${uri.substring('package:cellar/'.length)}';
  }
  if (uri.contains(':')) return null;
  final dir = from.substring(0, from.lastIndexOf('/'));
  return _normalize('$dir/$uri');
}

/// The format table's owner whose reader folder holds [target].
FormatOwner? _ownerOfReaderPath(FormatsTable table, String target) {
  for (final row in table.formats) {
    final reader = row.reader;
    if (reader == null) continue;
    if (target == reader || target.startsWith('$reader/')) {
      return table.ownerOf(row.owner);
    }
  }
  return null;
}

/// The violation of one import [target] from [path], or null when the import
/// is allowed: a file under a `from_N/` folder may import anything; a file
/// outside imports a reader only when it is that owner's listed ladder.
String? importViolation(FormatsTable table, String path, String target) {
  if (_fromLayoutFolder.hasMatch(path)) return null;
  if (!_fromLayoutFolder.hasMatch(target)) return null;
  final owner = _ownerOfReaderPath(table, target);
  if (owner == null) {
    return '$path -> $target (no row names this reader)';
  }
  if (owner.ladder == path) return null;
  return '$path -> $target '
      '(only ${owner.ladder ?? 'a listed ladder'} may import ${owner.name} '
      'readers)';
}

/// Checks every import under `lib/` outside the `from_N/` folders against
/// the table's doorway; returns the violations as `path:line: import`.
List<String> mainPathImportViolations(FormatsTable table) {
  final violations = <String>[];
  for (final entity in Directory('lib').listSync(recursive: true)) {
    final path = entity.path.replaceAll(r'\', '/');
    if (entity is! File || !path.endsWith('.dart')) continue;
    if (_fromLayoutFolder.hasMatch(path)) continue;
    final lines = entity.readAsLinesSync();
    for (var i = 0; i < lines.length; i++) {
      final match = _import.firstMatch(lines[i]);
      if (match == null) continue;
      final target = _target(path, match.group(1)!);
      if (target == null) continue;
      final violation = importViolation(table, path, target);
      if (violation != null) {
        violations.add('$path:${i + 1}: ${lines[i].trim()} — $violation');
      }
    }
  }
  return violations;
}

void main() {
  test('wall 5: the main path imports a reader only through its owner\'s '
      'listed ladder; a reader may import the main path', () {
    final table = loadFormatsTable();
    for (final owner in table.owners) {
      final rows = table.rowsOf(owner.name);
      final hasReader = rows.any((row) => row.reader != null);
      final fromReader = rows.any(
        (row) => row.reader != null && _fromLayoutFolder.hasMatch(row.reader!),
      );
      if (!fromReader) continue;
      expect(hasReader, isTrue, reason: '${owner.name} lists a reader');
      expect(
        owner.ladder,
        isNotNull,
        reason:
            '${owner.name} owns a from_N reader, so its ladder doorway must '
            'be named in tool/formats.yaml',
      );
      expect(
        File(owner.ladder!).existsSync(),
        isTrue,
        reason: '${owner.ladder} is listed as ${owner.name}\'s ladder',
      );
    }
    final violations = mainPathImportViolations(table);
    expect(
      violations,
      isEmpty,
      reason:
          'the main path may reach a reader only through its ladder:\n'
          '${violations.join('\n')}',
    );
  });

  test('wall 5 sample: an import from outside the ladder is reported', () {
    final table = loadFormatsTable();
    final reader =
        'lib/src/backends/indexed_db/format/from_1/indexed_db_from_1_reader.dart';
    final ladder = 'lib/src/backends/indexed_db/format/indexed_db_ladder.dart';
    expect(importViolation(table, ladder, reader), isNull);
    expect(
      importViolation(
        table,
        'lib/src/backends/indexed_db/indexed_db_store.dart',
        reader,
      ),
      isNotNull,
    );
  });
}
