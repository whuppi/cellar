// vm-only: reads tool/formats.yaml, the release tags and their trees with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import 'formats_table.dart';
import 'release_tag.dart';

/// The format-tag guard. Each row of tool/formats.yaml names, in `tags`, the
/// release tag whose real code writes each minor of that format, keyed by minor.
/// A spec file `format_<major>_<minor>.dart` is frozen from the first release tag
/// that holds it, so the guard computes that tag per minor from git and demands
/// exactly the map the row names:
/// 1. a minor a tag holds is named by the first tag, in semantic-version order,
///    whose tree holds its spec file, and a minor no tag holds is not named;
/// 2. a format 1 minor 0 may name a tag that holds no spec folder at all: format 1
///    of an owner born before the specs (file_system, indexed_db, encryption and
///    chunked) was written by that tag, and its spec came later;
/// 3. a tag that does not resolve is loud.
/// Tags are read from the local clone only; a check that cannot see a tag it needs
/// fails and says how to fetch it.

const _specsFolder = 'lib/src/format/specs';

/// The spec files of [owner] at [major]: `format_<major>_<minor>.dart`, with the
/// minor as its first group.
RegExp _specOf(String owner, int major) => RegExp(
  '^${RegExp.escape('$_specsFolder/$owner/format_${major}_')}(\\d+)\\.dart\$',
);

/// Whether [tag]'s tree holds no spec folder at all.
bool _holdsNoSpecs(String tag, Map<String, List<String>> specFilesOf) =>
    !(specFilesOf[tag] ?? const <String>[]).any(
      (path) => path.startsWith('$_specsFolder/'),
    );

/// The problems of [table] against the release tags [tags] (any order) and each
/// tag's files under the spec folder, [specFilesOf]. [resolves] says whether a tag
/// name exists in the clone.
List<String> formatTagProblems({
  required FormatsTable table,
  required List<String> tags,
  required Map<String, List<String>> specFilesOf,
  required bool Function(String tag) resolves,
}) {
  final problems = <String>[];
  final oldestFirst = [...tags]..sort(compareReleases);
  for (final row in table.formats) {
    final where = '${row.owner} format ${row.number}';
    final spec = _specOf(row.owner, row.number);
    final expected = <int, String>{};
    for (final tag in oldestFirst) {
      for (final path in specFilesOf[tag] ?? const <String>[]) {
        final match = spec.firstMatch(path);
        if (match != null) {
          expected.putIfAbsent(int.parse(match.group(1)!), () => tag);
        }
      }
    }
    for (final tag in row.tags.values) {
      if (!resolves(tag)) {
        problems.add(
          '$where names tag $tag, which is not visible. If the release is '
          'published, run `git fetch --tags origin`. If it is not yet tagged, '
          'tag it first, then `make compat-fixtures TAG=$tag` and `make '
          'compat-web-fixtures TAG=$tag`, and name the tag in the row.',
        );
      }
    }
    for (final minor in {...expected.keys, ...row.tags.keys}.toList()..sort()) {
      final named = row.tags[minor];
      final first = expected[minor];
      if (named != null && !resolves(named)) continue;
      if (named != null &&
          row.number == 1 &&
          minor == 0 &&
          _holdsNoSpecs(named, specFilesOf)) {
        continue;
      }
      if (named == null) {
        problems.add(
          '$where minor $minor is written by $first, which holds its spec: name '
          'it under $minor in tool/formats.yaml, then write its fixtures with '
          '`make compat-fixtures TAG=$first` and `make compat-web-fixtures '
          'TAG=$first`',
        );
      } else if (first == null) {
        problems.add(
          '$where names $named under minor $minor, but no release tag holds '
          'its spec ${spec.pattern}',
        );
      } else if (named != first) {
        problems.add(
          '$where names $named under minor $minor, but the first tag holding it '
          'is $first',
        );
      }
    }
  }
  return problems;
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
  test('every format row names the first tag of each minor its spec files show', () {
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
        for (final tag in row.tags.values) tag,
    };
    print(
      'format tags: ${tags.length} release tags, ${named.length} named by rows, '
      '${problems.length} problems',
    );
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  group('release order', () {
    test('a prerelease sorts below its release and above the one before', () {
      expect(compareReleases('v2.0.0-dev.3', 'v2.0.0'), isNegative);
      expect(compareReleases('v2.0.0-dev.3', 'v1.9.9'), isPositive);
      expect(compareReleases('v2.0.0', 'v2.0.0-dev.3'), isPositive);
    });

    test('prerelease numbers compare as numbers, not as text', () {
      expect(compareReleases('v2.0.0-dev.3', 'v2.0.0-dev.10'), isNegative);
      expect(compareReleases('v2.0.0-alpha', 'v2.0.0-dev.1'), isNegative);
      expect(compareReleases('v2.1.0', 'v2.0.9'), isPositive);
    });
  });

  group('red samples: the guard judges each case by the tags alone', () {
    FormatsTable tableWith(List<FormatRow> rows) => FormatsTable(
      owners: const [FormatOwner(name: 'file_system')],
      formats: rows,
      refusals: const [],
    );

    FormatRow row(
      int number,
      Map<int, String> tags, {
      String owner = 'file_system',
    }) => FormatRow(
      owner: owner,
      number: number,
      tags: tags,
      mark: 'none',
      reason: 'sample',
      reader: null,
      fixtures: const [],
      allowedImports: const [],
      stillCurrent: const [],
    );

    String spec(int major, int minor, {String owner = 'file_system'}) =>
        '$_specsFolder/$owner/format_${major}_$minor.dart';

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

    test('a new minor in v2.1.0 is green when the row names both minors', () {
      final problems = run(
        tableWith([
          row(2, {0: 'v2.0.0', 1: 'v2.1.0'}),
        ]),
        {
          'v2.0.0': [spec(2, 0)],
          'v2.1.0': [spec(2, 0), spec(2, 1)],
        },
      );
      expect(problems, isEmpty);
    });

    test('a new minor the row does not name is refused', () {
      final problems = run(
        tableWith([
          row(2, {0: 'v2.0.0'}),
        ]),
        {
          'v2.0.0': [spec(2, 0)],
          'v2.1.0': [spec(2, 0), spec(2, 1)],
        },
      );
      expect(problems.single, contains('minor 1 is written by v2.1.0'));
    });

    test('a patch release holding the same specs is not the writer', () {
      final trees = {
        'v2.0.0': [spec(2, 0)],
        'v2.0.1': [spec(2, 0)],
      };
      expect(
        run(
          tableWith([
            row(2, {0: 'v2.0.0'}),
          ]),
          trees,
        ),
        isEmpty,
      );
      final problems = run(
        tableWith([
          row(2, {0: 'v2.0.1'}),
        ]),
        trees,
      );
      expect(problems.single, contains('first tag holding it is v2.0.0'));
    });

    test(
      'a prerelease first and its release after: the prerelease writes it',
      () {
        final trees = {
          'v2.0.0-dev.3': [spec(2, 0)],
          'v2.0.0': [spec(2, 0)],
        };
        expect(
          run(
            tableWith([
              row(2, {0: 'v2.0.0-dev.3'}),
            ]),
            trees,
          ),
          isEmpty,
        );
        final problems = run(
          tableWith([
            row(2, {0: 'v2.0.0'}),
          ]),
          trees,
        );
        expect(
          problems.single,
          contains('first tag holding it is v2.0.0-dev.3'),
        );
      },
    );

    test(
      'a format 1 born in 2.0.0 is named by 2.0.0, and an empty map is refused',
      () {
        const part = '$_specsFolder/part_store/format_1_0.dart';
        final trees = {
          'v2.0.0': [part],
        };
        expect(
          run(
            tableWith([
              row(1, {0: 'v2.0.0'}, owner: 'part_store'),
            ]),
            trees,
          ),
          isEmpty,
        );
        final problems = run(
          tableWith([row(1, const {}, owner: 'part_store')]),
          trees,
        );
        expect(problems.single, contains('name it under 0'));
      },
    );

    test(
      'format 1 of file_system written by v1.0.0, which holds no specs, passes',
      () {
        final problems = run(
          tableWith([
            row(1, {0: 'v1.0.0'}),
          ]),
          {
            'v1.0.0': const [],
            'v2.0.0': [spec(1, 0)],
          },
        );
        expect(problems, isEmpty);
      },
    );

    test('a minor no tag holds, named by a row, is refused', () {
      final problems = run(
        tableWith([
          row(2, {0: 'v2.0.0'}),
        ]),
        {'v2.0.0': const []},
      );
      expect(problems.single, contains('no release tag holds'));
    });

    test('a tag that does not resolve is loud, and names the make target', () {
      final problems = run(
        tableWith([
          row(2, {0: 'v9.9.9'}),
        ]),
        {'v9.9.9': const []},
        unresolved: {'v9.9.9'},
      );
      expect(problems.single, contains('not visible'));
      expect(problems.single, contains('make compat-fixtures TAG=v9.9.9'));
    });

    test('format 1 naming a pre-spec prerelease or its release passes', () {
      final trees = {
        'v1.0.0-dev.0': const <String>[],
        'v1.0.0': const <String>[],
        'v2.0.0': [spec(1, 0)],
      };
      expect(
        run(
          tableWith([
            row(1, {0: 'v1.0.0-dev.0'}),
          ]),
          trees,
        ),
        isEmpty,
      );
      expect(
        run(
          tableWith([
            row(1, {0: 'v1.0.0'}),
          ]),
          trees,
        ),
        isEmpty,
      );
    });

    test('format 1 naming a tag that does not exist is refused', () {
      final problems = run(
        tableWith([
          row(1, {0: 'v1.0.1'}),
        ]),
        {
          'v2.0.0': [spec(1, 0)],
        },
        unresolved: {'v1.0.1'},
      );
      expect(problems.single, contains('not visible'));
    });
  });
}
