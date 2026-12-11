import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

import '../harness/timeouts.dart';

/// `moveBucket` over a bucket of several pages, on the backend [create]
/// builds: the walk deletes the keys each page returned, and still every
/// object arrives in the other bucket exactly once, with its metadata, and
/// the source ends empty.
///
/// Platform-blind, so every runner calls it with the stacks it can build.
void runMoveBucketBattery(String label, StorageBackend Function() create) {
  group('moveBucket over a bucket of several pages — $label', () {
    const count = 230;
    String keyOf(int i) => 'k/${i % 5}/n$i';

    for (final prefix in <String?>[null, 'u']) {
      test(
        prefix == null ? 'without a key prefix' : 'under a key prefix',
        () async {
          final cellar = Cellar.withBackends(
            {'one': create(), 'two': create()},
            defaultBucket: 'one',
            keyPrefix: prefix,
          );
          await cellar.open();
          try {
            for (var i = 0; i < count; i++) {
              await cellar.write(
                keyOf(i),
                Uint8List.fromList([i % 256, i ~/ 256]),
                contentType: 'c/t',
                metadata: {'i': '$i'},
              );
            }

            await cellar.moveBucket(fromBucket: 'one', toBucket: 'two');

            expect(await cellar.listKeys('', bucket: 'one'), isEmpty);
            final moved = await cellar.listKeys('', bucket: 'two');
            expect(moved, hasLength(count));
            expect(moved.toSet(), hasLength(count));
            for (var i = 0; i < count; i++) {
              final key = keyOf(i);
              expect(await cellar.read(key, bucket: 'two'), [
                i % 256,
                i ~/ 256,
              ], reason: key);
              final info = (await cellar.head(key, bucket: 'two'))!;
              expect(info.metadata, {'i': '$i'}, reason: key);
              expect(info.contentType, 'c/t', reason: key);
            }
          } finally {
            await cellar.dispose();
          }
        },
        timeout: t(40),
      );
    }
  });
}
