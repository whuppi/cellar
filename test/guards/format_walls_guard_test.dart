// vm-only: reads lib, the format table and the frozen locks with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:cellar/src/core/cellar_version.dart' show compareCellarVersions;
import 'package:test/test.dart';

import '../fixtures/stores/indexed_db/format_1/at_1.0.0/sha256.dart';
import 'format_wall_baseline.dart';
import 'formats_table.dart';

/// Format walls 2, 3, 4, 6, 7, 11 and 16 of the format architecture.
///
/// - Wall 2 (words derived): every string constant in a from_N/*_names.dart
///   appears as a literal nowhere in lib/ outside the from_N/ folders,
///   unless its format row lists the word as still current in
///   tool/formats.yaml.
/// - Wall 3 (current names once): every IndexedDB store name and objects-row
///   field name is a literal only in its layout/ and codec files.
/// - Wall 4 (reader imports): a file under a from_N/ folder imports only its
///   row's allowed_imports (dart:* means any dart: library) or its own
///   folder.
/// - Wall 6 (frozen hash): every file under a from_N/ folder matches
///   tool/frozen.lock, or has a row with its current hash and reason in
///   tool/frozen_changes.tsv.
/// - Wall 7 (append-only): every line of test/fixtures/stores/lock.sha256
///   and tool/frozen.lock present at [formatWallBaseline] is still present
///   and equal.
/// - Wall 11 (steps create only): a *_schema.dart file holds no put, delete,
///   clear, cursor or deleteObjectStore.
/// - Wall 16 (F11): a format first written after 2.0.0 is read at an earlier
///   release than it is written; rows first written at or before 2.0.0 are
///   the baseline and carry no new-law check.

final _fromFolder = RegExp(r'/from_\d+/');
final _namesFile = RegExp(r'^(.*/from_\d+)/[^/]+_names\.dart$');
final _constString = RegExp(
  r"const\s+String\s+(\w+)\s*=\s*r?'((?:[^'\\]|\\.)*)'\s*;",
);

List<String> _dartFilesUnder(String folder) =>
    Directory(folder)
        .listSync(recursive: true)
        .whereType<File>()
        .map((f) => f.path.replaceAll(r'\', '/'))
        .where((p) => p.endsWith('.dart'))
        .toList()
      ..sort();

int _lineAt(String source, int offset) =>
    '\n'.allMatches(source.substring(0, offset)).length + 1;

final class _StringPiece {
  const _StringPiece(this.value, this.offset);
  final String value;
  final int offset;
}

final class _StringCollector extends RecursiveAstVisitor<void> {
  final List<_StringPiece> strings = [];

  @override
  void visitSimpleStringLiteral(SimpleStringLiteral node) {
    final value = node.stringValue;
    if (value != null) strings.add(_StringPiece(value, node.offset));
    super.visitSimpleStringLiteral(node);
  }
}

List<_StringPiece> _stringPieces(String source) {
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  final collector = _StringCollector();
  unit.accept(collector);
  return collector.strings;
}

/// The string values declared in [source] by `const String name = '...';`.
Map<String, String> _constStrings(String source) => {
  for (final match in _constString.allMatches(source))
    match.group(1)!: match.group(2)!,
};

/// The literal hits of [value] in [source], one `path:line` per hit.
List<String> literalHits(String value, String path, String source) {
  final hits = <String>[];
  for (final piece in _stringPieces(source)) {
    if (piece.value == value) {
      hits.add('$path:${_lineAt(source, piece.offset)}: "$value"');
    }
  }
  return hits;
}

/// Every wall-2 hit in lib/: a literal value from a from_N names file that
/// is not listed still_current, found outside the from_N/ folders.
List<String> wall2Hits() {
  final table = loadFormatsTable();
  final hits = <String>[];
  for (final path in _dartFilesUnder('lib')) {
    final match = _namesFile.firstMatch(path);
    if (match == null) continue;
    final folder = match.group(1)!;
    final row = table.formats.firstWhere(
      (row) => row.reader != null && folder == row.reader,
      orElse: () => throw StateError('$path has no format row'),
    );
    final declared = _constStrings(File(path).readAsStringSync());
    final exempt = row.stillCurrent.toSet();
    for (final entry in declared.entries) {
      if (exempt.contains(entry.value)) continue;
      for (final other in _dartFilesUnder('lib')) {
        if (_fromFolder.hasMatch(other)) continue;
        hits.addAll(
          literalHits(entry.value, other, File(other).readAsStringSync()),
        );
      }
    }
  }
  return hits;
}

/// Wall 3: a current store name appears as a literal only under its owner's
/// layout/ folder; an objects-row field name appears as a literal only in
/// layout/ and the record codecs.
List<String> wall3Hits() {
  const ownerRoot = 'lib/src/backends/indexed_db/';
  const namesPath = '${ownerRoot}layout/indexed_db_names.dart';
  const recordPath = '${ownerRoot}layout/indexed_db_record.dart';
  final names = _constStrings(File(namesPath).readAsStringSync());
  final fields = {
    for (final piece in _stringPieces(File(recordPath).readAsStringSync()))
      if (RegExp(r'^[A-Za-z][A-Za-z0-9]*$').hasMatch(piece.value)) piece.value,
  };
  final hits = <String>[];
  for (final path in _dartFilesUnder(ownerRoot)) {
    if (path.startsWith('${ownerRoot}layout/')) continue;
    if (_fromFolder.hasMatch(path)) continue;
    final source = File(path).readAsStringSync();
    for (final value in names.values) {
      hits.addAll(literalHits(value, path, source));
    }
    for (final value in fields) {
      hits.addAll(literalHits(value, path, source));
    }
  }
  return hits;
}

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

String? _resolveImport(String from, String uri) {
  if (uri.startsWith('package:cellar/')) {
    return 'lib/${uri.substring('package:cellar/'.length)}';
  }
  if (uri.contains(':')) return null;
  final dir = from.substring(0, from.lastIndexOf('/'));
  return _normalize('$dir/$uri');
}

/// The violation of one directive [uri] in [path] under [row], or null.
String? readerImportViolation(FormatRow row, String path, String uri) {
  if (row.allowedImports.contains('dart:*') && uri.startsWith('dart:')) {
    return null;
  }
  if (row.allowedImports.contains(uri)) return null;
  if (uri.startsWith('dart:') && row.allowedImports.contains(uri)) return null;
  final resolved = _resolveImport(path, uri);
  if (resolved != null) {
    final reader = row.reader!;
    if (resolved == reader || resolved.startsWith('$reader/')) return null;
    if (row.allowedImports.contains(resolved)) return null;
  }
  return '$path: import "$uri" is not in ${row.owner}/${row.number} '
      'allowed_imports';
}

/// Wall 4 hits: every import/export/part directive under a from_N/ folder
/// against its row's allowed imports and its own folder.
List<String> wall4Hits() {
  final table = loadFormatsTable();
  final directive = RegExp(
    r'''^\s*(?:import|export|part)\s+['"]([^'"]+)['"]''',
  );
  final hits = <String>[];
  for (final row in table.formats) {
    final reader = row.reader;
    if (reader == null || !_fromFolder.hasMatch(reader)) continue;
    for (final path in _dartFilesUnder(reader)) {
      final lines = File(path).readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final match = directive.firstMatch(lines[i]);
        if (match == null) continue;
        final violation = readerImportViolation(row, path, match.group(1)!);
        if (violation != null) hits.add('${i + 1}: $violation');
      }
    }
  }
  return hits;
}

/// The frozen files under lib/: every file in a from_N/ folder.
Map<String, String> currentFrozen() {
  final out = <String, String>{};
  for (final path in _dartFilesUnder('lib')) {
    if (!_fromFolder.hasMatch(path)) continue;
    out[path] = sha256Hex(File(path).readAsBytesSync());
  }
  return out;
}

Map<String, String> parseLock(String content) {
  final out = <String, String>{};
  for (final raw in content.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final parts = line.split(RegExp(r'\s+'));
    if (parts.length != 2) fail('bad lock line: $raw');
    out[parts[1]] = parts[0];
  }
  return out;
}

Map<String, ({String sha, String reason})> parseFrozenChanges(String content) {
  final out = <String, ({String sha, String reason})>{};
  for (final raw in content.split('\n')) {
    final line = raw.trimRight();
    if (line.trim().isEmpty || line.trimLeft().startsWith('#')) continue;
    final parts = line.split('\t');
    if (parts.length != 3) {
      fail('frozen_changes.tsv row must be path<TAB>sha256<TAB>reason: $raw');
    }
    out[parts[0]] = (sha: parts[1], reason: parts[2].trim());
  }
  return out;
}

List<String> frozenProblems(
  Map<String, String> lock,
  Map<String, ({String sha, String reason})> changes,
  Map<String, String> current,
) {
  final out = <String>[];
  for (final entry in current.entries) {
    final expected = lock[entry.key];
    if (expected == null) {
      out.add('unlocked frozen file: ${entry.key}');
      continue;
    }
    if (entry.value == expected) continue;
    final change = changes[entry.key];
    if (change == null || change.reason.isEmpty) {
      out.add(
        'changed frozen file without a reason row: ${entry.key} '
        '($expected -> ${entry.value})',
      );
    } else if (change.sha != entry.value) {
      out.add(
        'changed frozen file: ${entry.key} is ${entry.value}, '
        'frozen_changes.tsv says ${change.sha}',
      );
    }
  }
  for (final path in lock.keys) {
    if (!current.containsKey(path)) out.add('missing frozen file: $path');
  }
  for (final path in changes.keys) {
    if (!lock.containsKey(path)) {
      out.add('frozen_changes.tsv names an unlocked file: $path');
    }
  }
  return out;
}

List<String> appendOnlyProblems(
  Map<String, String> oldLines,
  Map<String, String> newLines,
) {
  final out = <String>[];
  for (final entry in oldLines.entries) {
    final now = newLines[entry.key];
    if (now == null) {
      out.add('removed: ${entry.key}');
    } else if (now != entry.value) {
      out.add('changed: ${entry.key} (${entry.value} -> $now)');
    }
  }
  return out;
}

/// Wall 11: mutation words in a schema source.
List<String> schemaMutationWords(String source) {
  final words = <String>{};
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  unit.accept(
    _IdentifierCollector((name) {
      if (name == 'put' ||
          name == 'delete' ||
          name == 'clear' ||
          name == 'cursor' ||
          name == 'deleteObjectStore' ||
          name == 'openCursor' ||
          name.contains('Cursor')) {
        words.add(name);
      }
    }),
  );
  return words.toList()..sort();
}

final class _IdentifierCollector extends RecursiveAstVisitor<void> {
  _IdentifierCollector(this.onName);
  final void Function(String name) onName;

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    onName(node.name);
    super.visitSimpleIdentifier(node);
  }
}

List<String> wall11Hits() {
  final hits = <String>[];
  final schemas = _dartFilesUnder('lib')
      .where((path) => path.endsWith('_schema.dart'))
      .toList();
  expect(schemas, isNotEmpty);
  for (final path in schemas) {
    final words = schemaMutationWords(File(path).readAsStringSync());
    for (final word in words) {
      hits.add('$path: $word');
    }
  }
  return hits;
}

/// The F11 cutoff: formats first written at or before 2.0.0 shipped before
/// the read-before-write law and are the baseline; a format first written
/// after 2.0.0 must be read at an earlier release than it is written.
const String f11Cutoff = '2.0.0';

List<String> f11Violations(List<FormatRow> rows) {
  final out = <String>[];
  for (final row in rows) {
    final writes = compareCellarVersions(row.writesSince, f11Cutoff);
    if (writes == null) {
      out.add(
        '${row.owner}/${row.number}: unreadable writes_since '
        '"${row.writesSince}"',
      );
      continue;
    }
    // Baseline rows were first written at or before the cutoff.
    if (writes <= 0) continue;
    final readBeforeWrite = compareCellarVersions(
      row.readsSince,
      row.writesSince,
    );
    if (readBeforeWrite == null || readBeforeWrite >= 0) {
      out.add(
        '${row.owner}/${row.number}: reads_since ${row.readsSince} is not '
        'earlier than writes_since ${row.writesSince}',
      );
    }
  }
  return out;
}

String _gitShow(String revision, String path) {
  if (revision == formatWallBaseline) {
    final content = baselineFile(path);
    if (content == null) {
      throw StateError('cannot read $path at $revision');
    }
    return content;
  }
  final result = Process.runSync('git', ['show', '$revision:$path']);
  if (result.exitCode != 0) {
    throw StateError('cannot read $path at $revision: ${result.stderr}');
  }
  return result.stdout as String;
}

void main() {
  test('wall 2: every from_N names literal appears nowhere in current lib/ '
      'unless its row lists it still current', () {
    final hits = wall2Hits();
    expect(
      hits,
      isEmpty,
      reason:
          'current code must spell an old layout\'s word with its constant or '
          'list the word still_current in tool/formats.yaml:\n'
          '${hits.join('\n')}',
    );
    expect(
      literalHits(
        '__manifest',
        'lib/src/sample.dart',
        "final x = '__manifest';",
      ),
      ['lib/src/sample.dart:1: "__manifest"'],
      reason: 'the scan finds a literal outside from_N/',
    );
  });

  test('wall 3: current IndexedDB store and row field names appear as '
      'literals only in layout/ and the codecs', () {
    final hits = wall3Hits();
    expect(
      hits,
      isEmpty,
      reason:
          'use the constants in layout/indexed_db_names.dart, or the record '
          'codec, instead of a second literal:\n${hits.join('\n')}',
    );
  });

  test('wall 4: a file under from_N/ imports only its row\'s allowed list or '
      'its own folder', () {
    final hits = wall4Hits();
    expect(
      hits,
      isEmpty,
      reason:
          'add the import to the row\'s allowed_imports in tool/formats.yaml '
          'or keep the helper in the reader folder:\n${hits.join('\n')}',
    );
    final table = loadFormatsTable();
    final row = table.formats.firstWhere(
      (r) => r.owner == 'indexed_db' && r.number == 1,
    );
    expect(
      readerImportViolation(
        row,
        'lib/src/backends/indexed_db/format/from_1/x.dart',
        'package:cellar/src/cellar/bucket_state.dart',
      ),
      isNotNull,
      reason: 'sample: an import outside the row is reported',
    );
  });

  test('wall 6: every from_N file matches tool/frozen.lock, or has a change '
      'row with its current hash and a reason', () {
    final lock = parseLock(File('tool/frozen.lock').readAsStringSync());
    final changes = parseFrozenChanges(
      File('tool/frozen_changes.tsv').readAsStringSync(),
    );
    final current = currentFrozen();
    final problems = frozenProblems(lock, changes, current);
    expect(problems, isEmpty, reason: problems.join('\n'));
    expect(current, isNotEmpty);

    const path = 'lib/src/backends/indexed_db/format/from_1/x.dart';
    final sampleLock = {path: 'aaa'};
    expect(
      frozenProblems(sampleLock, {}, {path: 'bbb'}),
      isNotEmpty,
      reason: 'sample: a differing hash without a row fails',
    );
    expect(
      frozenProblems(
        sampleLock,
        {path: (sha: 'bbb', reason: 'a fixed bug')},
        {path: 'bbb'},
      ),
      isEmpty,
      reason: 'sample: a differing hash with a clear reason row passes',
    );
  });

  test('wall 7: the fixture lock and tool/frozen.lock only grow against the '
      'baseline until 2.0.0 is tagged', () {
    final fixtureOld = parseLock(
      _gitShow(formatWallBaseline, 'test/fixtures/stores/lock.sha256'),
    );
    final fixtureNew = parseLock(
      File('test/fixtures/stores/lock.sha256').readAsStringSync(),
    );
    expect(
      appendOnlyProblems(fixtureOld, fixtureNew),
      isEmpty,
      reason: 'test/fixtures/stores/lock.sha256 changed an old line',
    );

    // tool/frozen.lock did not exist at the baseline; its old set is empty.
    final frozenOldText = baselineFile('tool/frozen.lock');
    final frozenOld = frozenOldText == null
        ? const <String, String>{}
        : parseLock(frozenOldText);
    final frozenNew = parseLock(File('tool/frozen.lock').readAsStringSync());
    expect(
      appendOnlyProblems(frozenOld, frozenNew),
      isEmpty,
      reason: 'tool/frozen.lock changed an old line',
    );

    expect(appendOnlyProblems({'a': '1'}, {'a': '2'}), [
      'changed: a (1 -> 2)',
    ], reason: 'sample: a changed lock line is reported');
    expect(appendOnlyProblems({'a': '1'}, {'a': '1', 'b': '2'}), isEmpty);
  });

  test('wall 8: fixture birth is a make target run after publishing, not a '
      'unit test', () {
    final makefile = File('Makefile').readAsStringSync();
    expect(makefile, contains('verify-fixture-birth:'));
    expect(File('tool/fixture_birth.sh').existsSync(), isTrue);
    final updating = File('docs/UPDATING.md').readAsStringSync();
    expect(updating, contains('make verify-fixture-birth'));
    expect(updating, contains('seven days'));
  });

  test('wall 11: a schema step creates stores only, with no put, delete, '
      'clear, cursor or deleteObjectStore', () {
    final hits = wall11Hits();
    expect(hits, isEmpty, reason: hits.join('\n'));
    expect(
      schemaMutationWords('void f(db) { db.transaction(["x"]); x.put(1, 2); }'),
      ['put'],
      reason: 'sample: a schema write is reported',
    );
    expect(schemaMutationWords('void f(db) { db.deleteObjectStore("x"); }'), [
      'deleteObjectStore',
    ], reason: 'sample: a store delete is reported');
    expect(
      schemaMutationWords('void f(db) { db.createObjectStore("x"); }'),
      isEmpty,
      reason: 'sample: a store create is allowed',
    );
  });

  test('wall 16: a format first written after 2.0.0 is read at an earlier '
      'release than it is written', () {
    final table = loadFormatsTable();
    final violations = f11Violations(table.formats);
    expect(violations, isEmpty, reason: violations.join('\n'));

    FormatRow row({required String reads, required String writes}) => FormatRow(
      owner: 'sample',
      number: 1,
      mark: 'none',
      reason: 'sample',
      readsSince: reads,
      writesSince: writes,
      reader: null,
      fixtures: const [],
      allowedImports: const [],
      stillCurrent: const [],
    );
    expect(
      f11Violations([row(reads: '2.0.1', writes: '2.0.1')]),
      isNotEmpty,
      reason: 'sample: a new layout must be read one release before written',
    );
    expect(
      f11Violations([row(reads: '2.0.0', writes: '2.0.1')]),
      isEmpty,
      reason: 'sample: read one release earlier passes',
    );
    expect(
      f11Violations([row(reads: '2.0.0', writes: '2.0.0')]),
      isEmpty,
      reason: 'sample: rows first written at or before 2.0.0 are baseline',
    );
    expect(
      f11Violations([row(reads: '2.0.0-dev.5', writes: '2.0.0-dev.5')]),
      isEmpty,
      reason: 'sample: a prerelease before 2.0.0 is baseline',
    );
    // The downgrade law against the previous release is the existing
    // tool test in `make test-tools`; its package pins that release.
    expect(File('tool/downgrade_100_test.sh').existsSync(), isTrue);
    expect(
      File('test/downgrade_100/pubspec.yaml').readAsStringSync(),
      contains('cellar: 1.0.0'),
      reason: 'the downgrade law pins the previous release from pub.dev',
    );
  });
}
