import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart' show validateMetadata;
import 'package:cellar/src/rules/key_validation.dart' show encryptedStateKey;
import 'package:cellar/src/rules/reserved_metadata.dart' show metaSeal;
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/counting_backend.dart';
import '../harness/fake_encryptor.dart';
import '../harness/step_log.dart';
import '../harness/test_encryption.dart';
import '../harness/timeouts.dart';

/// A store under test, and how to release it.
typedef OneCommitStore = ({
  StorageBackend store,
  Future<void> Function() close,
});

const _bound = Duration(seconds: 10);
final Timeout _testTimeout = t(25);

/// The name a build before the first 2.0.0 kept an object's chunk size under.
const _chunkName = 'cellar.encryptionChunkSize';

/// The chunk size of [_over], and the largest one a test seals with here.
const _chunk = 4096;
const _largeChunk = 65536;

Uint8List _pattern(int length, int salt) =>
    bytesBy(length, (i) => (i * 7 + salt) % 251);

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

/// The layer over [inner], which also reads what 1.0.0 stored in chunks of 64
/// bytes.
EncryptedBackend _over(
  StorageBackend inner, {
  int chunkSize = _chunk,
  WrappingKeys? wrappingKeys,
}) => encryptedOver(
  inner,
  encryption: testEncryption(
    chunkSize: chunkSize,
    wrappingKeys: wrappingKeys,
    encryptorFormat: testEncryptorFormat(key: 'one-commit'),
  ),
);

/// An encrypted streamed write is one commit of the inner backend, and the
/// plaintext size follows from the stored length and the seal stored with it. Runs on the
/// store [create] makes, on every stack the encrypted batteries run on.
void runEncryptedOneCommitBattery(
  String label,
  FutureOr<OneCommitStore> Function() create,
) {
  group('an encrypted streamed write is one commit: $label', () {
    late OneCommitStore made;
    late CountingBackend counting;
    late EncryptedBackend enc;

    setUp(() async {
      made = await create();
      counting = CountingBackend(made.store);
      enc = _over(counting);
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
      expect(stored.metadata.keys, unorderedEquals(['m', metaSeal]));
      final seen = (await enc.head('k'))!;
      expect(seen.size, 500);
      expect(seen.metadata, {'m': '1'});
      expect(seen.contentType, 't/x');
      expect(seen.encrypted, isTrue);
    }, timeout: _testTimeout);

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
      final other = _over(counting);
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

    for (final (name, chunk) in [
      ('the least chunk size', _chunk),
      ('the default chunk size', _largeChunk),
    ]) {
      final sizes = [
        0,
        1,
        chunk - 1,
        chunk,
        chunk + 1,
        2 * chunk,
        3 * chunk + 7,
      ];

      test(
        'head and list give the exact size with no byte read: $name',
        () async {
          final backend = _over(counting, chunkSize: chunk);
          for (final size in sizes) {
            await backend.writeStream('size-$size', _pieces(_pattern(size, 4)));
            final stored = (await made.store.head('size-$size'))!;
            expect(stored.metadata.keys, [metaSeal], reason: 'size=$size');
            expect(
              stored.size,
              size + 16 * ((size + chunk - 1) ~/ chunk + 1),
              reason: 'size=$size',
            );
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
          expect((await enc.head('old'))!.size, 200);
          expect((await enc.head('old'))!.metadata, {'m': '1'});
          final listed = (await enc.list('old')).single;
          if (metadata.containsKey('originalSize')) {
            expect(listed.size, 200);
          }
          expect(await enc.read('old'), plain);
          expect(
            await enc.readRange('old', start: 60, length: 80),
            plain.sublist(60, 140),
          );
        }, timeout: _testTimeout);
      }
    });

    group('an object that was changed, copied or moved', () {
      final plain = _pattern(3 * _chunk + 7, 7);

      Future<void> seed() async {
        await enc.writeStream(
          'k',
          _pieces(plain),
          const WriteOptions(contentType: 't/a', metadata: {'m': '1'}),
        );
      }

      Future<void> expectExact(String key, Map<String, String> metadata) async {
        counting.reads.clear();
        final info = (await enc.head(key))!;
        expect(info.size, plain.length);
        expect(info.metadata, metadata);
        expect((await enc.list(key)).single.size, plain.length);
        expect(counting.reads, isEmpty, reason: 'no byte read for the size');
        // The size follows from the chunk size in the seal: a cellar that seals
        // with another one reads the same object.
        final other = _over(counting, chunkSize: _largeChunk);
        expect((await other.head(key))!.size, plain.length);
        expect(await other.read(key), plain);
        expect(await enc.read(key), plain);
      }

      test('replaceMetadata keeps the exact size', () async {
        await seed();
        await enc.replaceMetadata(
          'k',
          contentType: 't/b',
          metadata: const {'n': '2'},
        );
        await expectExact('k', {'n': '2'});
        expect((await enc.head('k'))!.contentType, 't/b');
      }, timeout: _testTimeout);

      test('a copy has the exact size', () async {
        await seed();
        await enc.copy('k', 'c');
        await expectExact('c', {'m': '1'});
        expect((await enc.head('c'))!.contentType, 't/a');
      }, timeout: _testTimeout);

      test('a copy with no key is refused, and the source stays as it '
          'is', () async {
        await seed();
        final locked = _over(
          counting,
          wrappingKeys: TestWrappingKeys()..locked = true,
        );
        await expectLater(
          locked.copy('k', 'c'),
          throwsA(isA<EncryptionKeyMissingError>()),
        );
        expect(await enc.exists('c'), isFalse);
        await expectExact('k', {'m': '1'});
      }, timeout: _testTimeout);

      test('a move keeps the exact size', () async {
        final mover = enc.capabilities.mover;
        if (mover == null) return;
        await seed();
        await mover.move('k', 'd');
        await expectExact('d', {'m': '1'});
        expect(await enc.exists('k'), isFalse);
      }, timeout: _testTimeout);
    });

    group('the names are the layer\'s own', () {
      for (final name in [metaSeal, _chunkName]) {
        test('a caller cannot write $name, in any call', () async {
          final own = {name: '64'};
          await expectLater(
            enc.write('k', _pattern(10, 1), WriteOptions(metadata: own)),
            throwsA(isA<ArgumentError>()),
          );
          await expectLater(
            enc.writeStream(
              'k',
              _pieces(_pattern(10, 1)),
              WriteOptions(metadata: own),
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
            'writeStream',
          ], reason: 'nothing else reached the store');
        });
      }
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
            enc.head('bad'),
            throwsA(isA<CorruptedObjectError>()),
          );
          final listed = (await enc.list('bad')).single;
          expect(listed.size, length, reason: 'a listing never throws');
        }, timeout: _testTimeout);

        test('a page with information keeps it with a null info and walks on '
            '($length bytes)', () async {
          await enc.write('good', _pattern(10, 1));
          await made.store.write(
            'bad',
            Uint8List(length),
            const WriteOptions(
              metadata: {'cellar.encrypted': 'true', _chunkName: '64'},
            ),
          );
          // Two objects: 'bad' lists with no information, 'good' with its
          // plain size of 10.
          final page = await enc.listPage('', limit: 10, withInfo: true);
          final bad = page.entries.singleWhere((entry) => entry.key == 'bad');
          final good = page.entries.singleWhere((entry) => entry.key == 'good');
          expect(bad.info, isNull);
          expect(bad.storedBytes, length);
          expect(good.info?.size, 10);
          expect(page.entries, hasLength(2));
        }, timeout: _testTimeout);
      }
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
              enc.head('cut'),
              throwsA(isA<CorruptedObjectError>()),
            );
            expect((await enc.list('cut')).single.size, length);
            await expectLater(
              enc.readRange('cut', start: 0, length: 10),
              throwsA(isA<CorruptedObjectError>()),
            );
          }, timeout: _testTimeout);
        }
      }

      test('every plaintext size from 0 to 3 chunks and 2 bytes is derived '
          'exactly, on both links', () async {
        const most = 3 * 64 + 2;
        final encryptor = FakeEncryptor(streamChunkSize: 64);
        const links = {
          'the chunk size link': {'cellar.encrypted': 'true', _chunkName: '64'},
          'the header link': {'cellar.encrypted': 'true'},
        };
        for (final MapEntry(key: link, value: metadata) in links.entries) {
          for (var size = 0; size <= most; size++) {
            final cipher = BytesBuilder(copy: false);
            await encryptor
                .encryptStream(_pieces(_pattern(size, 2), 50), 'one-commit')
                .forEach(cipher.add);
            await made.store.write(
              'edge-$size',
              cipher.takeBytes(),
              WriteOptions(metadata: metadata),
            );
          }
          for (var size = 0; size <= most; size++) {
            expect(
              (await enc.head('edge-$size'))!.size,
              size,
              reason: '$link, $size bytes',
            );
          }
          final listed = {
            for (final info in await enc.list('edge-')) info.key: info.size,
          };
          expect(listed, {
            for (var size = 0; size <= most; size++) 'edge-$size': size,
          }, reason: link);
        }
      }, timeout: _testTimeout);
    });

    group('a failure of the caller\'s stream', () {
      final failure = StateError('the caller\'s stream broke');

      for (final (name, before) in [
        ('at once', 0),
        ('after a part of a chunk', 100),
        ('after its first chunk', _chunk + 100),
      ]) {
        test('reaches the caller as it is, $name', () async {
          Stream<List<int>> broken() async* {
            if (before > 0) yield _pattern(before, 2);
            throw failure;
          }

          await expectLater(
            enc.writeStream('k', broken()),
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
            var listened = false;
            final feed = StreamController<List<int>>(
              onListen: () => listened = true,
              onCancel: () {
                if (!cancelled.isCompleted) cancelled.complete();
              },
            );
            feed.add(_pattern(2 * _chunk, 2));
            counting.failNextWriteStream(fault);
            await expectLater(
              enc.writeStream('k', feed.stream),
              throwsA(isA<WriteError>().having((e) => e.key, 'key', 'k')),
            );
            // A store that fails before it listens leaves the caller's stream
            // untouched, as a plain write does.
            expect(listened, fault == StreamWriteFault.afterTwoEvents);
            if (listened) {
              await cancelled.future.boundedStep(_bound, 'the cancel finishes');
            }
            expect(feed.hasListener, isFalse);
            expect(await made.store.exists('k'), isFalse);
            unawaited(feed.close());
          }, timeout: _testTimeout);
        }
      },
    );
  });
}
