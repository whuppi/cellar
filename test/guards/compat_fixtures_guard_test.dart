// vm-only: reads git and the fixture folder with dart:io.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import '../../tool/compat/core/fixture_stacks.dart';
import 'fixture_freeze.dart';
import 'formats_table.dart';
import 'pack_manifest.dart';
import 'spec_freeze_guard_test.dart' show releasedVersions;

/// The committed compat fixtures under test/fixtures/compat/, guarded three ways:
/// - append-only: a file the merge base with origin/dev holds is byte-identical
///   at HEAD and never deleted, so a missed case adds a seed and never rewrites a
///   store a release wrote. A folder whose tag does not exist yet may be written
///   again, by the code the tag will have, and a manifest may always gain the
///   rows of new packs (`fixture_freeze.dart`);
/// - size: each pack is at most 512 KiB and the folder of a tag at most 4 MiB;
/// - coverage: each tag the format table names has a pack and a record for every
///   stack and every seed the battery knows.
/// Git is read from the local clone, but for one question that only a changed
/// fixture raises: whether its tag exists is asked of origin. The append-only
/// check fails loudly when there is no merge base with origin/dev.

const _root = 'test/fixtures/compat';
const _maxPack = 512 * 1024;
const _maxFolder = 4 * 1024 * 1024;

/// The file endings the fixture folder may hold: each is counted by the size caps.
const _counted = ['.cellarpack.gz', '.idb.json.gz', '.json'];

/// The bytes of [path] at [ref], or null when the ref has no such file.
Uint8List? _gitBytes(String ref, String path) {
  final result = Process.runSync('git', [
    'show',
    '$ref:$path',
  ], stdoutEncoding: null);
  if (result.exitCode != 0) return null;
  return Uint8List.fromList(result.stdout as List<int>);
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// The merge base of HEAD and origin/dev. Fails with the command to run when git
/// has none: the append-only check cannot run without it.
String _mergeBase() {
  final result = Process.runSync('git', ['merge-base', 'HEAD', 'origin/dev']);
  if (result.exitCode != 0) {
    throw StateError(
      'no merge base with origin/dev: run `git fetch origin` (${result.stderr})',
    );
  }
  return (result.stdout as String).trim();
}

/// The `libTree` of the manifest of [tag] at HEAD, or null.
String? _treeInManifest(String tag) {
  final bytes = _gitBytes('HEAD', '$_root/$tag/$manifestName');
  if (bytes == null) return null;
  final tree = (jsonDecode(utf8.decode(bytes)) as Map)[libTreeField];
  return tree is String ? tree : null;
}

/// Every version a changelog file calls released.
Set<String> _releasedTags() => {
  for (final path in ['CHANGELOG.md', 'CHANGELOG.pre.md'])
    for (final version in releasedVersions(File(path).readAsStringSync()))
      'v$version',
};

void main() {
  test('a fixture the merge base holds is byte-identical at HEAD and never '
      'deleted', () {
    final base = _mergeBase();
    final listed = Process.runSync('git', [
      'ls-tree',
      '-r',
      '--name-only',
      base,
      '--',
      _root,
    ]);
    if (listed.exitCode != 0) {
      throw StateError('git ls-tree $base failed: ${listed.stderr}');
    }
    final paths = [
      for (final line in (listed.stdout as String).split('\n'))
        if (line.trim().isNotEmpty) line.trim(),
    ];
    final deleted = <String>[];
    final changed = <String>[];
    for (final path in paths) {
      final atHead = _gitBytes('HEAD', path);
      final atBase = _gitBytes(base, path)!;
      if (atHead == null) {
        deleted.add(path);
      } else if (!_same(atHead, atBase)) {
        changed.add(path);
      }
    }
    final released = _releasedTags();
    final problems = appendOnlyProblems(
      root: _root,
      deleted: deleted,
      changed: changed,
      tagStateOf: (tag) => tagStateOf(tag, released: released),
      manifestGrowth: (path) => manifestGrowthProblem(
        utf8.decode(_gitBytes(base, path)!),
        utf8.decode(_gitBytes('HEAD', path)!),
      ),
      treeInManifest: _treeInManifest,
      headTree: libTreeAt('HEAD')!,
    );
    print('compat fixtures: ${paths.length} held at the merge base, checked');
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  test('each pack is at most 512 KiB, each tag folder at most 4 MiB', () {
    final totals = <String, int>{};
    var largest = 0;
    var largestPath = '';
    final problems = <String>[];
    for (final entity in Directory(_root).listSync(recursive: true)) {
      if (entity is! File) continue;
      final size = entity.lengthSync();
      final tag = entity.uri.pathSegments[entity.uri.pathSegments.length - 3];
      totals[tag] = (totals[tag] ?? 0) + size;
      if (!_counted.any(entity.path.endsWith)) {
        problems.add('${entity.path} is a file no rule counts');
      }
      if (entity.path.endsWith('.cellarpack.gz') ||
          entity.path.endsWith('.idb.json.gz')) {
        if (size > largest) {
          largest = size;
          largestPath = entity.path;
        }
        if (size > _maxPack) {
          problems.add('${entity.path} is $size bytes, over $_maxPack');
        }
      }
    }
    for (final tag in totals.keys) {
      if (totals[tag]! > _maxFolder) {
        problems.add(
          'the $tag folder is ${totals[tag]} bytes, over $_maxFolder',
        );
      }
    }
    print(
      'compat fixtures: ${totals.map((t, b) => MapEntry(t, '$b bytes')).toString()}; '
      'largest pack $largest bytes ($largestPath)',
    );
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  test('every web stack has a dump and a record for every seed it holds', () {
    final problems = <String>[];
    for (final tag in compatWebTagStacks.keys) {
      for (final stack in compatWebTagStacks[tag]!) {
        for (final seed in seedsOf(tag, stack)) {
          for (final ext in const ['idb.json.gz', 'json']) {
            final path = '$_root/$tag/$stack/seed_$seed.$ext';
            if (!File(path).existsSync()) {
              problems.add(
                'missing $path: run `make compat-web-fixtures TAG=$tag`',
              );
            }
          }
        }
      }
    }
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  test('every tag the format table names has fixtures for every stack and '
      'seed the battery knows', () {
    final table = loadFormatsTable();
    final named = {
      for (final row in table.formats)
        for (final tag in row.tags.values) tag,
    };
    final problems = <String>[];
    for (final tag in named) {
      final stacks = compatTagStacks[tag];
      if (stacks == null) {
        problems.add(
          '$tag is named by tool/formats.yaml but has no row in compatTags '
          '(tool/compat/core/fixture_stacks.dart): add its api and stacks there, '
          'then run `make compat-fixtures TAG=$tag`',
        );
        continue;
      }
      for (final stack in stacks) {
        for (final seed in seedsOf(tag, stack)) {
          for (final ext in const ['cellarpack.gz', 'json']) {
            final path = '$_root/$tag/$stack/seed_$seed.$ext';
            if (!File(path).existsSync()) {
              problems.add(
                'missing $path: run `make compat-fixtures TAG=$tag`',
              );
            }
          }
        }
      }
    }
    expect(problems, isEmpty, reason: problems.join('\n'));
  });
}
