/// A store of sealed objects as a release leaves it, opened by today's code:
/// every object of the plan (`tool/compat/sealed/sealed_plan.dart`) answers its
/// bytes, its ranges and its facts, and stays as it was stored. Platform-blind:
/// a runner opens the store.
library;

import 'dart:async';

import 'package:cellar/backend.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_grant.dart';
import 'package:cellar/src/rules/reserved_metadata.dart' show metaSeal;
import 'package:test/test.dart';

import '../../tool/compat/sealed/sealed_plan.dart';
import '../harness/timeouts.dart';

/// Checks a store of the plan that [open] opens; [close] releases it.
void runSealedFixtureBattery(
  String label,
  Future<StorageBackend> Function() open, {
  FutureOr<void> Function()? close,
}) {
  group('a committed store of sealed objects — $label', () {
    late StorageBackend store;
    late EncryptedBackend layer;

    setUp(() async {
      store = await open();
      layer = sealedPlanLayer(store);
    });
    tearDown(() async {
      await store.dispose();
      await close?.call();
    });

    test('holds the objects of the plan and no other', () async {
      final listed = await layer.walk('', withInfo: true).toList();
      expect(
        {for (final entry in listed) entry.key: entry.info?.size},
        {for (final object in sealedPlan) object.key: object.size},
      );
    }, timeout: t(30));

    for (final object in sealedPlan) {
      test('${object.key} reads whole, as a stream and by range', () async {
        final plain = object.plaintext;
        expect(await layer.read(object.key), plain);
        final streamed = <int>[];
        await layer.readStream(object.key).forEach(streamed.addAll);
        expect(streamed, plain);
        for (final (start, length) in [
          (0, 1),
          (sealedChunkSize - 1, 2),
          (2 * sealedChunkSize - 3, 7),
          (object.size - 1, 5),
          (object.size, 1),
        ]) {
          if (start < 0) continue;
          final end = (start + length).clamp(0, object.size);
          expect(
            await layer.readRange(object.key, start: start, length: length),
            start < end ? plain.sublist(start, end) : isEmpty,
            reason: '$length bytes from $start',
          );
        }
      }, timeout: t(30));

      test('${object.key} answers its facts, and its record names the '
          'seal', () async {
        final info = (await layer.head(object.key))!;
        expect(info.size, object.size);
        expect(info.encrypted, isTrue);
        expect(info.contentType, object.contentType);
        expect(info.metadata, object.metadata);

        final raw = (await store.head(object.key))!;
        expect(raw.metadata.keys, {...object.metadata.keys, metaSeal});
        final entry = SealEntry.of(raw.metadata)!;
        expect(entry.runs.isNotEmpty, object.hasRuns);
        expect(entry.grant.wrappingKeyId, 'k1');
        // One tag for each chunk, and the end mark.
        final chunks = (object.size + sealedChunkSize - 1) ~/ sealedChunkSize;
        expect(raw.size, object.size + 16 * (chunks + 1));
      }, timeout: t(30));
    }

    test('an object moves, a run table with it, and reads the same', () async {
      for (final object in sealedPlan) {
        await layer.capabilities.mover!.move(object.key, 'to/${object.size}');
        expect(await layer.read('to/${object.size}'), object.plaintext);
        final raw = (await store.head('to/${object.size}'))!;
        expect(SealEntry.of(raw.metadata)!.runs.isNotEmpty, object.hasRuns);
      }
    }, timeout: t(30));

    test('none of them opens under another bucket name', () async {
      final other = EncryptedBackend(
        inner: store,
        bucket: 'another-bucket',
        encryption: sealedPlanEncryption(),
      );
      for (final object in sealedPlan) {
        await expectLater(
          other.read(object.key),
          throwsA(isA<EncryptionKeyRejectedError>()),
          reason: object.key,
        );
      }
    }, timeout: t(30));
  });
}
