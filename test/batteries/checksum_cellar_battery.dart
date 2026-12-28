/// `Cellar.verify` and the bucket's checksum flags, through the facade.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/part_stacks.dart';
import '../harness/timeouts.dart';

final Uint8List _data = Uint8List.fromList([
  for (var i = 0; i < 300; i++) (i * 7 + 3) % 251,
]);

/// A cellar over some buckets, and a way to damage one stored byte of an
/// object of one of them.
typedef ChecksumCellar = ({
  Cellar cellar,
  Future<void> Function(String bucket, String key) corrupt,
  Future<void> Function() dispose,
});

/// What the facade offers over backends the caller built.
void runChecksumCellarBattery() {
  group('Cellar.verify over built backends', () {
    PartStoreBackend chunked() =>
        partStoreBackend(partSize: 64, checksum: true);

    test('checks the default bucket and a named one', () async {
      final cellar = Cellar.withBackends({
        'main': chunked(),
        'other': chunked(),
      }, defaultBucket: 'main');
      await cellar.open();
      addTearDown(cellar.dispose);
      await cellar.write('a', _data);
      await cellar.write('b', _data, bucket: 'other');
      expect(await cellar.verify('a'), VerifyOutcome.verified);
      expect(await cellar.verify('b', bucket: 'other'), VerifyOutcome.verified);
    }, timeout: t(10));

    test('checks a key under the cellar\'s key prefix', () async {
      final cellar = Cellar.withBackends(
        {'main': chunked()},
        defaultBucket: 'main',
        keyPrefix: 'user/u1',
      );
      await cellar.open();
      addTearDown(cellar.dispose);
      await cellar.write('a', _data);
      expect(await cellar.verify('a'), VerifyOutcome.verified);
      await expectLater(
        cellar.verify('missing'),
        throwsA(isA<ObjectNotFoundError>()),
      );
    }, timeout: t(10));

    test('an object stored with no checksum is noChecksum', () async {
      final cellar = Cellar.withBackends({
        'main': partStoreBackend(partSize: 64),
      }, defaultBucket: 'main');
      await cellar.open();
      addTearDown(cellar.dispose);
      await cellar.write('a', _data);
      expect(await cellar.verify('a'), VerifyOutcome.noChecksum);
    }, timeout: t(10));

    test('a stack with no verifier is a CapabilityMissingError for the '
        'verifier that names the bucket', () async {
      final cellar = Cellar.withBackends({
        'main': InMemoryBackend(),
      }, defaultBucket: 'main');
      await cellar.open();
      addTearDown(cellar.dispose);
      await cellar.write('a', _data);
      await expectLater(
        cellar.verify('a'),
        throwsA(
          isA<CapabilityMissingError>()
              .having((e) => e.capability, 'capability', 'verifier')
              .having((e) => e.needed, 'needed', contains('"main"')),
        ),
      );
    }, timeout: t(10));
  });
}

/// A bucket with `BucketConfig(checksum: true, verifyReads: true)` end to end
/// on a real store: `create` builds a cellar over the buckets it is given.
void runChecksumCellarEndToEnd(
  String label,
  Future<ChecksumCellar> Function(Map<String, BucketConfig> buckets) create,
) {
  group('Cellar checksums over $label', () {
    late ChecksumCellar open;
    setUp(() async {
      open = await create({
        'default': const BucketConfig(checksum: true, verifyReads: true),
        'plain': const BucketConfig(),
      });
      await open.cellar.open();
      addTearDown(open.dispose);
    });

    test('an object is verified, read and streamed back intact', () async {
      final cellar = open.cellar;
      await cellar.write('a', _data, bucket: 'default');
      expect(
        await cellar.verify('a', bucket: 'default'),
        VerifyOutcome.verified,
      );
      expect(await cellar.read('a', bucket: 'default'), _data);
      final streamed = <int>[];
      await for (final chunk in cellar.readStream('a', bucket: 'default')) {
        streamed.addAll(chunk);
      }
      expect(streamed, _data);
    }, timeout: t(15));

    test('a changed byte is found by verify and by every whole read', () async {
      final cellar = open.cellar;
      await cellar.write('a', _data, bucket: 'default');
      await open.corrupt('default', 'a');
      await expectLater(
        cellar.verify('a', bucket: 'default'),
        throwsA(isA<CorruptedObjectError>()),
      );
      await expectLater(
        cellar.read('a', bucket: 'default'),
        throwsA(isA<CorruptedObjectError>()),
      );
      final streamed = <int>[];
      Object? error;
      try {
        await for (final chunk in cellar.readStream('a', bucket: 'default')) {
          streamed.addAll(chunk);
        }
      } on Object catch (e) {
        error = e;
      }
      expect(error, isA<CorruptedObjectError>());
      expect(streamed.length, _data.length, reason: 'the bytes came first');
    }, timeout: t(15));

    test('a bucket that asked for nothing checks nothing', () async {
      final cellar = open.cellar;
      await cellar.write('a', _data, bucket: 'plain');
      expect(
        await cellar.verify('a', bucket: 'plain'),
        VerifyOutcome.noChecksum,
      );
      await open.corrupt('plain', 'a');
      expect(await cellar.read('a', bucket: 'plain'), hasLength(_data.length));
    }, timeout: t(15));
  });
}
