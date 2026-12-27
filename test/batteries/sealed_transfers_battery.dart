/// The move of a sealed object inside its store's own move, with real seals:
/// what it keeps, and what a source that changes under it gives; and the room
/// a real seal takes in a part store. Platform-blind.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart'
    show MetadataRewritingMover;
import 'package:cellar/src/decorators/encrypted/sealed/seal_grant.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_keys.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_problem.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_stream.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_wrap.dart';
import 'package:cellar/src/rules/reserved_metadata.dart'
    show metaSeal, metaSealLongestValue;
import 'package:cellar/src/rules/key_validation.dart' show isStateKey;
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/forwarding_part_store.dart';
import '../harness/no_etags_backend.dart';
import '../harness/test_seal_ciphers.dart';
import '../harness/test_encryption.dart';
import '../harness/timeouts.dart';
import 'sealed_objects_battery.dart' show SealedStore;

final Uint8List _key = Uint8List.fromList(List.generate(32, (i) => i + 1));

Uint8List _bytes(int length, [int seed = 3]) =>
    bytesBy(length, (i) => (i * 7 + seed) % 251);

/// The encryption layer over [inner] under one wrapping key named [id], as the
/// bucket `box`.
EncryptedBackend sealedBox(
  StorageBackend inner, {
  String id = 'k',
  EncryptionMode mode = EncryptionMode.required,
}) => EncryptedBackend(
  inner: inner,
  bucket: 'box',
  mode: mode,
  encryption: CellarEncryption(
    cipher: testAes256Gcm,
    wrappingKeys: WrappingKeys.ring(
      current: WrappingKey(id, _key),
      retired: [if (id != 'k') WrappingKey('k', _key)],
    ),
    chunkSize: 4096,
  ),
);

/// A store whose mover runs a hook before each move that rewrites metadata, and
/// that tells the bodies it was asked for.
final class _Hooked extends ForwardingBackend {
  _Hooked(super.inner);

  Future<void> Function()? beforeMove;
  Future<void> Function()? beforeCopy;
  int heads = 0;

  /// While true every delete fails.
  bool failDelete = false;

  /// The keys whose bytes were asked for, by any read.
  final List<String> bodies = [];

  @override
  BackendCapabilities get capabilities {
    final of = inner.capabilities;
    return BackendCapabilities(
      volumes: of.volumes,
      mover: _HookedMover(this, of.mover! as MetadataRewritingMover),
      storedBytes: of.storedBytes,
      conditions: of.conditions,
      encryption: of.encryption,
      otherWriters: of.otherWriters,
      verifier: of.verifier,
      materializer: of.materializer,
      persistence: of.persistence,
      clearer: of.clearer,
      keyLocks: of.keyLocks,
      storeAccess: of.storeAccess,
      leftovers: of.leftovers,
      ageStamps: of.ageStamps,
    );
  }

  @override
  Future<ObjectInfo?> head(String key) {
    heads++;
    return super.head(key);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    if (failDelete) throw WriteError(key, cause: 'the test says so');
    return super.delete(key, ifMatch: ifMatch);
  }

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    await beforeCopy?.call();
    return super.copy(sourceKey, destKey);
  }

  @override
  Stream<List<int>> readStream(String key) {
    bodies.add(key);
    return super.readStream(key);
  }

  @override
  Future<Uint8List> read(String key) {
    if (!isStateKey(key)) bodies.add(key);
    return super.read(key);
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) {
    bodies.add(key);
    return super.readRange(key, start: start, length: length);
  }
}

final class _HookedMover implements MetadataRewritingMover {
  _HookedMover(this._of, this._real);

  final _Hooked _of;
  final MetadataRewritingMover _real;

  @override
  Future<void> move(String sourceKey, String destKey) async {
    await _of.beforeMove?.call();
    return _real.move(sourceKey, destKey);
  }

  @override
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) async {
    await _of.beforeMove?.call();
    return _real.moveRewritingMetadata(sourceKey, destKey, rewrite);
  }
}

/// One wrapping key for each user: [first] under `u1/`, and [second] elsewhere.
final class _PerUser implements WrappingKeys {
  WrappingKey first = WrappingKey('one', _bytes(32, 5));
  WrappingKey second = WrappingKey('two', _bytes(32, 9));
  final List<WrappingKey> _retired = [];

  /// [key] is the first user's from now on; the one before still reads.
  void rotate(WrappingKey key) {
    _retired.add(first);
    first = key;
  }

  @override
  WrappingKey? current(ObjectPlace place) =>
      place.key.startsWith('u1/') ? first : second;

  @override
  WrappingKey? withId(String id, ObjectPlace place) => [
    current(place)!,
    if (place.key.startsWith('u1/')) ..._retired,
  ].where((key) => key.id == id).firstOrNull;
}

void runSealedTransfersBattery(
  String label,
  FutureOr<SealedStore> Function() create,
) {
  group('a sealed object moved by its store: $label', () {
    late SealedStore made;
    late _Hooked store;
    late EncryptedBackend box;
    late EncryptedBackend other;

    setUp(() async {
      made = await create();
      store = _Hooked(made.store);
      box = sealedBox(store);
      other = sealedBox(made.store);
      await other.write(
        'a',
        _bytes(9000),
        WriteOptions(
          contentType: 'c/t',
          metadata: const {'m': '1'},
          agedFrom: DateTime.utc(2021, 3, 4),
        ),
      );
    });
    tearDown(() async {
      await box.dispose();
      await other.dispose();
      await made.close();
    });

    test('keeps its body, its time and its age, reads no body, and opens at '
        'its new place alone', () async {
      final before = (await made.store.head('a'))!;
      final body = await made.store.read('a');
      await other.write('b', _bytes(20));
      await box.capabilities.mover!.move('a', 'b');

      expect(store.bodies, isEmpty);
      final after = (await made.store.head('b'))!;
      expect(await made.store.read('b'), body);
      expect(after.lastModified, before.lastModified);
      expect(after.agedFrom, before.agedFrom);
      expect(after.contentType, 'c/t');
      expect(after.metadata.keys, unorderedEquals(['m', metaSeal]));
      expect(await box.read('b'), _bytes(9000));
      expect(await box.exists('a'), isFalse);
      final entries = [
        for (final info in [before, after]) SealEntry.of(info.metadata)!,
      ];
      expect(entries.last.header.bytes, entries.first.header.bytes);

      // The moved record and body, put back by hand at the old place.
      await made.store.write('a', body, WriteOptions(metadata: after.metadata));
      await expectLater(
        box.read('a'),
        throwsA(isA<EncryptionKeyRejectedError>()),
      );
    });

    test('a source written between its opening and the commit moves as the '
        'new version', () async {
      store.beforeMove = () async {
        store.beforeMove = null;
        await other.write('a', _bytes(50, 9));
      };
      await box.capabilities.mover!.move('a', 'b');
      expect(await box.read('b'), _bytes(50, 9));
      expect(await box.exists('a'), isFalse);
    });

    test('a source that changes every time is not moved, and nothing is '
        'lost', () async {
      await other.write('b', _bytes(20));
      var writes = 0;
      store.beforeMove = () => other.write('a', _bytes(50, ++writes));
      await expectLater(
        box.capabilities.mover!.move('a', 'b'),
        throwsA(isA<WriteBusyError>().having((e) => e.key, 'key', 'b')),
      );
      expect(writes, 3);
      expect(await box.read('a'), _bytes(50, writes));
      expect(await box.read('b'), _bytes(20));
    });

    for (final moves in [true, false]) {
      final how = moves ? 'a move' : 'a copy';

      test('$how of a plain source that a sealed object replaces just before '
          'it gives an object that opens', () async {
        final mixed = sealedBox(store, mode: EncryptionMode.byDefault);
        addTearDown(mixed.dispose);
        await made.store.write('p', _bytes(30));
        Future<void> replace() async {
          store
            ..beforeMove = null
            ..beforeCopy = null;
          await other.write('p', _bytes(5000, 9));
        }

        store
          ..beforeMove = replace
          ..beforeCopy = replace;
        await (moves
            ? mixed.capabilities.mover!.move('p', 'q')
            : mixed.copy('p', 'q'));
        expect(await mixed.read('q'), _bytes(5000, 9));
        expect(await mixed.exists('p'), !moves);
      });
    }

    for (final again in [false, true]) {
      test('a move by a mover that cannot rewrite a record, of a plain object '
          'that a sealed one replaces just before it'
          '${again ? ', and another right after' : ''}: it opens at its new '
          'place', () async {
        final bare = NoEtagsBackend(made.store);
        final mixed = sealedBox(bare, mode: EncryptionMode.byDefault);
        addTearDown(mixed.dispose);
        await made.store.write('p', _bytes(30));
        bare.beforeMove = () => other.write('p', _bytes(5000, 9));
        var looks = 0;
        bare.afterHead = () async {
          // The first look at the destination follows the move.
          if (again && ++looks == 2) await other.write('p', _bytes(6000, 10));
        };
        await mixed.capabilities.mover!.move('p', 'q');
        expect(
          await mixed.read('q'),
          again ? _bytes(6000, 10) : _bytes(5000, 9),
        );
        expect(await mixed.exists('p'), isFalse);
      });
    }

    test('a copy of a plain object onto its own key never deletes the sealed '
        'one that replaced it', () async {
      final mixed = sealedBox(store, mode: EncryptionMode.byDefault);
      addTearDown(mixed.dispose);
      await made.store.write('p', _bytes(30));
      store.beforeCopy = () async {
        store.beforeCopy = null;
        await other.write('p', _bytes(5000, 9));
      };
      await mixed.copy('p', 'p');
      expect(await mixed.read('p'), _bytes(5000, 9));
    });

    test('a copy that met that race with no key for its place leaves no '
        'object nobody can open', () async {
      final keys = TestWrappingKeys()..missing.add('q');
      final mixed = encryptedOver(
        store,
        encryption: testEncryption(wrappingKeys: keys),
      );
      addTearDown(mixed.dispose);
      // Another process: this layer's own writes wait for its copy.
      final writer = encryptedOver(made.store);
      addTearDown(writer.dispose);
      await made.store.write('p', _bytes(30));
      store.beforeCopy = () async {
        store.beforeCopy = null;
        await writer.write('p', _bytes(40));
      };
      await expectLater(
        mixed.copy('p', 'q'),
        throwsA(isA<EncryptionKeyMissingError>()),
      );
      expect(await made.store.exists('q'), isFalse);
      expect(await mixed.read('p'), _bytes(40));
    });

    test('a plain move takes one head', () async {
      final mixed = sealedBox(store, mode: EncryptionMode.byDefault);
      addTearDown(mixed.dispose);
      await made.store.write(
        'p',
        _bytes(30),
        const WriteOptions(metadata: {'t': '1'}),
      );
      // The first change of a layer looks at its mark, once.
      await mixed.write('first', _bytes(1));
      store.heads = 0;
      await mixed.capabilities.mover!.move('p', 'q');
      expect(store.heads, 1);
      expect((await mixed.head('q'))!.metadata, {'t': '1'});
    });

    test('over a store with no etags, a copy of a source that is written '
        'before its body is read is one of the new version', () async {
      final bare = NoEtagsBackend(made.store);
      final layer = sealedBox(bare);
      addTearDown(layer.dispose);
      bare.beforeBody = () => other.write('a', _bytes(9000, 9));
      await layer.copy('a', 'b');
      expect(await layer.read('b'), _bytes(9000, 9));
    });

    test('over a store with no etags, a move deletes no source whose '
        'metadata changed meanwhile', () async {
      final bare = NoEtagsBackend(made.store);
      final layer = sealedBox(bare);
      addTearDown(layer.dispose);
      bare.afterWrite = () => other.replaceMetadata('a', metadata: {'z': '1'});
      await expectLater(
        layer.capabilities.mover!.move('a', 'b'),
        throwsA(
          isA<PreconditionFailedError>().having((e) => e.key, 'key', 'a'),
        ),
      );
      expect((await layer.head('a'))!.metadata, {'z': '1'});
    });

    test('over a store with no etags, a move deletes no source that was '
        'written meanwhile', () async {
      final bare = NoEtagsBackend(made.store);
      final layer = sealedBox(bare);
      addTearDown(layer.dispose);
      bare.afterWrite = () => other.write('a', _bytes(9000, 9));
      await expectLater(
        layer.capabilities.mover!.move('a', 'b'),
        throwsA(
          isA<PreconditionFailedError>().having((e) => e.key, 'key', 'a'),
        ),
      );
      expect(await layer.read('a'), _bytes(9000, 9));
      expect(await layer.read('b'), _bytes(9000));

      await layer.capabilities.mover!.move('a', 'b');
      expect(await layer.exists('a'), isFalse);
      expect(await layer.read('b'), _bytes(9000, 9));
    });

    final carries = <String, Future<String> Function()>{
      'a move': () async {
        await box.capabilities.mover!.move('a', 'b');
        return 'b';
      },
      'a copy': () async {
        await box.copy('a', 'b');
        return 'b';
      },
      'a copy onto its own key': () async {
        await box.copy('a', 'a');
        return 'a';
      },
      'a metadata change': () async {
        await box.replaceMetadata('a', metadata: {'m': '2'});
        return 'a';
      },
    };
    for (final MapEntry(key: how, value: carry) in carries.entries) {
      for (final (what, hints, kept) in [
        (
          'the first eight names',
          {for (final n in 'jihgfedcba'.split('')) 'cellar.enc.hint.$n': n},
          'abcdefgh',
        ),
        (
          'the first 1,024 bytes',
          {for (final n in 'abc'.split('')) 'cellar.enc.hint.$n': n * 483},
          'ab',
        ),
      ]) {
        test('$how carries $what of the hints', () async {
          final record = (await made.store.head('a'))!;
          await made.store.replaceMetadata(
            'a',
            contentType: 'c/t',
            metadata: {...record.metadata, ...hints},
          );
          final after = (await made.store.head(await carry()))!;
          expect(
            after.metadata.keys.where((n) => n.startsWith('cellar.enc.hint.')),
            unorderedEquals([
              for (final n in kept.split('')) 'cellar.enc.hint.$n',
            ]),
          );
          expect(await box.read(after.key), _bytes(9000));
        });
      }
    }

    group('to a place with another wrapping key', () {
      late _PerUser users;
      late EncryptedBackend mine;

      setUp(() async {
        users = _PerUser();
        mine = EncryptedBackend(
          inner: store,
          bucket: 'box',
          encryption: testEncryption(wrappingKeys: users),
        );
        await mine.write(
          'u1/a',
          _bytes(9000),
          WriteOptions(
            contentType: 'c/t',
            metadata: const {'m': '1'},
            agedFrom: DateTime.utc(2021, 3, 4),
          ),
        );
      });
      tearDown(() => mine.dispose());

      Future<SealEntry> entryOf(String key) async =>
          SealEntry.of((await made.store.head(key))!.metadata)!;

      /// The data key of the object at [key], as a holder of [wrappingKey] who
      /// can read the store gets it.
      Future<Uint8List> dataKeyOf(String key, WrappingKey wrappingKey) async {
        final entry = await entryOf(key);
        return openDataKey(
          cipher: testAes256Gcm,
          wrappingKeyBytes: wrappingKey.keyBytes,
          grant: entry.grant,
          header: entry.header,
          place: ObjectPlace(bucket: 'box', key: key),
        );
      }

      /// Whether [dataKey] opens the first chunk of the object at [key].
      Future<bool> opens(Uint8List dataKey, String key) async {
        final header = (await entryOf(key)).header;
        final prk = sealPrk(dataKey, header.salt);
        try {
          await openChunk(
            cipher: testAes256Gcm,
            chunkKey: await testAes256Gcm.importKey(
              sealChunkKeyBytes(prk, header.head8),
            ),
            index: 0,
            sealed: (await made.store.read(key)).sublist(0, 4096 + 16),
          );
          return true;
        } on SealChunkFailure {
          return false;
        }
      }

      for (final sameId in [false, true]) {
        for (final moves in [false, true]) {
          final how = moves ? 'a move' : 'a copy';

          test('$how seals the content anew, the ids of the keys '
              '${sameId ? 'the same' : 'different'}: the source\'s key gives '
              'nothing of it', () async {
            if (sameId) users.second = WrappingKey('one', _bytes(32, 9));
            final old = await dataKeyOf('u1/a', users.first);
            final id = (await mine.head('u1/a'))!.seal!.id;
            expect(await opens(old, 'u1/a'), isTrue);

            await (moves
                ? mine.capabilities.mover!.move('u1/a', 'u2/a')
                : mine.copy('u1/a', 'u2/a'));

            expect(await opens(old, 'u2/a'), isFalse);
            final info = (await mine.head('u2/a'))!;
            expect(info.seal!.id, isNot(id));
            expect(info.seal!.wrappingKeyId, users.second.id);
            expect(info.contentType, 'c/t');
            expect(info.metadata, {'m': '1'});
            expect(info.agedFrom, moves ? DateTime.utc(2021, 3, 4) : isNull);
            expect(await mine.read('u2/a'), _bytes(9000));
            expect(await mine.exists('u1/a'), !moves);
          });

          test(
            '$how to another place of the same key carries the sealed body, '
            'the ids of the keys ${sameId ? 'the same' : 'different'}',
            () async {
              // The same bytes under another id: the holder is the same.
              users.second = WrappingKey(
                sameId ? 'one' : 'two',
                users.first.keyBytes,
              );
              final old = await dataKeyOf('u1/a', users.first);
              final id = (await mine.head('u1/a'))!.seal!.id;
              await (moves
                  ? mine.capabilities.mover!.move('u1/a', 'u2/a')
                  : mine.copy('u1/a', 'u2/a'));
              expect((await mine.head('u2/a'))!.seal!.id, id);
              expect(await opens(old, 'u2/a'), isTrue);
              expect(await mine.read('u2/a'), _bytes(9000));
            },
          );
        }
      }

      test('a copy onto its own place after a change of the key keeps the data '
          'key, and a read and a write give a new one', () async {
        final old = await dataKeyOf('u1/a', users.first);
        final id = (await mine.head('u1/a'))!.seal!.id;
        users.rotate(WrappingKey('later', _bytes(32, 11)));
        await mine.copy('u1/a', 'u1/a');
        final info = (await mine.head('u1/a'))!;
        expect(info.seal!.id, id);
        expect(info.seal!.wrappingKeyId, 'later');
        expect(await opens(old, 'u1/a'), isTrue);

        await mine.write('u1/a', await mine.read('u1/a'));
        expect((await mine.head('u1/a'))!.seal!.id, isNot(id));
        expect(await opens(old, 'u1/a'), isFalse);
      });

      test('a move that ends before the source is deleted leaves both whole, '
          'and the next one ends it', () async {
        store.failDelete = true;
        await expectLater(
          mine.capabilities.mover!.move('u1/a', 'u2/a'),
          throwsA(isA<WriteError>()),
        );
        expect(await mine.read('u1/a'), _bytes(9000));
        expect(await mine.read('u2/a'), _bytes(9000));
        store.failDelete = false;
        await mine.capabilities.mover!.move('u1/a', 'u2/a');
        expect(await mine.exists('u1/a'), isFalse);
        expect(await mine.read('u2/a'), _bytes(9000));
      });

      test('a body that fails half-way leaves the source, and nothing at the '
          'destination', () async {
        final body = await made.store.read('u1/a');
        body[5000] ^= 1;
        await made.store.write(
          'u1/a',
          body,
          WriteOptions(metadata: (await made.store.head('u1/a'))!.metadata),
        );
        await expectLater(
          mine.capabilities.mover!.move('u1/a', 'u2/a'),
          throwsA(isA<ChunkVerificationError>()),
        );
        expect(await made.store.read('u1/a'), body);
        expect(await mine.exists('u2/a'), isFalse);
      });
    });

    test("a rewrite of cellar's names outside the layer keeps the object "
        'readable', () async {
      final record = (await made.store.head('a'))!;
      await made.store.replaceMetadata(
        'a',
        contentType: 'c/t',
        metadata: {...record.metadata, 'cellar.enc.hint.x': 'h'},
      );
      await box.capabilities.mover!.move('a', 'b');
      expect((await made.store.head('b'))!.metadata['cellar.enc.hint.x'], 'h');
      expect(await box.read('b'), _bytes(9000));
    });
  });
}

/// The least limit of a part store that takes a sealed object, with real seals.
void runSealedRecordRoomBattery() {
  group('the room of a real seal in a part store', () {
    Future<bool> takes(
      int limit,
      Future<void> Function(StorageBackend) write,
    ) async {
      final store = ForwardingPartStore.memory(maxValueBytes: limit);
      final backend = PartStoreBackend(store: store, partSize: 64);
      try {
        await write(backend);
        return true;
      } on WriteError {
        // The layer and the store keep a mark of their own.
        expect(store.recordKeys.where((key) => !key.startsWith('.')), isEmpty);
        expect(
          store.partCount,
          store.recordKeys.where((key) => key.startsWith('.cellar-')).length,
        );
        return false;
      } finally {
        await backend.dispose();
      }
    }

    Future<int> least(Future<void> Function(StorageBackend) write) async {
      for (var limit = 545; ; limit++) {
        if (await takes(limit, write)) return limit;
      }
    }

    /// A real seal's record, made in a store with room, written as it is.
    Future<Map<String, String>> recordOf(String id) async {
      final roomy = PartStoreBackend(
        store: ForwardingPartStore.memory(maxValueBytes: 64 * 1024),
        partSize: 64,
      );
      final box = sealedBox(roomy, id: id);
      await box.write('a', _bytes(100));
      final metadata = (await roomy.head('a'))!.metadata;
      await box.dispose();
      await roomy.dispose();
      return metadata;
    }

    Map<String, String> withRun(Map<String, String> metadata) {
      final entry = SealEntry.of(metadata)!;
      return {
        metaSeal: SealEntry(
          header: entry.header,
          grant: SealGrant(
            cipherId: entry.grant.cipherId,
            wrappingKeyId: entry.grant.wrappingKeyId,
            salt: entry.grant.salt,
            sealedDataKey: entry.grant.sealedDataKey,
            hasRuns: true,
          ),
          runs: [SealRun(start: 1, salt: Uint8List(16))],
        ).encode(),
      };
    }

    test('the longest entry with no run table is the constant', () async {
      expect(
        (await recordOf('k' * 40))[metaSeal],
        hasLength(metaSealLongestValue),
      );
      expect((await recordOf('k'))[metaSeal], hasLength(192));
    });

    test('809 bytes with no run table, 841 with one run, for any id', () async {
      for (final id in ['k', 'k' * 40]) {
        final record = await recordOf(id);
        Future<void> Function(StorageBackend) storing(
          Map<String, String> metadata,
        ) =>
            (backend) => backend.write(
              'a',
              _bytes(116),
              WriteOptions(metadata: metadata),
            );
        expect(await least(storing(record)), 809, reason: id);
        expect(await least(storing(withRun(record))), 841, reason: id);
      }
    }, timeout: t(30));

    test('an object sealed in the least store moves under a key of the '
        'longest id', () async {
      final backend = PartStoreBackend(
        store: ForwardingPartStore.memory(maxValueBytes: 809),
        partSize: 64,
      );
      addTearDown(backend.dispose);
      // The mark of the layer needs no more room than an object.
      await sealedBox(backend).write('a', _bytes(10));
      final box = sealedBox(backend, id: 'k' * 40);
      await box.capabilities.mover!.move('a', 'b');
      expect((await backend.head('b'))!.metadata[metaSeal], hasLength(244));
      expect(await box.read('b'), _bytes(10));
    });

    test('a write through the layer needs the same room, and stores nothing '
        'without it', () async {
      Future<void> through(StorageBackend backend) async {
        final box = sealedBox(backend);
        await box.write('a', _bytes(10));
      }

      expect(await takes(808, through), isFalse);
      expect(await takes(809, through), isTrue);
    });
  });
}
