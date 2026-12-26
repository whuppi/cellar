// vm-only: makes small git repositories in a temp folder with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

import '../harness/timeouts.dart';
import 'fixture_freeze.dart';

/// The rule that freezes a committed fixture from its tag on, and the way the
/// guard learns that a tag exists, over real clones.
void main() {
  group('a change of a committed fixture', () {
    List<String> problems({
      List<String> deleted = const [],
      List<String> changed = const [],
      Map<String, TagState> tags = const {},
      Map<String, String> trees = const {},
    }) => appendOnlyProblems(
      root: 'fixtures',
      deleted: deleted,
      changed: changed,
      tagStateOf: (tag) => tags[tag]!,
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
