// vm-only: reads git and the fixture folder with dart:io.
@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import '../../tool/compat/core/fixture_stacks.dart';
import 'formats_table.dart';

/// The committed compat fixtures under test/fixtures/compat/, guarded three ways:
/// - append-only: a file the merge base with origin/dev holds is byte-identical
///   at HEAD and never deleted, so a missed case adds a seed and never rewrites a
///   store a release wrote;
/// - size: each pack is at most 512 KiB and the whole folder at most 8 MiB;
/// - coverage: each tag the format table names has a pack and a record for every
///   stack and every seed the battery knows.
/// Git is read from the local clone only; the append-only check fails loudly when
/// there is no merge base with origin/dev.

const _root = 'test/fixtures/compat';
const _maxPack = 512 * 1024;
const _maxFolder = 8 * 1024 * 1024;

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
    final problems = <String>[];
    for (final path in paths) {
      final atHead = _gitBytes('HEAD', path);
      final atBase = _gitBytes(base, path)!;
      if (atHead == null) {
        problems.add('$path is deleted');
      } else if (!_same(atHead, atBase)) {
        problems.add('$path changed');
      }
    }
    print('compat fixtures: ${paths.length} held at the merge base, checked');
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  test('each pack is at most 512 KiB, the whole folder at most 8 MiB', () {
    var total = 0;
    var largest = 0;
    var largestPath = '';
    final problems = <String>[];
    for (final entity in Directory(_root).listSync(recursive: true)) {
      if (entity is! File) continue;
      final size = entity.lengthSync();
      total += size;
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
    if (total > _maxFolder) {
      problems.add('the folder is $total bytes, over $_maxFolder');
    }
    print(
      'compat fixtures: $total bytes in total; largest pack $largest bytes '
      '($largestPath)',
    );
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  test('every web stack has a dump and a record for every seed it holds', () {
    final problems = <String>[];
    for (final tag in compatWebTagStacks.keys) {
      for (final stack in compatWebTagStacks[tag]!) {
        for (final seed in webStackSeeds[stack]!) {
          for (final ext in const ['idb.json.gz', 'json']) {
            final path = '$_root/$tag/$stack/seed_$seed.$ext';
            if (!File(path).existsSync()) problems.add('missing $path');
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
        if (row.tag != null) row.tag!,
    };
    final problems = <String>[];
    for (final tag in named) {
      final stacks = compatTagStacks[tag];
      if (stacks == null) {
        problems.add(
          '$tag is named by tool/formats.yaml but has no entry in '
          'compatTagStacks',
        );
        continue;
      }
      for (final stack in stacks) {
        for (final seed in stackSeeds[stack]!) {
          for (final ext in const ['cellarpack.gz', 'json']) {
            final path = '$_root/$tag/$stack/seed_$seed.$ext';
            if (!File(path).existsSync()) problems.add('missing $path');
          }
        }
      }
    }
    expect(problems, isEmpty, reason: problems.join('\n'));
  });
}
