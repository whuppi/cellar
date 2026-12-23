// vm-only: reads tool/formats.yaml, the IndexedDB specs and the schema constant with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import 'formats_table.dart';

/// The IndexedDB schema guard. A format major above the first opens at a
/// database version of its own, because an older tab reads the `format` row only
/// when it opens, and the version is what tells it to refuse. The guard checks,
/// over the specs in lib/src/format/specs/indexed_db/ and their rows in
/// tool/formats.yaml (`schema`):
/// 1. each spec's major has a row, and the row names a schema;
/// 2. a major above the first has a schema higher than the major below it;
/// 3. the newest schema is indexedDbSchemaVersion, the version the code opens.
const _specsFolder = 'lib/src/format/specs/indexed_db';
const _schemaFile = 'lib/src/backends/indexed_db/format/indexed_db_schema.dart';

/// The problems of the IndexedDB [rows] against the spec majors [specMajors]
/// and the version the code opens, [schemaVersion].
List<String> indexedDbSchemaProblems({
  required List<FormatRow> rows,
  required Set<int> specMajors,
  required int schemaVersion,
}) {
  final problems = <String>[];
  final schemaOf = {
    for (final row in rows)
      if (row.owner == 'indexed_db') row.number: row.schema,
  };
  final majors = specMajors.toList()..sort();
  int? below;
  for (final major in majors) {
    final schema = schemaOf[major];
    if (schema == null) {
      problems.add(
        'indexed_db format $major has a spec but no row with a schema in '
        'tool/formats.yaml',
      );
      continue;
    }
    if (major > majors.first && below != null && schema <= below) {
      problems.add(
        'indexed_db format $major opens at schema $schema, not above the '
        'schema $below of format ${major - 1}',
      );
    }
    below = schema;
  }
  if (below != null && below != schemaVersion) {
    problems.add(
      'the newest indexed_db schema is $below in tool/formats.yaml, but '
      'indexedDbSchemaVersion is $schemaVersion',
    );
  }
  return problems;
}

Set<int> _specMajorsIn(Directory folder) => {
  for (final entity in folder.listSync())
    if (entity is File)
      ?int.tryParse(
        RegExp(r'format_(\d+)_\d+\.dart$').firstMatch(entity.path)?.group(1) ??
            '',
      ),
};

int _schemaVersionIn(String source) {
  final match = RegExp(r'const int indexedDbSchemaVersion = (\d+);')
      .firstMatch(source);
  if (match == null) {
    throw StateError('$_schemaFile has no indexedDbSchemaVersion');
  }
  return int.parse(match.group(1)!);
}

void main() {
  test('the IndexedDB specs, their rows and the schema agree', () {
    final problems = indexedDbSchemaProblems(
      rows: loadFormatsTable().formats,
      specMajors: _specMajorsIn(Directory(_specsFolder)),
      schemaVersion: _schemaVersionIn(File(_schemaFile).readAsStringSync()),
    );
    expect(problems, isEmpty);
  });

  test('a major that opens at the schema below is refused', () {
    final problems = indexedDbSchemaProblems(
      rows: const [
        FormatRow(
          owner: 'indexed_db',
          number: 1,
          tag: 'v1.0.0',
          mark: '',
          reason: '',
          reader: null,
          fixtures: [],
          allowedImports: [],
          stillCurrent: [],
          schema: 1,
        ),
        FormatRow(
          owner: 'indexed_db',
          number: 2,
          tag: null,
          mark: '',
          reason: '',
          reader: null,
          fixtures: [],
          allowedImports: [],
          stillCurrent: [],
          schema: 1,
        ),
      ],
      specMajors: const {1, 2},
      schemaVersion: 1,
    );
    expect(problems, hasLength(1));
    expect(problems.single, contains('not above the schema 1'));
  });
}
