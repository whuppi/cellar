// vm-only: reads the fixture folders with dart:io.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import '../../tool/compat/sealed/sealed_plan.dart' show sealedFixtureTags;
import 'pack_manifest.dart';

/// Each tag folder under test/fixtures/compat/ carries a MANIFEST.json: the
/// SHA-256 of every pack it holds. The guard recomputes every hash from the
/// files, so a pack changed after its row was written fails, and a pack with no
/// row fails. It reads the files, not git history, so it holds on any branch.
const _root = 'test/fixtures/compat';

/// The git tree of `lib/` at [ref], or null when there is no such ref.
String? _libTreeAt(String ref) {
  final result = Process.runSync('git', [
    'rev-parse',
    '--verify',
    '--quiet',
    '$ref:lib',
  ]);
  return result.exitCode == 0 ? (result.stdout as String).trim() : null;
}

void main() {
  test('every tag folder holds a manifest whose hashes match its packs', () {
    final tags = [
      for (final entity in Directory(_root).listSync())
        if (entity is Directory) entity.path.split('/').last,
    ]..sort();
    final problems = <String>[];
    var packs = 0;
    for (final tag in tags) {
      final tagDir = '$_root/$tag';
      final file = File('$tagDir/$manifestName');
      final manifest = file.existsSync()
          ? jsonDecode(file.readAsStringSync())
          : null;
      final hashes = packHashes(tagDir);
      packs += hashes.length;
      problems.addAll(
        manifestProblems(tag: tag, manifest: manifest, hashes: hashes),
      );
    }
    print('compat manifests: ${tags.length} tag folders, $packs packs hashed');
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  test('stores written before their tag were written by the code of the '
      'tag', () {
    final problems = <String>[];
    for (final entity in Directory(_root).listSync()) {
      final file = File('${entity.path}/$manifestName');
      if (!file.existsSync()) continue;
      final tag = entity.path.split('/').last;
      final problem = libTreeProblem(
        tag: tag,
        manifest: jsonDecode(file.readAsStringSync()) as Map<String, Object?>,
        mustName: sealedFixtureTags.contains(tag),
        tagTree: _libTreeAt('refs/tags/$tag'),
        headTree: _libTreeAt('HEAD')!,
      );
      if (problem != null) problems.add(problem);
    }
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  group('red samples', () {
    Uint8List bytes(String text) => Uint8List.fromList(utf8.encode(text));
    final good = sha256Hex(bytes('pack'));
    final manifest = <String, Object?>{
      'tag': 'v9.9.9',
      'commit': 'a' * 40,
      'dartSdk': '3.12.2',
      'host': 'unknown',
      'packs': {'plain/seed_1.cellarpack.gz': good},
    };

    test('the SHA-256 of a known input is the standard digest', () {
      expect(
        sha256Hex(bytes('abc')),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      expect(
        sha256Hex(const []),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
    });

    test('a manifest whose pack matches its row has no problem', () {
      expect(
        manifestProblems(
          tag: 'v9.9.9',
          manifest: manifest,
          hashes: {'plain/seed_1.cellarpack.gz': good},
        ),
        isEmpty,
      );
    });

    test('one byte changed in a pack fails naming the pack', () {
      final changed = sha256Hex(bytes('pacj'));
      final problems = manifestProblems(
        tag: 'v9.9.9',
        manifest: manifest,
        hashes: {'plain/seed_1.cellarpack.gz': changed},
      );
      expect(problems, hasLength(1));
      expect(
        problems.single,
        contains('v9.9.9/plain/seed_1.cellarpack.gz is $changed'),
      );
    });

    test('a pack with no row fails', () {
      final problems = manifestProblems(
        tag: 'v9.9.9',
        manifest: manifest,
        hashes: {
          'plain/seed_1.cellarpack.gz': good,
          'plain/seed_2.cellarpack.gz': good,
        },
      );
      expect(problems, [
        'v9.9.9/plain/seed_2.cellarpack.gz is a pack with no row in $manifestName',
      ]);
    });

    test('a row with no file fails', () {
      final problems = manifestProblems(
        tag: 'v9.9.9',
        manifest: manifest,
        hashes: const {},
      );
      expect(problems, hasLength(1));
      expect(problems.single, contains('has a row in'));
    });

    String? treeProblem({
      Object? wrote = 'aaa',
      bool mustName = true,
      String? tagTree,
      String headTree = 'aaa',
    }) => libTreeProblem(
      tag: 'v9.9.9',
      manifest: {...manifest, libTreeField: ?wrote},
      mustName: mustName,
      tagTree: tagTree,
      headTree: headTree,
    );

    test('stores written by the lib/ of the tag, or of HEAD while there is no '
        'tag, have no problem', () {
      expect(treeProblem(), isNull);
      expect(treeProblem(tagTree: 'aaa', headTree: 'later'), isNull);
      expect(treeProblem(wrote: null, mustName: false), isNull);
    });

    test('stores that another lib/ wrote fail', () {
      expect(
        treeProblem(tagTree: 'bbb'),
        allOf(contains('v9.9.9 is tree bbb'), contains('tree aaa')),
      );
      expect(
        treeProblem(headTree: 'ccc'),
        allOf(contains('lib/ is tree ccc'), contains('TAG=v9.9.9')),
      );
    });

    test('stores of sealed objects whose manifest names no tree fail', () {
      expect(treeProblem(wrote: null), contains('has no $libTreeField'));
    });

    test('the manifest text names the tree only where one is given', () {
      String text(String? tree) => manifestText(
        tag: 'v9.9.9',
        commit: 'a' * 40,
        dartSdk: '3.12.2',
        host: 'unknown',
        hashes: {'plain/seed_1.cellarpack.gz': good},
        libTree: tree,
      );
      expect(jsonDecode(text(null)), manifest);
      expect(jsonDecode(text('aaa')), {...manifest, libTreeField: 'aaa'});
    });

    test('a tag folder with no manifest fails', () {
      expect(
        manifestProblems(tag: 'v9.9.9', manifest: null, hashes: const {}),
        ['v9.9.9 has no $manifestName: write one with its packs and hashes'],
      );
    });
  });
}
