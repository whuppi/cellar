// vm-only: reads git tags, git trees and the changelogs with dart:io.
@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

/// The spec freeze guard. A spec file present in any `v*` tag is frozen: its
/// bytes at HEAD equal its bytes at that tag, and it is never deleted. A spec
/// file no tag holds may change freely. Tags and changelogs are read from the
/// local clone only; a check that cannot see the tags it needs fails.

const _specsFolder = 'lib/src/format/specs';
const _markLaw = 'lib/src/format/mark_law.dart';
const _changelogs = ['CHANGELOG.md', 'CHANGELOG.pre.md'];
const _noTag = '<!-- release: no-tag -->';

/// The output of a git command, or a failure with git's own message.
List<String> _gitLines(List<String> args) {
  final result = Process.runSync('git', args);
  if (result.exitCode != 0) {
    throw StateError('git ${args.join(' ')} failed: ${result.stderr}');
  }
  return [
    for (final line in (result.stdout as String).split('\n'))
      if (line.trim().isNotEmpty) line.trim(),
  ];
}

/// The bytes of [path] at [ref], as git stores them.
Uint8List _gitBytes(String ref, String path) {
  final result = Process.runSync('git', [
    'show',
    '$ref:$path',
  ], stdoutEncoding: null);
  if (result.exitCode != 0) {
    throw StateError('git show $ref:$path failed: ${result.stderr}');
  }
  return Uint8List.fromList(result.stdout as List<int>);
}

bool _sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// The versions a changelog's released headings name: every `## <version>`
/// heading below the file's top heading whose section holds no `no-tag`
/// directive on a line of its own.
List<String> releasedVersions(String text) {
  final headings = RegExp(
    r'^## (\S+)',
    multiLine: true,
  ).allMatches(text).toList();
  final versions = <String>[];
  for (var i = 1; i < headings.length; i++) {
    final end = i + 1 < headings.length ? headings[i + 1].start : text.length;
    final section = text.substring(headings[i].end, end);
    final exempt = section.split('\n').any((line) => line.trim() == _noTag);
    if (!exempt) versions.add(headings[i].group(1)!);
  }
  return versions;
}

/// The problems of the frozen files of [tags]: a file a tag holds whose bytes
/// at HEAD differ, or that HEAD lacks. [frozenPaths] lists a tag's frozen
/// files, [tagBytes] reads one at a tag and [headBytes] reads it at HEAD (null
/// when HEAD lacks it). Also returns how many tag and file pairs it compared.
({List<String> problems, int files}) frozenProblems({
  required List<String> tags,
  required List<String> Function(String tag) frozenPaths,
  required Uint8List Function(String tag, String path) tagBytes,
  required Uint8List? Function(String path) headBytes,
}) {
  final problems = <String>[];
  var files = 0;
  for (final tag in tags) {
    for (final path in frozenPaths(tag)) {
      files++;
      final atHead = headBytes(path);
      if (atHead == null || !_sameBytes(tagBytes(tag, path), atHead)) {
        problems.add(
          '$path is frozen by $tag; a change needs a new minor (additive) or '
          'a new major spec file',
        );
      }
    }
  }
  return (problems: problems, files: files);
}

/// The problems of [versions] whose tag does not resolve: `resolves` says
/// whether a tag name `v<version>` exists in the clone.
List<String> tagProblems(
  List<String> versions,
  bool Function(String tag) resolves,
) => [
  for (final version in versions)
    if (!resolves('v$version'))
      'tag v$version is not visible: run `git fetch --tags origin`',
];

/// The spellings each spec file keeps at HEAD: the stored names, the lock names
/// and the words a later build reads from a store (the `locks` section, the
/// mark's `writer`, the clock's `epoch`, a part record's `shared` and
/// `partSize`, the encryption layer's two names). Each is a literal the file
/// spells as written, so a rename changes the stored bytes a build reads.
const _frozenSpellings = <String, List<String>>{
  'lib/src/format/specs/file_system/format_2_0.dart': [
    "'locksFolder'",
    r"r'^\.cellar/locks$'",
    r"r'^\.cellar/locks/10$'",
    "BinaryField('epoch'",
  ],
  _markLaw: ["'writer'"],
  'lib/src/format/specs/part_store/format_1_0.dart': [
    "FieldSpec('partSize'",
    "'shared',",
  ],
  'lib/src/format/specs/encryption/format_2_0.dart': [
    "const encryptedName = 'cellar.encrypted';",
    "const originalSizeName = 'cellar.originalSize';",
  ],
};

/// The problems of [spellings] that [specs] does not hold: a file a key names
/// that is missing, or a spelling its text no longer contains.
List<String> missingSpellings(
  Map<String, String> specs,
  Map<String, List<String>> spellings,
) => [
  for (final entry in spellings.entries)
    for (final spelling in entry.value)
      if (!(specs[entry.key] ?? '').contains(spelling))
        '${entry.key} no longer spells $spelling: a stored name or a word a later build reads is frozen',
];

bool _resolves(String tag) =>
    Process.runSync('git', [
      'rev-parse',
      '--verify',
      '--quiet',
      'refs/tags/$tag',
    ]).exitCode ==
    0;

void main() {
  test('a spec file a release tag holds equals its bytes at HEAD', () {
    _gitLines(['rev-parse', '--is-inside-work-tree']);
    final tags = _gitLines(['tag', '--list', 'v*']);
    final result = frozenProblems(
      tags: tags,
      frozenPaths: (tag) => [
        ..._gitLines([
          'ls-tree',
          '-r',
          '--name-only',
          tag,
          '--',
          _specsFolder,
          _markLaw,
        ]),
      ],
      tagBytes: _gitBytes,
      headBytes: (path) {
        final file = File(path);
        return file.existsSync() ? file.readAsBytesSync() : null;
      },
    );
    print(
      'spec freeze: ${tags.length} tags, ${result.files} frozen files compared',
    );
    expect(result.problems, isEmpty, reason: result.problems.join('\n'));
  });

  test('every released changelog heading has a visible tag', () {
    _gitLines(['rev-parse', '--is-inside-work-tree']);
    final problems = [
      for (final path in _changelogs)
        ...tagProblems(
          releasedVersions(File(path).readAsStringSync()),
          _resolves,
        ),
    ];
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  test('the frozen spellings of the specs are present at HEAD', () {
    final texts = {
      for (final path in _frozenSpellings.keys)
        path: File(path).readAsStringSync(),
    };
    final problems = missingSpellings(texts, _frozenSpellings);
    print(
      'spec spellings: ${_frozenSpellings.values.fold<int>(0, (n, s) => n + s.length)} '
      'frozen spellings in ${_frozenSpellings.length} files',
    );
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  group('red samples', () {
    const spec = '$_specsFolder/file_system/format_2_0.dart';

    test(
      'a spec that drops a frozen spelling fails naming the file and it',
      () {
        final problems = missingSpellings(
          {'lib/x.dart': "const a = 'b';"},
          {
            'lib/x.dart': ["'epoch'"],
          },
        );
        expect(problems, hasLength(1));
        expect(
          problems.single,
          contains("lib/x.dart no longer spells 'epoch'"),
        );
      },
    );

    test('a spec file that is missing altogether fails for each spelling', () {
      final problems = missingSpellings(const {}, {
        'lib/y.dart': ["'a'", "'b'"],
      });
      expect(problems, hasLength(2));
    });

    test('a made-up tag holding one byte more of a spec fails naming it', () {
      final head = File(spec).readAsBytesSync();
      final changed = Uint8List.fromList(head)..[0] ^= 1;
      final result = frozenProblems(
        tags: const ['v9.9.9'],
        frozenPaths: (_) => const [spec],
        tagBytes: (_, _) => changed,
        headBytes: (path) => path == spec ? head : null,
      );
      expect(result.problems, [
        '$spec is frozen by v9.9.9; a change needs a new minor (additive) or a new major spec file',
      ]);
    });

    test('a made-up tag holding a spec file HEAD lacks fails', () {
      const gone = '$_specsFolder/file_system/format_9_9.dart';
      final result = frozenProblems(
        tags: const ['v9.9.9'],
        frozenPaths: (_) => const [gone],
        tagBytes: (_, _) => Uint8List(1),
        headBytes: (_) => null,
      );
      expect(result.problems, hasLength(1));
      expect(result.problems.single, contains('$gone is frozen by v9.9.9'));
    });

    test('a made-up changelog with a released heading whose tag does not '
        'resolve fails with the fetch message', () {
      const changelog = '# Changelog\n\n## 2.0.0\n\n## 1.0.0\n\nText.\n';
      final problems = tagProblems(releasedVersions(changelog), (_) => false);
      expect(problems, [
        'tag v1.0.0 is not visible: run `git fetch --tags origin`',
      ]);
    });

    test('a spec file no tag holds, changed, passes', () {
      final result = frozenProblems(
        tags: const [],
        frozenPaths: (_) => const [spec],
        tagBytes: (_, _) => Uint8List(1),
        headBytes: (_) => Uint8List(2),
      );
      expect(result.problems, isEmpty);
      expect(result.files, 0);
    });
  });
}
