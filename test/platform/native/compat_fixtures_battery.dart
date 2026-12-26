// vm-only: the committed compat fixtures under test/fixtures/compat/. Each is a store
// a release's real code wrote (tool/compat/make_fixtures.dart), kept in the tree.
// Today's code reads it on every run, with no old code, no tag and no network.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    show pathOf;
import 'package:cellar/src/contract/errors.dart' show InvalidKeyError;
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show ChunkedBackendUpgrade, chunkedBackendUpgradeDrained;
import 'package:test/test.dart';

import '../../../tool/compat/core/pack.dart' show packPathOf;
import '../../../tool/compat/api_2/adapter.dart';
import '../../../tool/compat/core/dump.dart';
import '../../../tool/compat/core/fixture_plan.dart';
import '../../../tool/compat/core/fixture_stacks.dart';
import '../../../tool/compat/core/model.dart';
import '../../../tool/compat/core/ops.dart';
import '../../../tool/compat/core/run.dart';
import '../../../tool/compat/known_defects_of.dart';
import '../../../tool/compat/native/pack_io.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import 'compat_today_cellar.dart';

const String _fixtureRoot = 'test/fixtures/compat';

/// The marker of a temp entry a 1.0.0 streamed write leaves, `<key>.cellar_write.<hex>`.
const String _tempMarker = '.cellar_write.';

/// The chunk layer's old records: a manifest, its meta file and a chunk.
final RegExp _oldLayoutRecord = RegExp(
  r'(__manifest(\.meta\.json)?|__g\d+__c\d+)$',
);

/// The on-disk names of the objects that hold old-layout records under [bucket],
/// without a temp entry.
Set<String> _oldLayoutKeys(String bucket) => {
  for (final entity in Directory(bucket).listSync(recursive: true))
    if (entity is File &&
        !entity.path.contains(_tempMarker) &&
        _oldLayoutRecord.hasMatch(_relativeTo(bucket, entity.path)))
      _relativeTo(bucket, entity.path).replaceFirst(_oldLayoutRecord, ''),
};

String _relativeTo(String bucket, String path) =>
    path.substring(bucket.length + 1).replaceAll(r'\', '/');

/// Whether [name] lies above or below another name in [visible], so the drain
/// cannot move it.
bool _hasNameConflict(String name, Set<String> visible) => visible.any(
  (other) =>
      other != name &&
      (other.startsWith('$name/') || name.startsWith('$other/')),
);

/// Checks the committed fixture of [tag] under [stack] for [seed]: the release's
/// own answers and dump agree with the table the release follows; today's code
/// opens the unpacked store with the same dump; its temp entries are refused as
/// keys and removed by the sweep; and the ops that follow agree with the model.
Future<void> _checkFixture(String tag, String stack, int seed) async {
  final dir = '$_fixtureRoot/$tag/$stack';
  final record = jsonDecode(
    File('$dir/seed_$seed.json').readAsStringSync(),
  ) as Map<String, Object?>;
  final gz = Uint8List.fromList(
    File('$dir/seed_$seed.cellarpack.gz').readAsBytesSync(),
  );
  final ops = generateOps(
    seed,
    fixtureTotalOps,
    mix: opMixOf(compatTags[tag]!.api, stack, seed),
  );
  final model = ModelStore(defects: knownDefectsOf(tag, stack));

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
          packPathOf(entity.path, folder: bucket),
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

    // A temp entry the release left is no object: today refuses its name, or,
    // where the key's own file would have another name, finds nothing.
    for (final name in temps) {
      for (final (what, call) in [
        ('head', () => today.head(name)),
        ('read', () => today.read(name)),
      ]) {
        Object? answer;
        try {
          answer = await call();
        } on InvalidKeyError {
          answer = null;
        }
        expect(
          answer,
          isNull,
          reason: '$tag $stack seed $seed: $what of the temp entry $name',
        );
      }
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

    // A key above or below another key keeps an object in the old layout for as
    // long as both exist, and the drain looks again at the next open. So the
    // store is opened once more, its drain runs to its end, and then only an
    // object that still has such a neighbour is in the old layout.
    await dispose?.call();
    final (again, againBackends) = todayCellar(stack, folder);
    await again.open();
    final reopened = CellarCompatStore(again);
    dispose = () async {
      dispose = null;
      await reopened.dispose();
      for (final backend in againBackends) {
        await backend.dispose();
      }
    };
    for (final backend in againBackends) {
      if (backend is ChunkedBackendUpgrade) {
        await chunkedBackendUpgradeDrained(backend);
      }
    }
    expect(
      await StoreDump.of(reopened),
      StoreDump.ofModel(todayModel),
      reason: '$tag $stack seed $seed: the dump after another open differs',
    );
    final visible = {
      for (final key in await reopened.listKeys('')) pathOf(key).join('/'),
    };
    final leftovers = [
      for (final key in _oldLayoutKeys(bucket))
        if (!_hasNameConflict(key, visible)) key,
    ];
    expect(
      leftovers,
      isEmpty,
      reason:
          '$tag $stack seed $seed: old-layout records left after the drain for '
          'keys with no name conflict: $leftovers',
    );

    await dispose?.call();
    for (final name in temps) {
      if (_mayStay(bucket, name)) continue;
      expect(
        File('$bucket/$name').existsSync(),
        isFalse,
        reason: '$tag $stack seed $seed: today kept the temp entry $name',
      );
    }
  } finally {
    await dispose?.call();
    root.deleteSync(recursive: true);
  }
}

/// Whether the sweep may leave the write temp [name] of 1.0.0 in [bucket]. On
/// Windows 1.0.0 deleted the object before the rename, so a temp with no object
/// at its key can be the only copy of the bytes.
bool _mayStay(String bucket, String name) =>
    Platform.isWindows &&
    !File('$bucket/${name.split(_tempMarker).first}').existsSync();

/// The stacks whose committed fixtures the battery checks.
const Set<String> _checkedStacks = {
  'partStore',
  'plain',
  'encrypted',
  'chunked',
  'chunked64',
  'chunkedEncrypted',
};

/// The bytes of every object file under [folder], by path. Bar the encryption
/// mark the layer's opening writes beside the objects, and the file system's own
/// `.cellar/` records, which are not objects.
Future<Map<String, List<int>>> _filesUnder(String folder) async {
  final files = <String, List<int>>{};
  await for (final entity in Directory(folder).list(recursive: true)) {
    if (entity is! File) continue;
    final path = entity.path.substring(folder.length).replaceAll(r'\', '/');
    if (path.contains('cellar-state-encrypted')) continue;
    if (path.contains('/.cellar/')) continue;
    files[path] = await entity.readAsBytes();
  }
  return files;
}

/// The encrypted 1.0.0 fixture: opened, every object read and disposed, every
/// object's record stays byte for byte as the release wrote it, and only the
/// temps of writes the release never finished are gone. The chunked
/// encrypted fixture is not here: its old chunk layout is drained on open, and
/// that drain (the chunk layer's) rewrites the records.
void _registerEncryptedFixtureRecordsTests() {
  for (final stack in const ['encrypted']) {
    test('the 1.0.0 $stack fixture: opening, reading every object and disposing '
        'leave every record byte for byte', () async {
      final seed = seedsOf('v1.0.0', stack).first;
      final gz = Uint8List.fromList(
        File('$_fixtureRoot/v1.0.0/$stack/seed_$seed.cellarpack.gz')
            .readAsBytesSync(),
      );
      final root = await makeTempDir('compat_records_');
      addTearDown(() => root.delete(recursive: true));
      final folder = '${root.path}/store';
      await unpackInto(gz, folder);
      final before = await _filesUnder(folder);

      final (cellar, backends) = todayCellar(stack, folder);
      await cellar.open();
      final today = CellarCompatStore(cellar);
      await StoreDump.of(today);
      await today.dispose();
      for (final backend in backends) {
        await backend.dispose();
      }

      final after = await _filesUnder(folder);
      before.removeWhere(
        (path, _) => path.contains(_tempMarker) && !_mayStay(folder, path),
      );
      expect(
        after.keys.toSet(),
        before.keys.toSet(),
        reason:
            '$stack seed $seed: gone ${before.keys.toSet().difference(after.keys.toSet())}, '
            'new ${after.keys.toSet().difference(before.keys.toSet())}',
      );
      for (final path in before.keys) {
        expect(
          after[path],
          before[path],
          reason: '$stack seed $seed: the record $path changed',
        );
      }
    });
  }
}

void registerCompatFixturesTests() {
  _registerEncryptedFixtureRecordsTests();
  group('committed compat fixtures: a release wrote it, today reads it', () {
    for (final tag in compatTagStacks.keys) {
      for (final stack in compatTagStacks[tag]!.where(
        _checkedStacks.contains,
      )) {
        for (final seed in seedsOf(tag, stack)) {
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
