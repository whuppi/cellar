// vm-only: reads tool/formats.yaml, the release tags and their trees with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import 'formats_table.dart';
import 'release_tag.dart';

/// The format-tag guard. Each row of tool/formats.yaml names, in `tag`, the release
/// tag whose real code writes that format, or null while no release tag holds it.
/// The guard checks the table against the local git tags:
/// 1. a row's tag resolves in the local clone;
/// 2. a row of major 2 or more names a tag whose tree holds that format's spec
///    file at minor 0 and no higher minor of that owner;
/// 3. a format 1 row names a tag whose tree holds no file under the spec folder,
///    since format 1 predates the specs;
/// 4. a row is null only when no release tag holds that format's spec file;
/// 5. a tag that holds the spec file of an owner's current major is named by that
///    owner's row for that major, or by a newer tag of the same row.
/// Tags are read from the local clone only; a check that cannot see a tag it needs
/// fails and says how to fetch it.

const _specsFolder = 'lib/src/format/specs';

/// The problems of [table] against the release tags, given as the tag names
/// [tags] and each tag's spec files [specFilesOf]. [resolves] says whether a tag
/// name exists in the clone.
List<String> formatTagProblems({
  required FormatsTable table,
  required List<String> tags,
  required Map<String, List<String>> specFilesOf,
  required bool Function(String tag) resolves,
}) {
  final problems = <String>[];
  for (final row in table.formats) {
    final where = '${row.owner} format ${row.number}';
    final tag = row.tag;
    if (tag != null) {
      if (!resolves(tag)) {
        problems.add(
          '$where names tag $tag, which is not visible: run '
          '`git fetch --tags origin`',
        );
        continue;
      }
      final specs = specFilesOf[tag] ?? const <String>[];
      if (row.number == 1) {
        final held = specs.where((path) => path.startsWith('$_specsFolder/'));
        if (held.isNotEmpty) {
          problems.add(
            '$where names $tag, but format 1 predates the specs and $tag holds '
            '${held.first}',
          );
        }
      } else {
        final own = '$_specsFolder/${row.owner}/format_${row.number}_';
        if (!specs.contains('${own}0.dart')) {
          problems.add('$where names $tag, whose tree lacks ${own}0.dart');
        }
        final higher = RegExp('^${RegExp.escape(own)}([1-9]\\d*)\\.dart\$');
        for (final path in specs) {
          if (higher.hasMatch(path)) {
            problems.add(
              '$where names $tag, whose tree holds a higher minor: $path',
            );
          }
        }
      }
    } else {
      for (final other in tags) {
        final own = '$_specsFolder/${row.owner}/format_${row.number}_';
        final held = (specFilesOf[other] ?? const <String>[]).where(
          (path) => path.startsWith(own),
        );
        if (row.number > 1 && held.isNotEmpty) {
          problems.add(
            '$where is null, but $other holds ${held.first}: the row must name '
            '$other',
          );
        }
      }
    }
  }
  // Every tag that holds an owner's current major is named by that owner's row
  // for the major, or by a newer tag of it.
  final currentMajor = <String, int>{};
  for (final row in table.formats) {
    final so = currentMajor[row.owner];
    if (so == null || row.number > so) currentMajor[row.owner] = row.number;
  }
  for (final owner in currentMajor.keys) {
    final major = currentMajor[owner]!;
    if (major < 2) continue;
    final prefix = '$_specsFolder/$owner/format_${major}_';
    for (final tag in tags) {
      final holds = (specFilesOf[tag] ?? const <String>[]).any(
        (path) => path.startsWith(prefix),
      );
      if (!holds) continue;
      final named = table.formats.any(
        (row) =>
            row.owner == owner &&
            row.number == major &&
            row.tag != null &&
            (row.tag == tag || _newer(row.tag!, tag)),
      );
      if (!named) {
        problems.add(
          '$tag holds $owner format $major, and no row of $owner names $tag or '
          'a newer tag',
        );
      }
    }
  }
  return problems;
}

/// Whether tag [a] is a newer release than tag [b], by the numbers after `v`.
bool _newer(String a, String b) {
  final left = _versionOf(a);
  final right = _versionOf(b);
  for (var i = 0; i < 3; i++) {
    if (left[i] != right[i]) return left[i] > right[i];
  }
  return false;
}

List<int> _versionOf(String tag) {
  final parts = tag.replaceFirst('v', '').split('.');
  return [
    for (var i = 0; i < 3; i++)
      i < parts.length ? int.tryParse(parts[i]) ?? 0 : 0,
  ];
}

bool _resolves(String tag) =>
    Process.runSync('git', [
      'rev-parse',
      '--verify',
      '--quiet',
      'refs/tags/$tag',
    ]).exitCode ==
    0;

void main() {
  test('every format row names a tag that the table and the tags agree on', () {
    final table = loadFormatsTable();
    final tags = releaseTags();
    final specFilesOf = {
      for (final tag in tags)
        if (_resolves(tag)) tag: filesUnderTag(tag, _specsFolder),
    };
    final problems = formatTagProblems(
      table: table,
      tags: tags,
      specFilesOf: specFilesOf,
      resolves: _resolves,
    );
    final named = {
      for (final row in table.formats)
        if (row.tag != null) row.tag!,
    };
    print(
      'format tags: ${tags.length} release tags, ${named.length} named by rows, '
      '${problems.length} problems',
    );
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  group('red samples: the guard refuses a table that breaks each rule', () {
    FormatsTable tableWith(List<FormatRow> rows) => FormatsTable(
      owners: const [FormatOwner(name: 'file_system')],
      formats: rows,
      refusals: const [],
    );

    FormatRow row(int number, String? tag) => FormatRow(
      owner: 'file_system',
      number: number,
      tag: tag,
      mark: 'none',
      reason: 'sample',
      reader: null,
      fixtures: const [],
      allowedImports: const [],
      stillCurrent: const [],
    );

    const spec2 = '$_specsFolder/file_system/format_2_0.dart';
    const spec2Minor = '$_specsFolder/file_system/format_2_1.dart';
    const spec1 = '$_specsFolder/file_system/format_1_0.dart';

    List<String> run(
      FormatsTable table,
      Map<String, List<String>> trees, {
      Set<String> unresolved = const {},
    }) => formatTagProblems(
      table: table,
      tags: trees.keys.toList(),
      specFilesOf: trees,
      resolves: (tag) => !unresolved.contains(tag),
    );

    test('a tag that does not resolve is loud', () {
      final problems = run(
        tableWith([row(1, 'v9.9.9')]),
        {'v9.9.9': const []},
        unresolved: {'v9.9.9'},
      );
      expect(problems.single, contains('not visible'));
    });

    test('format 1 naming a tag that holds a spec file is refused', () {
      final problems = run(tableWith([row(1, 'v1.0.0')]), {
        'v1.0.0': const [spec1],
      });
      expect(problems.single, contains('predates the specs'));
    });

    test('format 1 naming a tag with no spec files passes', () {
      final problems = run(tableWith([row(1, 'v1.0.0')]), {'v1.0.0': const []});
      expect(problems, isEmpty);
    });

    test('a major 2 row whose tag lacks the spec file is refused', () {
      final problems = run(tableWith([row(2, 'v2.0.0')]), {'v2.0.0': const []});
      expect(problems.single, contains('lacks'));
    });

    test('a major 2 row whose tag holds a higher minor is refused', () {
      final problems = run(tableWith([row(2, 'v2.0.0')]), {
        'v2.0.0': const [spec2, spec2Minor],
      });
      expect(problems.single, contains('higher minor'));
    });

    test('a null major 2 row over a tag that holds the format is refused', () {
      final problems = run(tableWith([row(2, null)]), {
        'v2.0.0': const [spec2],
      });
      expect(problems, anyElement(contains('must name')));
    });

    test('a tag holding the current major that no row names is refused', () {
      final problems = run(tableWith([row(2, 'v2.0.0')]), {
        'v2.0.0': const [spec2],
        'v2.0.1': const [spec2],
      });
      expect(problems.single, contains('v2.0.1 holds'));
    });

    test('a newer tag of the same major is named by the row', () {
      final problems = run(tableWith([row(2, 'v2.0.1')]), {
        'v2.0.0': const [spec2],
        'v2.0.1': const [spec2],
      });
      expect(problems, isEmpty);
    });
  });
}
