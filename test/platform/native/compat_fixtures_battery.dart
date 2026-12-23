// vm-only: the committed compat fixtures under test/fixtures/compat/. Each is a store
// a release's real code wrote (tool/compat/make_fixtures.dart), kept in the tree.
// Today's code reads it on every run, with no old code, no tag and no network.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/core/errors.dart' show InvalidKeyError;
import 'package:test/test.dart';

import '../../../tool/compat/api_1/known_defects.dart';
import '../../../tool/compat/api_2/adapter.dart';
import '../../../tool/compat/core/dump.dart';
import '../../../tool/compat/core/fixture_plan.dart';
import '../../../tool/compat/core/fixture_stacks.dart';
import '../../../tool/compat/core/model.dart';
import '../../../tool/compat/core/ops.dart';
import '../../../tool/compat/core/run.dart';
import '../../../tool/compat/native/pack_io.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import 'compat_today_cellar.dart';

const String _fixtureRoot = 'test/fixtures/compat';

/// The marker of a temp entry a 1.0.0 streamed write leaves, `<key>.cellar_write.<hex>`.
const String _tempMarker = '.cellar_write.';

/// Checks the committed fixture of [tag] under [stack] for [seed]: the release's
/// own answers and dump agree with the table the release follows; today's code
/// opens the unpacked store with the same dump; its temp entries are refused and
/// stay on disk; and the ops that follow agree with the model.
Future<void> _checkFixture(String tag, String stack, int seed) async {
  final dir = '$_fixtureRoot/$tag/$stack';
  final record = jsonDecode(
    File('$dir/seed_$seed.json').readAsStringSync(),
  ) as Map<String, Object?>;
  final gz = Uint8List.fromList(
    File('$dir/seed_$seed.cellarpack.gz').readAsBytesSync(),
  );
  final ops = generateOps(seed, fixtureTotalOps, mix: opMixOfSeed(seed));
  final model = ModelStore(defects: api1KnownDefectsFor(stack));

  // The release's answers and dump, through the table it follows.
  final answers = (record['answers']! as List<Object?>)
      .cast<Map<String, Object?>>();
  expect(answers, hasLength(fixtureReleaseOps));
  for (var i = 0; i < fixtureReleaseOps; i++) {
    final expected = model.apply(ops[i]);
    final recorded = answers[i]['text']! as String;
    // A read's text names its size and two hashes; the bytes are in the pack.
    expect(
      recorded,
      expected.text,
      reason:
          '$tag $stack seed $seed, op $i (${ops[i].describe()}): expected '
          '${expected.text}, the release recorded $recorded',
    );
  }
  expect(
    record['dump'],
    StoreDump.ofModel(model),
    reason: '$tag $stack seed $seed: the recorded dump differs from the table',
  );

  final root = await makeTempDir('compat_fixture_');
  // Disposed on every way out: a system that keeps an open file from being
  // deleted would else hide the failure behind the clean-up's own.
  Future<void> Function()? dispose;
  try {
    final folder = '${root.path}/store';
    await unpackInto(gz, folder);
    // The temp entries the release left, read before today opens the folder:
    // an open that drains starts writing temps of its own.
    final bucket = '$folder/default';
    final temps = [
      for (final entity in Directory(bucket).listSync(recursive: true))
        if (entity is File && entity.path.contains(_tempMarker))
          entity.path.substring(bucket.length + 1),
    ];
    final (cellar, backends) = todayCellar(stack, folder);
    await cellar.open();
    final today = CellarCompatStore(cellar);
    dispose = () async {
      dispose = null;
      await today.dispose();
      for (final backend in backends) {
        await backend.dispose();
      }
    };

    // Today reads what the release left as the table says it reads: a key the
    // release could not read reads as it does through the table's model.
    final todayModel = ModelStore.continuing(model);
    expect(
      await StoreDump.of(today),
      StoreDump.ofModel(todayModel),
      reason: '$tag $stack seed $seed: today opens a different dump',
    );

    // A temp entry the release left is no key: today refuses it, and leaves it.
    for (final name in temps) {
      await expectLater(
        () async => today.head(name),
        throwsA(isA<InvalidKeyError>()),
        reason: '$tag $stack seed $seed: head of the temp entry $name',
      );
      await expectLater(
        () async => today.read(name),
        throwsA(isA<InvalidKeyError>()),
        reason: '$tag $stack seed $seed: read of the temp entry $name',
      );
    }

    for (var i = fixtureReleaseOps; i < fixtureTotalOps; i++) {
      final expected = todayModel.apply(ops[i]);
      final actual = await runOne(today, ops[i]);
      expect(
        expected.matches(actual),
        isTrue,
        reason:
            '$tag $stack seed $seed, op $i (${ops[i].describe()}): expected '
            '${expected.text}, today answered ${actual.text}',
      );
    }
    expect(
      await StoreDump.of(today),
      StoreDump.ofModel(todayModel),
      reason: '$tag $stack seed $seed: the final dump differs',
    );

    await dispose?.call();
    for (final name in temps) {
      expect(
        File('$bucket/$name').existsSync(),
        isTrue,
        reason: '$tag $stack seed $seed: today removed the temp entry $name',
      );
    }
  } finally {
    await dispose?.call();
    root.deleteSync(recursive: true);
  }
}

/// The stacks whose committed fixtures the battery checks.
const Set<String> _checkedStacks = {
  'plain',
  'encrypted',
  'chunked',
  'chunked64',
  'chunkedEncrypted',
};

void registerCompatFixturesTests() {
  group('committed compat fixtures: a release wrote it, today reads it', () {
    for (final tag in compatTagStacks.keys) {
      for (final stack in compatTagStacks[tag]!.where(
        _checkedStacks.contains,
      )) {
        for (final seed in stackSeeds[stack]!) {
          test(
            '$tag $stack seed $seed: the release wrote ops 0 to '
            '${fixtureReleaseOps - 1}, today reads them and continues to '
            '${fixtureTotalOps - 1}',
            () => _checkFixture(tag, stack, seed),
            timeout: t(60),
          );
        }
      }
    }
  });
}
