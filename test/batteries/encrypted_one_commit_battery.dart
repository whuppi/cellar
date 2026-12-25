import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart' show validateMetadata;
import 'package:cellar/src/rules/key_validation.dart' show encryptedStateKey;
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../harness/counting_backend.dart';
import '../harness/fake_encryptor.dart';
import '../harness/reshaping_encryptor.dart';
import '../harness/step_log.dart';
import '../harness/timeouts.dart';

/// A store under test, and how to release it.
typedef OneCommitStore = ({
  StorageBackend store,
  Future<void> Function() close,
});

const _bound = Duration(seconds: 10);
final Timeout _testTimeout = t(25);
const _chunkName = 'cellar.encryptionChunkSize';
const _defaultChunk = ObjectEncryptor.defaultChunkSize;

Uint8List _pattern(int length, int salt) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (i * 7 + salt) % 251]);

/// [bytes] as a stream of events of at most [piece] bytes.
Stream<List<int>> _pieces(Uint8List bytes, [int piece = 70000]) =>
    Stream<List<int>>.fromIterable([
      for (var at = 0; at < bytes.length; at += piece)
        Uint8List.sublistView(
          bytes,
          at,
          at + piece < bytes.length ? at + piece : bytes.length,
        ),
    ]);

EncryptedBackend _over(StorageBackend inner, ObjectEncryptor encryptor) =>
    EncryptedBackend(
      inner: inner,
      encryptor: encryptor,
      keyResolver: const FixedKeyResolver('one-commit'),
    );

/// An encrypted streamed write is one commit of the inner backend, and the
/// plaintext size follows from the chunk size stored with it. Runs on the
/// store [create] makes, on every stack the encrypted batteries run on.
void runEncryptedOneCommitBattery(
  String label,
  FutureOr<OneCommitStore> Function() create,
) {
  group('an encrypted streamed write is one commit: $label', () {
    late OneCommitStore made;
    late CountingBackend counting;
    late EncryptedBackend enc;
    late EncryptedBackend small;

    setUp(() async {
      made = await create();
      counting = CountingBackend(made.store);
      enc = _over(counting, FakeEncryptor());
      small = _over(counting, FakeEncryptor(streamChunkSize: 64));
    });

    tearDown(() async {
      await made.close();
    });

    test('is one inner writeStream, and the etag a reader sees is the one '
        'it made', () async {
      await enc.writeStream(
        'k',
        _pieces(_pattern(500, 3)),
        const WriteOptions(contentType: 't/x', metadata: {'m': '1'}),
      );
      expect(counting.calls, ['writeStream']);
      final stored = (await made.store.head('k'))!;
      expect(counting.afterWriteStream!.etag, stored.etag);
      expect(counting.afterWriteStream!.metadata, stored.metadata);
      expect(stored.metadata[_chunkName], '$_defaultChunk');
      expect(stored.metadata, isNot(contains('originalSize')));
      final seen = (await enc.head('k'))!;
      expect(seen.size, 500);
      expect(seen.metadata, {'m': '1'});
      expect(seen.contentType, 't/x');
      expect(seen.encrypted, isTrue);
    }, timeout: _testTimeout);

    test(
      'stores the chunk size the header carries, not the one asked for',
      () async {
        await small.writeStream('k', _pieces(_pattern(200, 5)));
        expect((await made.store.head('k'))!.metadata[_chunkName], '64');
        expect(counting.calls, ['writeStream']);
      },
      timeout: _testTimeout,
    );

    test(
      'a header that reports no chunk size stores no chunk-size name',
      () async {
        final zero = _over(
          counting,
          ReshapingEncryptor(reportsZeroChunkSize: true),
        );
        await zero.writeStream('k', _pieces(_pattern(200, 5)));
        expect(counting.calls, ['writeStream']);
        expect(
          (await made.store.head('k'))!.metadata,
          isNot(contains(_chunkName)),
        );
      },
      timeout: _testTimeout,
    );

    test(
      'a write with a condition is checked once, on the one commit',
      () async {
        if (!enc.capabilities.conditions) return;
        await enc.writeStream(
          'k',
          _pieces(_pattern(100, 1)),
          const WriteOptions(ifAbsent: true),
        );
        await expectLater(
          enc.writeStream(
            'k',
            _pieces(_pattern(300, 2)),
            const WriteOptions(ifAbsent: true),
          ),
          throwsA(isA<PreconditionFailedError>()),
        );
        expect(await enc.read('k'), _pattern(100, 1));
        expect((await enc.head('k'))!.size, 100);
      },
      timeout: _testTimeout,
    );

    test('nothing of a streamed write lands after it returned', () async {
      final other = _over(counting, FakeEncryptor());
      final held = counting.holdNextWriteStreamEnd();
      final streamed = enc.writeStream('k', _pieces(_pattern(300, 1)));
      await held.reached.boundedStep(_bound, 'the held call reaches its hold');
      // The first write has stored its bytes and has not returned: another
      // instance, with its own queue, replaces the object.
      final plain = _pattern(123, 9);
      await other.write('k', plain, const WriteOptions(encrypt: false));
      held.release();
      await streamed.boundedStep(_bound, 'the streamed write finishes');
      final info = (await enc.head('k'))!;
      final bytes = await enc.read('k');
      expect(bytes, plain);
      expect(info.size, bytes.length);
      expect(info.encrypted, isFalse);
    }, timeout: _testTimeout);

    for (final (name, encryptor, chunk, sizes)
        in <(String, ObjectEncryptor, int, List<int>)>[
          (
            'the default chunk size',
            FakeEncryptor(),
            _defaultChunk,
            [
              0,
              1,
              _defaultChunk - 1,
              _defaultChunk,
              _defaultChunk + 1,
              2 * _defaultChunk,
              3 * _defaultChunk + 7,
            ],
          ),
          (
            'an encryptor that keeps a chunk size of its own',
            FakeEncryptor(streamChunkSize: 64),
            64,
            [0, 1, 63, 64, 65, 128, 199],
          ),
        ]) {
      test(
        'head and list give the exact size with no byte read: $name',
        () async {
          final backend = _over(counting, encryptor);
          for (final size in sizes) {
            await backend.writeStream('size-$size', _pieces(_pattern(size, 4)));
            final stored = (await made.store.head('size-$size'))!;
            expect(stored.metadata[_chunkName], '$chunk', reason: 'size=$size');
            expect(stored.metadata, isNot(contains('originalSize')));
          }
          counting.reads.clear();
          for (final size in sizes) {
            expect(
              (await backend.head('size-$size'))!.size,
              size,
              reason: 'head of $size',
            );
          }
          final listed = {
            for (final info in await backend.list('size-')) info.key: info.size,
          };
          expect(listed, {for (final size in sizes) 'size-$size': size});
          expect(
            counting.reads,
            isEmpty,
            reason: 'head and list read no bytes',
          );
          for (final size in sizes) {
            expect(
              await backend.read('size-$size'),
              _pattern(size, 4),
              reason: 'read of $size',
            );
          }
        },
        timeout: _testTimeout,
      );
    }

    group('an object an older version stored', () {
      final plain = _pattern(200, 6);

      Future<Uint8List> cipher() async {
        final builder = BytesBuilder(copy: false);
        await for (final piece in FakeEncryptor(
          streamChunkSize: 64,
        ).encryptStream(Stream.value(plain), 'one-commit')) {
          builder.add(piece);
        }
        return builder.takeBytes();
      }

      for (final (name, metadata) in <(String, Map<String, String>)>[
        (
          'both steps of the write ran',
          {'encrypted': 'true', 'originalSize': '200', 'm': '1'},
        ),
        ('a crash left only the flag', {'encrypted': 'true', 'm': '1'}),
      ]) {
        test('is read as before when $name', () async {
          // A store an older version made: born at 1.0.0, so the bare names
          // are the object's own.
          await made.store.write(
            encryptedStateKey,
            Uint8List.fromList(
              utf8.encode(jsonEncode({'v': 2, 'born': 1, 'minor': 0})),
            ),
          );
          await made.store.write(
            'old',
            await cipher(),
            WriteOptions(metadata: metadata),
          );
          expect((await small.head('old'))!.size, 200);
          expect((await small.head('old'))!.metadata, {'m': '1'});
          final listed = (await small.list('old')).single;
          if (metadata.containsKey('originalSize')) {
            expect(listed.size, 200);
          }
          expect(await small.read('old'), plain);
          expect(
            await small.readRange('old', start: 60, length: 80),
            plain.sublist(60, 140),
          );
        }, timeout: _testTimeout);
      }
    });

    group('an object that was changed, copied or moved', () {
      final plain = _pattern(199, 7);

      Future<void> seed() async {
        await small.writeStream(
          'k',
          _pieces(plain),
          const WriteOptions(contentType: 't/a', metadata: {'m': '1'}),
        );
      }

      Future<void> expectExact(String key, Map<String, String> metadata) async {
        counting.reads.clear();
        final info = (await small.head(key))!;
        expect(info.size, plain.length);
        expect(info.metadata, metadata);
        expect((await small.list(key)).single.size, plain.length);
        expect(counting.reads, isEmpty, reason: 'no byte read for the size');
        expect(
          (await made.store.head(key))!.metadata[_chunkName],
          '64',
          reason: 'the chunk size stays with the object',
        );
        expect(await small.read(key), plain);
      }

      test('replaceMetadata keeps the chunk size', () async {
        await seed();
        await small.replaceMetadata(
          'k',
          contentType: 't/b',
          metadata: const {'n': '2'},
        );
        await expectExact('k', {'n': '2'});
        expect((await small.head('k'))!.contentType, 't/b');
      }, timeout: _testTimeout);

      test('copy gives the copy its own chunk size', () async {
        await seed();
        await small.copy('k', 'c');
        await expectExact('c', {'m': '1'});
        expect((await small.head('c'))!.contentType, 't/a');
      }, timeout: _testTimeout);

      test('a copy with no key is refused, and the chunk size stays with the '
          'source', () async {
        await seed();
        final locked = EncryptedBackend(
          inner: counting,
          encryptor: FakeEncryptor(streamChunkSize: 64),
          keyResolver: const MapKeyResolver({}),
        );
        await expectLater(
          locked.copy('k', 'c'),
          throwsA(isA<EncryptionKeyMissingError>()),
        );
        expect(await small.exists('c'), isFalse);
        await expectExact('k', {'m': '1'});
      }, timeout: _testTimeout);

      test('move keeps the chunk size', () async {
        final mover = small.capabilities.mover;
        if (mover == null) return;
        await seed();
        await mover.move('k', 'd');
        await expectExact('d', {'m': '1'});
        expect(await small.exists('k'), isFalse);
      }, timeout: _testTimeout);
    });

    group('the name is the layer\'s own', () {
      test('a caller cannot write it, in any call', () async {
        const own = {_chunkName: '64'};
        await expectLater(
          enc.write('k', _pattern(10, 1), const WriteOptions(metadata: own)),
          throwsA(isA<ArgumentError>()),
        );
        await expectLater(
          enc.writeStream(
            'k',
            _pieces(_pattern(10, 1)),
            const WriteOptions(metadata: own),
          ),
          throwsA(isA<ArgumentError>()),
        );
        await enc.write('k', _pattern(10, 1));
        await expectLater(
          enc.replaceMetadata('k', metadata: own),
          throwsA(isA<ArgumentError>()),
        );
        expect(() => validateMetadata(own), throwsA(isA<ArgumentError>()));
        expect(counting.calls, [
          'write',
        ], reason: 'nothing else reached the store');
      });
    });

    group('a stored size shorter than its own framing', () {
      for (final length in [0, 2, 32, 34]) {
        test('is a CorruptedObjectError for head ($length bytes)', () async {
          await made.store.write(
            'bad',
            Uint8List(length),
            const WriteOptions(
              metadata: {'cellar.encrypted': 'true', _chunkName: '64'},
            ),
          );
          await expectLater(
            small.head('bad'),
            throwsA(isA<CorruptedObjectError>()),
          );
          final listed = (await small.list('bad')).single;
          expect(listed.size, length, reason: 'a listing never throws');
        }, timeout: _testTimeout);

        test('a page with information keeps it with a null info and walks on '
            '($length bytes)', () async {
          await small.write('good', _pattern(10, 1));
          await made.store.write(
            'bad',
            Uint8List(length),
            const WriteOptions(
              metadata: {'cellar.encrypted': 'true', _chunkName: '64'},
            ),
          );
          // Two objects: 'bad' lists with no information, 'good' with its
          // plain size of 10.
          final page = await small.listPage('', limit: 10, withInfo: true);
          final bad = page.entries.singleWhere((entry) => entry.key == 'bad');
          final good = page.entries.singleWhere((entry) => entry.key == 'good');
          expect(bad.info, isNull);
          expect(bad.storedBytes, length);
          expect(good.info?.size, 10);
          expect(page.entries, hasLength(2));
        }, timeout: _testTimeout);
      }
    });

    group('the encrypted stream reaches the inner backend whole', () {
      final plain = _pattern(200, 8);

      for (final shape in [
        EncryptedStreamShape.headerSplit,
        EncryptedStreamShape.headerWithData,
        EncryptedStreamShape.headerAfterFirstPlaintext,
      ]) {
        test('when the header comes as $shape', () async {
          final shaped = _over(counting, ReshapingEncryptor(shape: shape));
          await shaped.writeStream('k', _pieces(plain, 50));
          expect(counting.calls, ['writeStream']);
          expect((await made.store.head('k'))!.metadata[_chunkName], '64');
          counting.reads.clear();
          expect((await shaped.head('k'))!.size, plain.length);
          expect(counting.reads, isEmpty);
          expect(await shaped.read('k'), plain);
          expect(
            await shaped.readRange('k', start: 60, length: 80),
            plain.sublist(60, 140),
          );
        }, timeout: _testTimeout);
      }

      test('a stream that ends inside its header fails the write', () async {
        final cut = _over(
          counting,
          ReshapingEncryptor(shape: EncryptedStreamShape.endsInHeader),
        );
        await expectLater(
          cut.writeStream('k', _pieces(plain)),
          throwsA(
            isA<WriteError>()
                .having((e) => e.key, 'key', 'k')
                .having(
                  (e) => e.cause,
                  'cause',
                  "the encryptor's stream ended before its header",
                ),
          ),
        );
        expect(
          counting.calls,
          isEmpty,
          reason: 'the inner backend is not called',
        );
        expect(await made.store.exists('k'), isFalse);
      }, timeout: _testTimeout);

      test(
        'a header the encryptor refuses fails the write as a write',
        () async {
          final encryptor = ReshapingEncryptor(
            shape: EncryptedStreamShape.corruptHeader,
          );
          await expectLater(
            _over(counting, encryptor).writeStream('k', _pieces(plain)),
            throwsA(
              isA<WriteError>()
                  .having((e) => e.key, 'key', 'k')
                  .having((e) => e.cause, 'cause', isA<InvalidHeaderError>()),
            ),
          );
          expect(
            counting.calls,
            isEmpty,
            reason: 'the inner backend is not called',
          );
          expect(
            encryptor.streamClosed,
            isTrue,
            reason: 'the stream is cancelled',
          );
          expect(await made.store.exists('k'), isFalse);
        },
        timeout: _testTimeout,
      );
    });

    group('a stored length that ends inside its last unit', () {
      Future<Uint8List> prefixOf(int length) async {
        final builder = BytesBuilder(copy: false);
        await for (final piece in FakeEncryptor(
          streamChunkSize: 64,
        ).encryptStream(Stream.value(_pattern(200, 6)), 'one-commit')) {
          builder.add(piece);
        }
        return Uint8List.sublistView(builder.takeBytes(), 0, length);
      }

      // The header is 32 bytes, a full unit 64 + 4: the last unit holds
      // fewer bytes than its MAC.
      for (final extra in [1, 3]) {
        for (final (name, metadata) in <(String, Map<String, String>)>[
          (
            'the chunk size link',
            {'cellar.encrypted': 'true', _chunkName: '64'},
          ),
          ('the header link', {'cellar.encrypted': 'true'}),
        ]) {
          test('is corruption on $name, $extra bytes into the unit', () async {
            final length = 32 + 68 + extra;
            await made.store.write(
              'cut',
              await prefixOf(length),
              WriteOptions(metadata: metadata),
            );
            await expectLater(
              small.head('cut'),
              throwsA(isA<CorruptedObjectError>()),
            );
            expect((await small.list('cut')).single.size, length);
            await expectLater(
              small.readRange('cut', start: 0, length: 10),
              throwsA(isA<CorruptedObjectError>()),
            );
          }, timeout: _testTimeout);
        }
      }

      test('every plaintext size from 0 to 3 chunks and 2 bytes is derived '
          'exactly, on both links', () async {
        const most = 3 * 64 + 2;
        for (var size = 0; size <= most; size++) {
          await small.writeStream('edge-$size', _pieces(_pattern(size, 2), 50));
        }
        for (var size = 0; size <= most; size++) {
          expect(
            (await small.head('edge-$size'))!.size,
            size,
            reason: 'the chunk size link, $size bytes',
          );
        }
        final listed = {
          for (final info in await small.list('edge-')) info.key: info.size,
        };
        expect(listed, {
          for (var size = 0; size <= most; size++) 'edge-$size': size,
        });
        for (var size = 0; size <= most; size++) {
          await made.store.replaceMetadata(
            'edge-$size',
            metadata: const {'cellar.encrypted': 'true'},
          );
          expect(
            (await small.head('edge-$size'))!.size,
            size,
            reason: 'the header link, $size bytes',
          );
        }
      }, timeout: _testTimeout);
    });

    group('a failure of the caller\'s stream', () {
      final failure = StateError('the caller\'s stream broke');

      for (final (name, encryptor) in <(String, ObjectEncryptor)>[
        ('after the header', FakeEncryptor(streamChunkSize: 64)),
        (
          'before the header',
          ReshapingEncryptor(
            shape: EncryptedStreamShape.headerAfterFirstPlaintext,
          ),
        ),
      ]) {
        test('reaches the caller as it is, $name', () async {
          final backend = _over(counting, encryptor);
          await expectLater(
            backend.writeStream('k', Stream<List<int>>.error(failure)),
            throwsA(same(failure)),
          );
          expect(await made.store.exists('k'), isFalse);
        }, timeout: _testTimeout);
      }
    });

    group(
      'the caller\'s stream is cancelled when the inner write ends early',
      () {
        for (final fault in StreamWriteFault.values) {
          test('after $fault', () async {
            final cancelled = Completer<void>();
            final feed = StreamController<List<int>>(
              onCancel: () {
                if (!cancelled.isCompleted) cancelled.complete();
              },
            );
            feed.add(_pattern(100, 2));
            counting.failNextWriteStream(fault);
            // An encryptor that reads the caller's stream before its header,
            // so the caller's stream is listened to when the inner write fails.
            final reading = _over(
              counting,
              ReshapingEncryptor(
                shape: EncryptedStreamShape.headerAfterFirstPlaintext,
              ),
            );
            await expectLater(
              reading.writeStream('k', feed.stream),
              throwsA(isA<WriteError>().having((e) => e.key, 'key', 'k')),
            );
            await cancelled.future.boundedStep(_bound, 'the cancel finishes');
            expect(feed.hasListener, isFalse);
            expect(await made.store.exists('k'), isFalse);
            await feed.close();
          }, timeout: _testTimeout);
        }
      },
    );
  });
}
