// vm-only: reads the spec sources and tool/formats.yaml with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:cellar/src/format/spec_types.dart';
import 'package:cellar/src/format/specs.dart';
import 'package:test/test.dart';

import 'formats_table.dart';

/// The format spec guards. Wall 1: a spec file imports only spec_types.dart and
/// declares only `const` values. Wall 2: a spec file's name and folder say its
/// major, minor and owner. Wall 3: every owner with a current format has a spec
/// at that major, and `formatSpecs` lists every spec file. Wall 4: within one
/// owner and major, a minor keeps every name and field of the minor before it.

const _specsFolder = 'lib/src/format/specs';
const _typesImport = 'package:cellar/src/format/spec_types.dart';

/// The `StoreSpec` constant of a spec file: its name and its owner, major and
/// minor, read from the literals the file writes; null when it declares none.
/// The owner, major and minor appear only inside that constant, so the regexes
/// read them from the whole source.
({String name, StoreSpec spec})? _specConstant(String source) {
  final name = RegExp(r'const (\w+) = StoreSpec\(')
      .firstMatch(source)
      ?.group(1);
  if (name == null) return null;
  final owner = RegExp(r"owner: '([^']+)'").firstMatch(source)?.group(1);
  final major = RegExp(r'major: (\d+)').firstMatch(source)?.group(1);
  final minor = RegExp(r'minor: (\d+)').firstMatch(source)?.group(1);
  if (owner == null || major == null || minor == null) return null;
  return (
    name: name,
    spec: StoreSpec(
      owner: owner,
      major: int.parse(major),
      minor: int.parse(minor),
      names: const [],
    ),
  );
}

/// Wall 1 problems in one spec file's [source].
List<String> _shapeProblems(String path, String source) {
  final problems = <String>[];
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  for (final directive in unit.directives) {
    if (directive is ImportDirective) {
      final uri = directive.uri.stringValue;
      if (uri != _typesImport) problems.add('$path imports $uri');
    }
  }
  for (final declaration in unit.declarations) {
    if (declaration is TopLevelVariableDeclaration) {
      if (!declaration.variables.isConst) {
        problems.add('$path declares a variable that is not const');
      }
    } else {
      problems.add('$path declares ${declaration.runtimeType}, not a const');
    }
  }
  return problems;
}

/// Wall 2 problems in one spec file: its name and folder against its constant.
List<String> _namingProblems(String path, String source) {
  final match = RegExp(r'format_(\d+)_(\d+)\.dart$').firstMatch(path);
  if (match == null) return ['$path is not named format_<major>_<minor>.dart'];
  final constant = _specConstant(source);
  if (constant == null) return ['$path declares no StoreSpec'];
  final problems = <String>[];
  final spec = constant.spec;
  if (spec.major != int.parse(match.group(1)!) ||
      spec.minor != int.parse(match.group(2)!)) {
    problems.add(
      '$path names ${match.group(1)}.${match.group(2)} but its spec is '
      '${spec.major}.${spec.minor}',
    );
  }
  final folder = path.split('/').reversed.elementAt(1);
  if (spec.owner != folder) {
    problems.add('$path is in $folder but its owner is ${spec.owner}');
  }
  return problems;
}

/// Wall 3 problems: every owner of [table] with a current format has a spec in
/// [specs] at that format's major.
List<String> ownerProblems(
  FormatsTable table,
  Map<String, List<StoreSpec>> specs,
) {
  final problems = <String>[];
  for (final owner in table.owners) {
    // An owner with no current format (chunked) has no spec.
    if (owner.constant == null) continue;
    final current = table
        .rowsOf(owner.name)
        .map((row) => row.number)
        .reduce((a, b) => a > b ? a : b);
    final owned = specs[owner.name];
    if (owned == null) {
      problems.add('${owner.name} has no spec in formatSpecs');
    } else if (!owned.any((spec) => spec.major == current)) {
      problems.add('${owner.name} has no spec at major $current');
    }
  }
  return problems;
}

/// The spec files under [folder], as (path, source).
Iterable<(String, String)> _specFiles(String folder) sync* {
  for (final entity in Directory(folder).listSync(recursive: true)) {
    if (entity is File && entity.path.endsWith('.dart')) {
      yield (entity.path, entity.readAsStringSync());
    }
  }
}

/// Wall 4 problems of [newer] against the minor before it, [older].
List<String> minorProblems(StoreSpec older, StoreSpec newer) {
  final problems = <String>[];
  final where = '${older.owner} ${older.major}.${newer.minor}';
  for (final rule in older.names) {
    final kept = newer.names.where((r) => r.id == rule.id);
    if (kept.isEmpty) {
      problems.add('$where drops the name ${rule.id}');
      continue;
    }
    final now = kept.single;
    if (now.pattern != rule.pattern || now.nameClass != rule.nameClass) {
      problems.add('$where changes the name ${rule.id}');
    }
    final oldRecord = rule.record;
    if (oldRecord == null) continue;
    final newRecord = now.record;
    if (newRecord == null) {
      problems.add('$where drops the record of ${rule.id}');
      continue;
    }
    problems.addAll(_fieldProblems(where, oldRecord, newRecord));
  }
  return problems;
}

List<String> _fieldProblems(String where, RecordSpec older, RecordSpec newer) {
  final problems = <String>[];
  for (final field in older.fields) {
    final kept = newer.fields.where((f) => f.name == field.name);
    if (kept.isEmpty) {
      problems.add('$where drops the field ${field.name} of ${older.name}');
      continue;
    }
    final now = kept.single;
    if (now.types != field.types || now.presence != field.presence) {
      problems.add('$where changes the field ${field.name} of ${older.name}');
    }
  }
  for (final field in newer.fields) {
    if (older.fields.any((f) => f.name == field.name)) continue;
    if (field.kind == FieldKind.base) {
      problems.add(
        '$where adds ${field.name} to ${older.name} as a base field',
      );
    }
    if (field.presence != Presence.optional) {
      problems.add('$where adds ${field.name} to ${older.name} as required');
    }
    if (field.absentMeans == null) {
      problems.add(
        '$where adds ${field.name} to ${older.name} without absentMeans',
      );
    }
  }
  return problems;
}

/// Wall 5 problems of [specs]: each owner's specs are listed oldest first.
List<String> orderProblems(Map<String, List<StoreSpec>> specs) {
  final problems = <String>[];
  for (final MapEntry(:key, :value) in specs.entries) {
    for (var i = 1; i < value.length; i++) {
      final older = value[i - 1];
      final newer = value[i];
      final ascending =
          newer.major > older.major ||
          (newer.major == older.major && newer.minor > older.minor);
      if (!ascending) {
        problems.add(
          '$key lists ${newer.major}.${newer.minor} after '
          '${older.major}.${older.minor}',
        );
      }
    }
  }
  return problems;
}

/// Wall 5 problems of one spec file: a file at major 2 or later with minor 0
/// holds the format mark, a `v` field. [path] names the file in the answer.
List<String> markProblems(String path, String source) {
  final match = RegExp(r'format_(\d+)_(\d+)\.dart$').firstMatch(path);
  if (match == null) return const [];
  final major = int.parse(match.group(1)!);
  final minor = int.parse(match.group(2)!);
  if (major >= 2 && minor == 0 && !source.contains("FieldSpec('v'")) {
    return ['$path has no format mark (a FieldSpec named v)'];
  }
  return const [];
}

void main() {
  group(
    'wall 1: a spec file imports only the vocabulary and declares const',
    () {
      test('every spec file is const data', () {
        final problems = [
          for (final (path, source) in _specFiles(_specsFolder))
            ..._shapeProblems(path, source),
        ];
        expect(problems, isEmpty, reason: problems.join('\n'));
      });

      test(
        'a red sample: a class, a final and an extra import are refused',
        () {
          final problems = _shapeProblems(
            'lib/src/format/specs/x/format_1_0.dart',
            "import 'package:cellar/src/contract/errors.dart';\n"
                'final int n = 1;\n'
                'class Spec {}\n',
          );
          expect(problems, hasLength(3));
        },
      );
    },
  );

  group('wall 2: a spec file is named for its version and owner', () {
    test('every spec file names its major, minor and folder', () {
      final problems = [
        for (final (path, source) in _specFiles(_specsFolder))
          ..._namingProblems(path, source),
      ];
      expect(problems, isEmpty, reason: problems.join('\n'));
    });

    test('a red sample: a name and folder that disagree are refused', () {
      final problems = _namingProblems(
        'lib/src/format/specs/indexed_db/format_2_0.dart',
        "import 'package:cellar/src/format/spec_types.dart';\n"
            "const s = StoreSpec(owner: 'file_system', major: 3, minor: 0, names: []);\n",
      );
      expect(problems, hasLength(2));
    });
  });

  group('wall 3: every owner with a current format has its spec', () {
    test('each owner has a spec at its current major, and formatSpecs lists '
        'every spec file', () {
      final problems = ownerProblems(loadFormatsTable(), formatSpecs);
      final specsSource = File('lib/src/format/specs.dart').readAsStringSync();
      for (final (path, source) in _specFiles(_specsFolder)) {
        final constant = _specConstant(source);
        if (constant != null && !specsSource.contains(constant.name)) {
          problems.add('$path is not listed in formatSpecs');
        }
      }
      expect(problems, isEmpty, reason: problems.join('\n'));
    });

    test(
      'a red sample: an owner with no spec at its current major is refused',
      () {
        const table = FormatsTable(
          owners: [
            FormatOwner(
              name: 'sample',
              constant: FormatConstant(
                file: 'lib/x.dart',
                name: 'sampleVersion',
              ),
            ),
          ],
          formats: [
            FormatRow(
              owner: 'sample',
              number: 2,
              tag: null,
              mark: 'none',
              reason: 'sample',
              reader: null,
              fixtures: [],
              allowedImports: [],
              stillCurrent: [],
            ),
          ],
          refusals: [],
        );
        final problems = ownerProblems(table, {
          'sample': [StoreSpec(owner: 'sample', major: 1, minor: 0, names: [])],
        });
        expect(problems, ['sample has no spec at major 2']);
      },
    );
  });

  group('wall 4: a minor keeps everything the minor before it had', () {
    const base = StoreSpec(
      owner: 'sample',
      major: 2,
      minor: 0,
      names: [
        NameRule(
          'record',
          pattern: r'^r$',
          nameClass: NameClass.owned,
          record: RecordSpec(
            'sample record',
            fields: [
              FieldSpec('kept', types: {JsonType.integer}),
            ],
          ),
        ),
      ],
    );

    test('every owner with a minor above 0 keeps the minor before it', () {
      final problems = <String>[];
      for (final specs in formatSpecs.values) {
        for (var i = 1; i < specs.length; i++) {
          if (specs[i].major != specs[i - 1].major) continue;
          problems.addAll(minorProblems(specs[i - 1], specs[i]));
        }
      }
      expect(problems, isEmpty, reason: problems.join('\n'));
    });

    test('a red sample: a dropped field is refused', () {
      const next = StoreSpec(
        owner: 'sample',
        major: 2,
        minor: 1,
        names: [
          NameRule(
            'record',
            pattern: r'^r$',
            nameClass: NameClass.owned,
            record: RecordSpec('sample record', fields: []),
          ),
        ],
      );
      expect(minorProblems(base, next), [
        'sample 2.1 drops the field kept of sample record',
      ]);
    });

    test(
      'a red sample: an added base field, or a required one, is refused',
      () {
        const next = StoreSpec(
          owner: 'sample',
          major: 2,
          minor: 1,
          names: [
            NameRule(
              'record',
              pattern: r'^r$',
              nameClass: NameClass.owned,
              record: RecordSpec(
                'sample record',
                fields: [
                  FieldSpec('kept', types: {JsonType.integer}),
                  FieldSpec('added', types: {JsonType.integer}),
                ],
              ),
            ),
          ],
        );
        expect(minorProblems(base, next), [
          'sample 2.1 adds added to sample record as a base field',
          'sample 2.1 adds added to sample record as required',
          'sample 2.1 adds added to sample record without absentMeans',
        ]);
      },
    );

    test('a red sample: an added optional independent field is allowed', () {
      const next = StoreSpec(
        owner: 'sample',
        major: 2,
        minor: 1,
        names: [
          NameRule(
            'record',
            pattern: r'^r$',
            nameClass: NameClass.owned,
            record: RecordSpec(
              'sample record',
              fields: [
                FieldSpec('kept', types: {JsonType.integer}),
                FieldSpec(
                  'added',
                  types: {JsonType.integer},
                  presence: Presence.optional,
                  absentMeans: 'none',
                  kind: FieldKind.independent,
                ),
              ],
            ),
          ),
        ],
      );
      expect(minorProblems(base, next), isEmpty);
    });
  });

  group(
    'wall 5: formatSpecs is oldest first, and a format past 1 holds a mark',
    () {
      test('each owner lists its specs in ascending (major, minor) order', () {
        final problems = orderProblems(formatSpecs);
        expect(problems, isEmpty, reason: problems.join('\n'));
      });

      test(
        'a spec file at major 2 or later with minor 0 holds the format mark, '
        'a `v` field',
        () {
          final problems = <String>[
            for (final (path, source) in _specFiles(_specsFolder))
              ...markProblems(path, source),
          ];
          expect(problems, isEmpty, reason: problems.join('\n'));
        },
      );

      test('a red sample: a format 2.0 file without its mark is refused', () {
        const path = 'lib/src/format/specs/sample/format_2_0.dart';
        expect(
          markProblems(path, "const _x = RecordSpec('x', fields: []);"),
          isNotEmpty,
        );
        expect(
          markProblems(path, "FieldSpec('v', types: {JsonType.integer})"),
          isEmpty,
        );
        expect(
          markProblems(
            'lib/src/format/specs/sample/format_1_0.dart',
            'const _x = 1;',
          ),
          isEmpty,
        );
      });

      test('a red sample: specs listed newest first are refused', () {
        final reversed = <String, List<StoreSpec>>{
          'file_system': formatSpecs['file_system']!.reversed.toList(),
        };
        expect(orderProblems(reversed), isNotEmpty);
        expect(
          orderProblems({'file_system': formatSpecs['file_system']!}),
          isEmpty,
        );
      });
    },
  );
}
