import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../harness/no_etags_backend.dart';
import '../harness/timeouts.dart';

/// `moveBucket` over a bucket of several pages, on the backend [create]
/// builds: the walk deletes the keys each page returned, and still every
/// object arrives in the other bucket exactly once, with its metadata, and
/// the source ends empty.
///
/// Platform-blind, so every runner calls it with the stacks it can build.
void runMoveBucketBattery(
  String label,
  StorageBackend Function(String bucket) create,
) {
  group('moveBucket over a bucket of several pages — $label', () {
    const count = 230;
    String keyOf(int i) => 'k/${i % 5}/n$i';

    for (final prefix in <String?>[null, 'u']) {
      test(
        prefix == null ? 'without a key prefix' : 'under a key prefix',
        () async {
          final cellar = Cellar.withBackends(
            {'one': create('one'), 'two': create('two')},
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

    test('a write that lands on a source key inside its delete is kept, and the call throws', () async {
      final source = _WriteDuringDelete(
        create('one'),
        'k/0',
        Uint8List.fromList([9]),
      );
      final cellar = Cellar.withBackends({
        'one': source,
        'two': create('two'),
      }, defaultBucket: 'one');
      await cellar.open();
      try {
        await cellar.write('k/0', Uint8List.fromList([1]));
        await expectLater(
          cellar.moveBucket(fromBucket: 'one', toBucket: 'two'),
          throwsA(isA<PreconditionFailedError>()),
        );
        expect(await cellar.read('k/0', bucket: 'one'), [9]);
        expect(await cellar.read('k/0', bucket: 'two'), [1]);
      } finally {
        await cellar.dispose();
      }
    }, timeout: t(40));

    test('from a bucket with no etags, a write on a source key after its copy '
        'is not lost: the copy is made again', () async {
      final store = create('one');
      final target = NoEtagsBackend(create('two'));
      final cellar = Cellar.withBackends({
        'one': NoEtagsBackend(store),
        'two': target,
      }, defaultBucket: 'one');
      await cellar.open();
      try {
        await cellar.write('k', Uint8List.fromList([1]));
        target.afterWrite = () => store.write('k', Uint8List.fromList([9, 9]));
        await cellar.move('k', 'k', toBucket: 'two');
        expect(await cellar.exists('k', bucket: 'one'), isFalse);
        expect(await cellar.read('k', bucket: 'two'), [9, 9]);
      } finally {
        await cellar.dispose();
      }
    }, timeout: t(40));

    test('from a bucket with no etags, a write on a source key right before '
        'its delete is kept, and the call throws', () async {
      final store = create('one');
      final source = NoEtagsBackend(store);
      final cellar = Cellar.withBackends({
        'one': source,
        'two': create('two'),
      }, defaultBucket: 'one');
      await cellar.open();
      try {
        await cellar.write('k', Uint8List.fromList([1]));
        // The copy looks three times: before the body, at its end, and after
        // the commit.
        var looks = 0;
        source.afterHead = () async {
          if (++looks == 3) await store.write('k', Uint8List.fromList([9, 9]));
        };
        await expectLater(
          cellar.move('k', 'k', toBucket: 'two'),
          throwsA(
            isA<PreconditionFailedError>().having((e) => e.key, 'key', 'k'),
          ),
        );
        expect(await cellar.read('k', bucket: 'one'), [9, 9]);
        expect(await cellar.read('k', bucket: 'two'), [1]);
      } finally {
        await cellar.dispose();
      }
    }, timeout: t(40));

    test('from a bucket with no etags, the bytes and the metadata of a copy '
        'are of one version', () async {
      final store = create('one');
      final source = NoEtagsBackend(store);
      final cellar = Cellar.withBackends({
        'one': source,
        'two': create('two'),
      }, defaultBucket: 'one');
      await cellar.open();
      try {
        await cellar.write(
          'k',
          Uint8List.fromList([1]),
          metadata: const {'n': '1'},
        );
        source.beforeBody = () => store.write(
          'k',
          Uint8List.fromList([2, 2]),
          const WriteOptions(metadata: {'n': '2'}),
        );
        await cellar.copy('k', 'k', toBucket: 'two');
        expect(await cellar.read('k', bucket: 'two'), [2, 2]);
        expect((await cellar.head('k', bucket: 'two'))!.metadata, {'n': '2'});
      } finally {
        await cellar.dispose();
      }
    }, timeout: t(40));

    test('a move into another bucket keeps each object\'s age', () async {
      final cellar = Cellar.withBackends(
        {'one': create('one'), 'two': create('two')},
        defaultBucket: 'one',
        lifecycles: {
          'one': const Lifecycle(maxAge: Duration(days: 30)),
          'two': const Lifecycle(maxAge: Duration(days: 30)),
        },
      );
      await cellar.open();
      try {
        await cellar.write('k/0', Uint8List.fromList([1]));
        final before = (await cellar.head('k/0', bucket: 'one'))!.agedFrom;
        expect(before, isNotNull);
        await cellar.moveBucket(fromBucket: 'one', toBucket: 'two');
        expect((await cellar.head('k/0', bucket: 'two'))!.agedFrom, before);
      } finally {
        await cellar.dispose();
      }
    }, timeout: t(40));

    test('a copy whose source changes at every head is not written, and '
        'the call throws', () async {
      final source = _ChangesOnEveryHead(create('one'));
      final cellar = Cellar.withBackends({
        'one': source,
        'two': create('two'),
      }, defaultBucket: 'one');
      await cellar.open();
      try {
        await cellar.write('k/0', Uint8List.fromList([1]));
        await expectLater(
          cellar.copy('k/0', 'k/0', bucket: 'one', toBucket: 'two'),
          throwsA(isA<PreconditionFailedError>()),
        );
        expect(await cellar.exists('k/0', bucket: 'two'), isFalse);
      } finally {
        await cellar.dispose();
      }
    }, timeout: t(40));
  });
}

/// A source whose first [delete] under a condition lands a new version of
/// [key] first, as a writer does inside a move's delete.
final class _WriteDuringDelete extends ForwardingBackend {
  _WriteDuringDelete(super.inner, this.key, this.newBytes);

  final String key;
  final Uint8List newBytes;
  bool _landed = false;

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    if (key == this.key && !_landed) {
      _landed = true;
      await inner.write(key, newBytes);
    }
    return super.delete(key, ifMatch: ifMatch);
  }
}

/// A source that writes a new version of every object each time it is asked
/// for its head, so no two reads of one object see the same etag.
final class _ChangesOnEveryHead extends ForwardingBackend {
  _ChangesOnEveryHead(super.inner);

  int _version = 0;

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await inner.head(key);
    _version++;
    await inner.write(key, Uint8List.fromList([_version]));
    return info;
  }
}
