// vm-only: unpacks the committed stores with dart:io.

/// The committed 1.0.0 stores of the chunk stacks, for a test to unpack. The
/// expected objects come from the release's own answers: the model replays the
/// seed's first ops, and its dump must equal the dump the release recorded.
///
/// A test names the case it needs; the helper checks the seed still holds it, so
/// a test cannot go quiet when a seed changes.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import '../../tool/compat/api_1/known_defects.dart';
import '../../tool/compat/core/dump.dart';
import '../../tool/compat/core/fixture_plan.dart';
import '../../tool/compat/core/fixture_stacks.dart';
import '../../tool/compat/core/model.dart';
import '../../tool/compat/core/ops.dart';
import '../../tool/compat/native/pack_io.dart';
import 'fixture_law.dart';
import 'sha256.dart';
import 'temp_dir.dart';

const String _committedRoot = 'test/fixtures/compat/v1.0.0';

/// The objects of seed [seed] of [stack] after the release's ops. [holds] names
/// the case the caller needs and [check] must find it in the objects.
List<ExpectedObject> committedObjects(
  String stack,
  int seed, {
  required String holds,
  required bool Function(List<ExpectedObject> objects) check,
}) {
  final record = jsonDecode(
    File('$_committedRoot/$stack/seed_$seed.json').readAsStringSync(),
  ) as Map<String, Object?>;
  final ops = generateOps(seed, fixtureTotalOps, mix: opMixOf(1, stack, seed));
  final model = ModelStore(defects: api1KnownDefectsFor(stack));
  for (var i = 0; i < fixtureReleaseOps; i++) {
    model.apply(ops[i]);
  }
  expect(
    StoreDump.ofModel(model),
    record['dump'],
    reason: '$stack seed $seed: the replay differs from the recorded dump',
  );
  final objects = <ExpectedObject>[];
  for (final key in model.keys) {
    if (model.unreadableError(key) != null) {
      throw StateError('$stack seed $seed: $key does not read');
    }
    final object = model.object(key)!;
    objects.add(
      ExpectedObject(
        key: key,
        size: object.bytes.length,
        sha256: sha256Hex(object.bytes),
        contentType: object.contentType,
        metadata: object.metadata,
      ),
    );
  }
  expect(
    check(objects),
    isTrue,
    reason: '$stack seed $seed no longer holds: $holds',
  );
  return objects;
}

/// Unpacks seed [seed] of [stack] into a temp folder the test deletes, and
/// returns its bucket folder, which a `FileSystemBackend` opens.
Future<String> committedBucket(String stack, int seed) async {
  final gz = Uint8List.fromList(
    File('$_committedRoot/$stack/seed_$seed.cellarpack.gz').readAsBytesSync(),
  );
  final root = await makeTempDir('cellar_committed_$stack');
  addTearDown(() => root.delete(recursive: true));
  await unpackInto(gz, root.path);
  return '${root.path}/default';
}
