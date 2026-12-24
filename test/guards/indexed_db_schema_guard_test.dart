// vm-only: reads tool/formats.yaml, the IndexedDB specs and the schema constant with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import 'formats_table.dart';

/// The IndexedDB schema guard. A format major above the first opens at a
/// schema of its own, because an older tab reads the `format` row only when
/// it opens, and the schema is what tells it to refuse. A schema's database
/// opens at `schema * 1000`. The guard checks, over the specs in
/// lib/src/format/specs/indexed_db/ and their rows in tool/formats.yaml:
/// 1. each spec's major has a row, and the row names a schema;
/// 2. a major above the first has a schema higher than the major below it;
/// 3. the newest schema is indexedDbSchemaVersion, the schema the code opens;
/// 4. each row's stores are the code's list for its schema, a released row
///    keeps the stores it was released with, and each schema holds the stores
///    of the schema below it, so a new store is a new schema.
const _specsFolder = 'lib/src/format/specs/indexed_db';
const _schemaFile = 'lib/src/backends/indexed_db/format/indexed_db_schema.dart';
const _storeNameFiles = [
  'lib/src/backends/indexed_db/format/indexed_db_names.dart',
  'lib/src/backends/indexed_db/format/from_1/indexed_db_from_1_names.dart',
];

/// The stores a released schema holds, frozen: a released row names exactly
/// these.
const _releasedStores = {
  1: ['files'],
};

/// The problems of the IndexedDB [rows] against the spec majors [specMajors],
/// the schema the code opens, [schemaVersion], and the code's store list of
/// each schema, [storesOfSchema].
List<String> indexedDbSchemaProblems({
  required List<FormatRow> rows,
  required Set<int> specMajors,
  required int schemaVersion,
  required Map<int, List<String>> storesOfSchema,
}) {
  final problems = <String>[];
  final indexedRows = [
    for (final row in rows)
      if (row.owner == 'indexed_db') row,
  ];
  final schemaOf = {for (final row in indexedRows) row.number: row.schema};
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
  for (final row in indexedRows) {
    final schema = row.schema;
    if (schema == null) continue;
    final code = storesOfSchema[schema];
    if (code == null) {
      problems.add(
        'indexed_db schema $schema has no store list in $_schemaFile',
      );
      continue;
    }
    if (!_sameNames(row.stores, code)) {
      problems.add(
        'indexed_db format ${row.number} names the stores ${row.stores} in '
        'tool/formats.yaml, but schema $schema holds $code',
      );
    }
    final released = _releasedStores[schema];
    if (row.tags.isNotEmpty &&
        released != null &&
        !_sameNames(row.stores, released)) {
      problems.add(
        'released indexed_db format ${row.number} changed its stores to '
        '${row.stores}; it was released with $released',
      );
    }
  }
  final schemas = storesOfSchema.keys.toList()..sort();
  for (var i = 1; i < schemas.length; i++) {
    final lower = storesOfSchema[schemas[i - 1]]!;
    final upper = storesOfSchema[schemas[i]]!;
    for (final store in lower) {
      if (!upper.contains(store)) {
        problems.add(
          'schema ${schemas[i]} drops the store $store of schema ${schemas[i - 1]}',
        );
      }
    }
  }
  return problems;
}

bool _sameNames(List<String> a, List<String> b) =>
    a.length == b.length && [for (final name in a) name].every(b.contains);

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

/// The store list of each schema, as the code's `indexedDbSchemaStores` names
/// it, with each name resolved to its text in [_storeNameFiles].
Map<int, List<String>> _storesOfSchemaIn(String schemaSource) {
  final names = <String, String>{};
  for (final file in _storeNameFiles) {
    for (final match in RegExp(
      "const String (\\w+) = '([^']*)';",
    ).allMatches(File(file).readAsStringSync())) {
      names[match.group(1)!] = match.group(2)!;
    }
  }
  final block = RegExp(r'indexedDbSchemaStores = \{([\s\S]*?)\n\};')
      .firstMatch(schemaSource);
  if (block == null) {
    throw StateError('$_schemaFile has no indexedDbSchemaStores');
  }
  return {
    for (final entry in RegExp(
      r'(\d+): \[([^\]]*)\]',
    ).allMatches(block.group(1)!))
      int.parse(entry.group(1)!): [
        for (final id in entry.group(2)!.split(',').map((s) => s.trim()))
          if (id.isNotEmpty)
            names[id] ??
                (throw StateError(
                  '$id is not a store name in $_storeNameFiles',
                )),
      ],
  };
}

void main() {
  test('the IndexedDB specs, their rows and the schema agree', () {
    final source = File(_schemaFile).readAsStringSync();
    final problems = indexedDbSchemaProblems(
      rows: loadFormatsTable().formats,
      specMajors: _specMajorsIn(Directory(_specsFolder)),
      schemaVersion: _schemaVersionIn(source),
      storesOfSchema: _storesOfSchemaIn(source),
    );
    expect(problems, isEmpty);
  });

  test('a major that opens at the schema below is refused', () {
    final problems = indexedDbSchemaProblems(
      rows: const [
        FormatRow(
          owner: 'indexed_db',
          number: 1,
          tags: {0: 'v1.0.0'},
          mark: '',
          reason: '',
          reader: null,
          fixtures: [],
          allowedImports: [],
          stillCurrent: [],
          schema: 1,
          stores: ['files'],
        ),
        FormatRow(
          owner: 'indexed_db',
          number: 2,
          tags: {},
          mark: '',
          reason: '',
          reader: null,
          fixtures: [],
          allowedImports: [],
          stillCurrent: [],
          schema: 1,
          stores: ['files'],
        ),
      ],
      specMajors: const {1, 2},
      schemaVersion: 1,
      storesOfSchema: const {
        1: ['files'],
      },
    );
    expect(problems, hasLength(1));
    expect(problems.single, contains('not above the schema 1'));
  });

  test('no version arithmetic outside the schema file: no 1000 or 999 in '
      'lib/src/backends/indexed_db', () {
    final hits = <String>[];
    final folder = Directory('lib/src/backends/indexed_db');
    for (final entity in folder.listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      if (entity.path.endsWith('format/indexed_db_schema.dart')) continue;
      final lines = entity.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (RegExp(r'\b(1000|999)\b').hasMatch(lines[i])) {
          hits.add('${entity.path}:${i + 1}');
        }
      }
    }
    expect(hits, isEmpty);
  });

  test('a released row that names other stores is refused', () {
    final problems = indexedDbSchemaProblems(
      rows: const [
        FormatRow(
          owner: 'indexed_db',
          number: 1,
          tags: {0: 'v1.0.0'},
          mark: '',
          reason: '',
          reader: null,
          fixtures: [],
          allowedImports: [],
          stillCurrent: [],
          schema: 1,
          stores: ['files', 'objects'],
        ),
      ],
      specMajors: const {1},
      schemaVersion: 1,
      storesOfSchema: const {
        1: ['files', 'objects'],
      },
    );
    expect(problems.single, contains('released indexed_db format 1 changed'));
  });
}
