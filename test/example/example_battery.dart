// vm-only: the showcase writes to a real directory through Cellar.withBackends.
//
// Runs the pub.dev showcase (example/main.dart) and pins its output — every
// claim on the Example tab stays proven. When the showcase gains a section,
// pin its lines here in the same commit.

import 'package:test/test.dart';

import '../../example/main.dart';

void registerExampleTests() {
  late List<String> output;
  late Map<String, String> lines;

  setUpAll(() async {
    output = await runShowcase();
    lines = {
      for (final line in output)
        line.substring(0, line.indexOf(': ')): line.substring(
          line.indexOf(': ') + 2,
        ),
    };
  });

  test('showcase covers every section with unique labels', () {
    expect(
      lines.keys,
      hasLength(output.length),
      reason: 'duplicate showcase labels would hide a pinned line',
    );
    expect(output, hasLength(35));
  });

  test('store — write, head, copy, list, deletePrefix', () {
    expect(lines['store.copied'], 'Quarterly numbers');
    expect(lines['store.size'], '17');
    expect(lines['store.contentType'], 'text/plain');
    expect(lines['store.metadata'], 'export/2');
    expect(lines['store.listed'], 'docs/report,docs/report_backup');
    expect(lines['store.afterDeletePrefix'], '0');
  });

  test('stream — range reads and constant-memory streaming', () {
    expect(lines['stream.range'], '[250, 0, 1, 2]');
    expect(lines['stream.bytes'], '65536');
    expect(lines['stream.size'], '65536');
  });

  test('buckets — lifecycle eviction and clearBucket', () {
    expect(lines['buckets.evicted'], 'true');
    expect(lines['buckets.cleared'], 'true');
    expect(lines['buckets.mainSurvives'], 'true');
  });

  test('scope — keys are scope-relative, stored under the prefix', () {
    expect(lines['scope.scoped'], 'photos/cat');
    expect(lines['scope.stored'], 'user/ada/photos/cat');
  });

  test('watch — a write and a prefix delete are announced', () {
    expect(lines['watch.events'], '2');
    expect(lines['watch.key'], 'avatars/ada');
    expect(lines['watch.keyTouches'], 'true');
    expect(lines['watch.prefix'], 'avatars/');
  });

  test('encrypt — a sealed object, one chunk of a large one, and a download '
      'that plays before it ends', () {
    expect(lines['encrypt.read'], 'Dear diary');
    expect(lines['encrypt.size'], '10');
    expect(lines['encrypt.stored'], '42');
    expect(lines['encrypt.range'], '[212, 213, 214, 215]');
    expect(lines['encrypt.played'], 'beginning, middle, end');
    expect(lines['encrypt.otherKey'], 'EncryptionKeyRejectedError');
  });

  test('materialize — a real file for non-Dart code', () {
    expect(lines['materialize.exists'], 'true');
    expect(lines['materialize.contents'], 'weights');
  });

  test('volumes — made, listed, sized and deleted by cellar, never an '
      'object', () {
    expect(lines['volume.form'], 'VolumeDirectory');
    expect(lines['volume.listed'], 'profiles/ada');
    expect(lines['volume.size'], '4');
    expect(lines['volume.objects'], '0');
    expect(lines['volume.deleted'], 'true');
  });

  test('backend — a hand-built chunked stack under a key prefix', () {
    expect(lines['backend.size'], '3000');
    expect(lines['backend.keys'], 'blob');
  });

  test('errors — typed and sealed', () {
    expect(lines['errors.missing'], 'ObjectNotFoundError');
    expect(lines['errors.badKey'], 'InvalidKeyError');
  });
}
