// vm-only: makes small git repositories in a temp folder with dart:io.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../harness/timeouts.dart';
import 'fixture_freeze.dart';
import 'pack_manifest.dart';

/// The rule that freezes a committed fixture from its tag on, and the way the
/// guard learns that a tag exists, over real clones.
void main() {
  group('a change of a committed fixture', () {
    List<String> problems({
      List<String> deleted = const [],
      List<String> changed = const [],
      Map<String, TagState> tags = const {},
      Map<String, String> trees = const {},
      Map<String, String?> growth = const {},
    }) => appendOnlyProblems(
      root: 'fixtures',
      deleted: deleted,
      changed: changed,
      tagStateOf: (tag) => tags[tag]!,
      manifestGrowth: (path) => growth[path],
      treeInManifest: (tag) => trees[tag],
      headTree: 'head',
    );

    const soon = 'fixtures/v3.0.0/sealed/seed_0.cellarpack.gz';
    const old = 'fixtures/v2.0.0/sealed/seed_0.cellarpack.gz';

    test('passes before the tag, when the manifest names the lib/ of HEAD', () {
      expect(
        problems(
          changed: [soon],
          tags: {'v3.0.0': TagState.absent},
          trees: {'v3.0.0': 'head'},
        ),
        isEmpty,
      );
    });

    test('fails before the tag, when other code wrote the stores or none is '
        'named', () {
      for (final trees in [
        {'v3.0.0': 'other'},
        <String, String>{},
      ]) {
        expect(
          problems(
            changed: [soon],
            tags: {'v3.0.0': TagState.absent},
            trees: trees,
          ),
          [
            allOf(
              startsWith('$soon changed'),
              contains('TAG=v3.0.0'),
              contains('${trees['v3.0.0']}, not of HEAD'),
            ),
          ],
        );
      }
    });

    test('fails after the tag, also when the manifest names the lib/ of '
        'HEAD', () {
      expect(
        problems(
          changed: [old],
          tags: {'v2.0.0': TagState.exists},
          trees: {'v2.0.0': 'head'},
        ),
        ['$old changed, and v2.0.0 exists'],
      );
    });

    test('fails when nobody could say whether the tag exists', () {
      expect(
        problems(
          changed: [soon],
          tags: {'v3.0.0': TagState.unknown},
          trees: {'v3.0.0': 'head'},
        ),
        [contains('origin did not say whether v3.0.0 exists')],
      );
    });

    test('in the folder of one tag frees no folder of another', () {
      expect(
        problems(
          changed: [soon, old],
          tags: {'v3.0.0': TagState.absent, 'v2.0.0': TagState.exists},
          trees: {'v3.0.0': 'head', 'v2.0.0': 'head'},
        ),
        ['$old changed, and v2.0.0 exists'],
      );
    });

    test('that deletes it fails, before the tag too', () {
      expect(
        problems(
          deleted: [soon],
          tags: {'v3.0.0': TagState.absent},
          trees: {'v3.0.0': 'head'},
        ),
        ['$soon is deleted'],
      );
    });
  });

  group('the manifest of a tag that exists', () {
    const path = 'fixtures/v2.0.0/MANIFEST.json';
    final before = manifestText(
      tag: 'v2.0.0',
      commit: 'c' * 40,
      dartSdk: '3.14.0',
      host: 'macos-arm64',
      libTree: 't' * 40,
      hashes: const {'plain/a.gz': '11', 'sealed/a.gz': '22'},
    );
    const packs = {
      'encrypted/a.gz': '00',
      'plain/a.gz': '11',
      'sealed/a.gz': '22',
      'webPlain/a.gz': '33',
    };
    final grown = withNewRows(before, packs);

    List<String> guard(String after) => appendOnlyProblems(
      root: 'fixtures',
      deleted: const [],
      changed: const [path],
      tagStateOf: (_) => TagState.exists,
      manifestGrowth: (_) => manifestGrowthProblem(before, after),
      treeInManifest: (_) => 'head',
      headTree: 'head',
    );
    List<String> rows(String text, Map<String, String> hashes) =>
        manifestProblems(
          tag: 'v2.0.0',
          manifest: jsonDecode(text),
          hashes: hashes,
        );

    test('may gain rows, before, between and after the old ones', () {
      expect(guard(grown), isEmpty);
      expect(rows(grown, packs), isEmpty);
      final manifest = jsonDecode(grown) as Map<String, Object?>;
      expect((manifest['packs']! as Map).keys, packs.keys);
      expect(guard(before), isEmpty);
      expect(withNewRows(grown, packs), grown, reason: 'nothing is missing');
    });

    final refused = {
      'a changed hash in an old row': grown.replaceAll('"22"', '"23"'),
      'a removed row': withNewRows(
        before.replaceAll('    "plain/a.gz": "11",\n', ''),
        const {'sealed/a.gz': '22', 'webPlain/a.gz': '33'},
      ),
      'two old rows in another order': grown
          .replaceAll('"plain/a.gz": "11"', '"x"')
          .replaceAll('"sealed/a.gz": "22"', '"plain/a.gz": "11"')
          .replaceAll('"x"', '"sealed/a.gz": "22"'),
      'a changed field outside the rows': grown.replaceAll('3.14.0', '3.14.1'),
      'another tree': grown.replaceAll('t' * 40, 'u' * 40),
      'an added field': grown.replaceFirst('{\n', '{\n  "note": "x",\n'),
      'a removed field': grown.replaceAll('  "host": "macos-arm64",\n', ''),
      'an old row written twice, the second as it was': grown.replaceAll(
        '    "plain/a.gz": "11"',
        '    "plain/a.gz": "99",\n    "plain/a.gz": "11"',
      ),
      'other spacing': grown.replaceAll(': ', ':'),
      'text that is no JSON': '{',
    };
    for (final MapEntry(key: what, value: after) in refused.entries) {
      test('is refused with $what', () {
        expect(after, isNot(grown), reason: 'the sample changes something');
        expect(guard(after), [
          allOf(startsWith('$path changed ('), endsWith('and v2.0.0 exists')),
        ]);
      });
    }

    test('is refused with a new row that has no pack, or another hash than its '
        'pack', () {
      expect(rows(grown, {...packs}..remove('webPlain/a.gz')), [
        contains('webPlain/a.gz has a row in MANIFEST.json but no file'),
      ]);
      expect(rows(grown, {...packs, 'webPlain/a.gz': '34'}), [
        contains('webPlain/a.gz is 34, the manifest says 33'),
      ]);
    });

    test('is refused when a new pack has no row', () {
      expect(rows(before, packs), hasLength(2));
      expect(rows(before, packs), everyElement(contains('with no row')));
    });

    test('is not completed over a pack that changed', () {
      expect(
        () => withNewRows(before, {...packs, 'sealed/a.gz': '23'}),
        throwsStateError,
      );
      expect(
        () => withNewRows(before, {...packs}..remove('sealed/a.gz')),
        throwsStateError,
      );
    });

    test('that gained rows frees no other file of its folder', () {
      expect(
        appendOnlyProblems(
          root: 'fixtures',
          deleted: const [],
          changed: const [path, 'fixtures/v2.0.0/plain/a.gz'],
          tagStateOf: (_) => TagState.exists,
          manifestGrowth: (_) => null,
          treeInManifest: (_) => 'head',
          headTree: 'head',
        ),
        ['fixtures/v2.0.0/plain/a.gz changed, and v2.0.0 exists'],
      );
    });
  });

  group('whether a tag exists', () {
    late Directory temp;
    late String origin;
    late String clone;

    String git(String folder, List<String> args) {
      final result = Process.runSync('git', [
        '-c',
        'user.name=x',
        '-c',
        'user.email=x@x',
        '-c',
        'commit.gpgsign=false',
        '-c',
        'tag.gpgsign=false',
        ...args,
      ], workingDirectory: folder);
      if (result.exitCode != 0) fail('git $args: ${result.stderr}');
      return result.stdout as String;
    }

    setUp(() {
      temp = Directory.systemTemp.createTempSync('fixture_freeze_');
      origin = '${temp.path}/origin';
      clone = '${temp.path}/clone';
      Directory(origin).createSync();
      git(origin, ['init', '-q']);
      git(origin, ['commit', '-q', '--allow-empty', '-m', 'first']);
      git(origin, ['tag', 'v2.0.0']);
      git(temp.path, ['clone', '-q', origin, clone]);
    });
    tearDown(() => temp.deleteSync(recursive: true));

    test('a tag of origin exists, and one it lacks does not', () {
      expect(tagStateOf('v2.0.0', clone: clone), TagState.exists);
      expect(tagStateOf('v3.0.0', clone: clone), TagState.absent);
      expect(
        tagStateOf('v2.0', clone: clone),
        TagState.absent,
        reason: 'the start of a tag is no tag',
      );
    });

    test('a tag whose local copy is deleted, or was never fetched, '
        'exists', () {
      git(clone, ['tag', '-d', 'v2.0.0']);
      expect(git(clone, ['tag']), isEmpty);
      expect(tagStateOf('v2.0.0', clone: clone), TagState.exists);

      git(origin, ['tag', 'v2.1.0']);
      expect(git(clone, ['tag']), isEmpty);
      expect(tagStateOf('v2.1.0', clone: clone), TagState.exists);
    });

    test('a tag origin lacks exists when it is seen here, or a changelog calls '
        'it released', () {
      git(clone, ['tag', 'v3.0.0']);
      expect(tagStateOf('v3.0.0', clone: clone), TagState.exists);
      expect(
        tagStateOf('v4.0.0', clone: clone, released: {'v4.0.0'}),
        TagState.exists,
      );
    });

    test('with no origin to ask, nobody knows', () {
      git(clone, ['tag', '-d', 'v2.0.0']);
      Directory(origin).renameSync('${temp.path}/gone');
      expect(tagStateOf('v2.0.0', clone: clone), TagState.unknown);
      git(clone, ['remote', 'remove', 'origin']);
      expect(tagStateOf('v2.0.0', clone: clone), TagState.unknown);
    });
  }, timeout: t(20));
}
