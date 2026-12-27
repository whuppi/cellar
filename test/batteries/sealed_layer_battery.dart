/// The encryption layer over a store: what each mode of a bucket reads and
/// writes, how an object of the encryptor format and a damaged record are judged,
/// and copies, moves and metadata changes. Platform-blind: runs on the store it
/// is given.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart' show Cellar;
import 'package:cellar/src/cellar/locked_backend.dart';
import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
import 'package:cellar/src/contract/capabilities/durable_point.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart'
    show MetadataRewritingMover;
import 'package:cellar/src/contract/object_info.dart' show UnboundObjectInfo;
import 'package:cellar/src/rules/key_validation.dart'
    show encryptedStateKey, isStateKey, stateKey;
import 'package:cellar/src/rules/reserved_metadata.dart';
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/fake_encryptor.dart';
import '../harness/in_memory_backend.dart';
import '../harness/test_seal_ciphers.dart';
import 'sealed_objects_battery.dart' show SealedStore;

Uint8List _bytes(int length, [int seed = 3]) =>
    bytesBy(length, (i) => (i * 7 + seed) % 251);

final _encryptorFormat = EncryptorFormat(
  encryptor: FakeEncryptor(streamChunkSize: 64),
  keyResolver: const FixedKeyResolver('old'),
);

/// One wrapping key, which a test can take away for reads, for writes or for
/// one place.
final class _Keys implements WrappingKeys {
  final WrappingKey _key = WrappingKey('k1', _bytes(32));
  bool locked = false;
  String? noKeyAt;

  @override
  WrappingKey? current(ObjectPlace place) =>
      locked || place.key == noKeyAt ? null : _key;

  @override
  WrappingKey? withId(String id, ObjectPlace place) =>
      locked || id != 'k1' ? null : _key;
}

/// An old encryptor that names sizes of its own.
final class _Sized extends FakeEncryptor {
  _Sized(this.headerSize, this.chunkMacSize);

  @override
  final int headerSize;

  @override
  final int chunkMacSize;
}

/// An old encryptor that does not notice which chunk is the last.
final class _Careless extends FakeEncryptor {
  _Careless() : super(streamChunkSize: 64);

  @override
  Uint8List macOf({
    required Object key,
    required Uint8List header,
    required int index,
    required bool last,
    required Uint8List body,
  }) => super.macOf(
    key: key,
    header: header,
    index: index,
    last: false,
    body: body,
  );
}

/// A store that answers some records as it would when it could not tie them to
/// their bodies, and that can act before it reads a body.
final class _Unbound extends ForwardingBackend {
  _Unbound(super.inner);

  final Set<String> damaged = {};
  final Set<String> loose = {};

  /// Runs once, before the next read of a whole body of an object.
  Future<void> Function()? beforeBody;

  /// Runs once, after the next streamed read of a whole body.
  Future<void> Function()? afterBody;

  Future<void> _act(String key) async {
    if (isStateKey(key)) return;
    final act = beforeBody;
    beforeBody = null;
    await act?.call();
  }

  @override
  Future<Uint8List> read(String key) async {
    await _act(key);
    return super.read(key);
  }

  @override
  Stream<List<int>> readStream(String key) async* {
    await _act(key);
    yield* super.readStream(key);
    final act = afterBody;
    afterBody = null;
    await act?.call();
  }

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await super.head(key);
    if (info == null) return null;
    final isDamaged = damaged.contains(key);
    if (!isDamaged && !loose.contains(key)) return info;
    return UnboundObjectInfo(
      key: key,
      size: info.size,
      storedBytes: info.storedBytes,
      lastModified: info.lastModified,
      encrypted: false,
      metadata: isDamaged ? const {} : info.metadata,
      etag: info.etag,
      damaged: isDamaged,
    );
  }
}

Matcher _unsupported(UnsupportedEncryptionReason reason) =>
    isA<UnsupportedEncryptionError>().having((e) => e.reason, 'reason', reason);

final Matcher _encryptorNotGiven = _unsupported(
  UnsupportedEncryptionReason.encryptorNotGiven,
);

void runSealedLayerBattery(
  String label,
  FutureOr<SealedStore> Function() create,
) {
  group('the encryption layer: $label', () {
    late SealedStore made;
    late StorageBackend store;
    late _Keys keys;
    final opened = <EncryptedBackend>[];

    EncryptedBackend layer(
      EncryptionMode mode, {
      EncryptorFormat? encryptorFormat,
      StorageBackend? over,
      SealCipher? cipher,
    }) {
      final backend = EncryptedBackend(
        inner: over ?? store,
        bucket: 'photos',
        mode: mode,
        encryption: CellarEncryption(
          cipher: cipher ?? testAes256Gcm,
          wrappingKeys: keys,
          chunkSize: 4096,
          encryptorFormat: encryptorFormat,
        ),
      );
      opened.add(backend);
      return backend;
    }

    setUp(() async {
      made = await create();
      store = made.store;
      keys = _Keys();
    });
    tearDown(() async {
      for (final backend in opened) {
        await backend.dispose();
      }
      opened.clear();
      await made.close();
    });

    /// Every call that hands out the content of [key].
    List<Future<Object?> Function()> reads(StorageBackend of, String key) => [
      () => of.read(key),
      () => of.readStream(key).drain<void>(),
      () => of.readRange(key, start: 0, length: 1),
      () => of.copy(key, 'elsewhere'),
      () => of.replaceMetadata(key, metadata: {'a': 'b'}),
      if (of.capabilities.mover case final mover?)
        () => mover.move(key, 'elsewhere'),
      if (of.capabilities.materializer case final materializer?)
        () => materializer.materialize(key),
    ];

    Future<void> allThrow(StorageBackend of, String key, Matcher error) async {
      for (final (i, read) in reads(of, key).indexed) {
        await expectLater(read(), throwsA(error), reason: 'call $i');
      }
      expect(await store.exists('elsewhere'), isFalse);
      expect(await store.exists(key), isTrue);
    }

    /// Stores [plain] at [key] as cellar 1.0.0 did: its bare names, in a
    /// store with no mark.
    Future<Uint8List> plantOld(String key, Uint8List plain) async {
      final body = await _encryptorFormat.encryptor.encryptBytes(plain, 'old');
      await store.write(
        key,
        body,
        WriteOptions(
          contentType: 'text/plain',
          metadata: {
            'encrypted': 'true',
            'originalSize': '${plain.length}',
            'title': 'x',
          },
        ),
      );
      return body;
    }

    test('a required bucket seals every write and refuses a plain '
        'one', () async {
      final box = layer(EncryptionMode.required);
      await box.write('a', _bytes(10));
      await box.writeStream('b', Stream.value(_bytes(5000)));
      for (final key in ['a', 'b']) {
        final record = (await store.head(key))!;
        expect(record.metadata.keys, [metaSeal]);
        expect((await box.head(key))!.encrypted, isTrue);
      }
      expect(await box.read('a'), _bytes(10));
      expect(await box.read('b'), _bytes(5000));
      const plain = WriteOptions.plaintext();
      await expectLater(box.write('c', _bytes(1), plain), throwsArgumentError);
      await expectLater(
        box.writeStream('c', Stream.value(_bytes(1)), plain),
        throwsArgumentError,
      );
      expect(await store.exists('c'), isFalse);
    });

    test('a plain object in a required bucket is shown, never '
        'served', () async {
      final box = layer(EncryptionMode.required);
      await box.write('a', _bytes(10));
      await store.write('a', _bytes(4));
      await allThrow(box, 'a', isA<UnencryptedObjectError>());
      final info = (await box.head('a'))!;
      expect(info.encrypted, isFalse);
      expect(info.size, 4);
      final listed = await box.walk('', withInfo: true).toList();
      expect(listed.single.info!.encrypted, isFalse);
      await box.write('a', _bytes(20));
      expect(await box.read('a'), _bytes(20));
      await store.write('a', _bytes(4));
      await box.delete('a');
      expect(await store.exists('a'), isFalse);
    });

    test('a sealed object whose record lost its entry on purpose is '
        'refused', () async {
      final box = layer(EncryptionMode.required);
      await box.write('a', _bytes(10));
      final stored = await store.read('a');
      await store.write('a', stored);
      await allThrow(box, 'a', isA<UnencryptedObjectError>());
      // The mark says nothing that is believed over the mode.
      await store.delete(encryptedStateKey);
      await allThrow(
        layer(EncryptionMode.required),
        'a',
        isA<UnencryptedObjectError>(),
      );
    });

    test('a hint alone does not make an object sealed', () async {
      await store.write(
        'a',
        _bytes(4),
        const WriteOptions(metadata: {'cellar.enc.hint.x': 'x'}),
      );
      await allThrow(
        layer(EncryptionMode.required),
        'a',
        isA<UnencryptedObjectError>(),
      );
      expect(await layer(EncryptionMode.byDefault).read('a'), _bytes(4));
    });

    test('byDefault and onRequest read both kinds, and write what they '
        'say', () async {
      for (final (mode, sealsUntold) in [
        (EncryptionMode.byDefault, true),
        (EncryptionMode.onRequest, false),
      ]) {
        final box = layer(mode);
        await box.write('untold', _bytes(5));
        await box.write('plain', _bytes(6), const WriteOptions.plaintext());
        await box.write('sealed', _bytes(7), const WriteOptions.encrypted());
        Future<bool> sealed(String key) async =>
            (await store.head(key))!.metadata.containsKey(metaSeal);
        expect(await sealed('untold'), sealsUntold);
        expect(await sealed('plain'), isFalse);
        expect(await sealed('sealed'), isTrue);
        for (final (key, length) in [
          ('untold', 5),
          ('plain', 6),
          ('sealed', 7),
        ]) {
          expect(await box.read(key), _bytes(length));
          expect(await box.readRange(key, start: 1, length: 2), [
            _bytes(3)[1],
            _bytes(3)[2],
          ]);
        }
      }
    });

    test('no key that a cellar takes is one of its own records, and every '
        'such key is sealed', () async {
      final box = layer(EncryptionMode.required);
      final scope = StorageScope(box, keyPrefix: 'p');
      for (final name in [stateKey, encryptedStateKey, '.cellar-later']) {
        for (final key in [name, 'a/$name']) {
          expect(isStateKey(key), isTrue);
          await expectLater(
            Future.sync(() => scope.write(key, _bytes(5))),
            throwsA(isA<InvalidKeyError>()),
            reason: key,
          );
          await expectLater(
            Future.sync(() => scope.read(key)),
            throwsA(isA<InvalidKeyError>()),
            reason: key,
          );
        }
      }
      for (final key in [
        'cellar-state',
        'a.cellar-state',
        'a/b.cellar-state-encrypted',
        'cellar-later/a',
      ]) {
        await scope.write(key, _bytes(5));
        expect(await store.read('p/$key'), isNot(_bytes(5)), reason: key);
        expect((await scope.head(key))!.encrypted, isTrue, reason: key);
      }
      // A key given to the layer itself, under a folder that begins as a record
      // does: only the last part of a key makes a record.
      await box.write('.cellar-later/a', _bytes(5));
      expect((await box.head('.cellar-later/a'))!.encrypted, isTrue);
    });

    test("cellar's own records are plain in every mode", () async {
      for (final mode in [EncryptionMode.required, EncryptionMode.byDefault]) {
        final box = layer(mode);
        keys.locked = true;
        for (final key in [stateKey, 'user/ada/$stateKey']) {
          await box.write(key, _bytes(9), const WriteOptions(encrypt: false));
          expect(await box.read(key), _bytes(9));
          expect(await store.read(key), _bytes(9));
        }
        keys.locked = false;
      }
    });

    test('a name of a later build is refused by head and every read, sealed '
        'or not', () async {
      final box = layer(EncryptionMode.byDefault);
      await box.write('a', _bytes(10));
      final sealed = (await store.head('a'))!.metadata;
      final body = await store.read('a');
      final later = _unsupported(UnsupportedEncryptionReason.laterFormat);
      for (final metadata in [
        {...sealed, 'cellar.enc.later': 'x'},
        {'cellar.enc.later': 'x'},
      ]) {
        await store.write('a', body, WriteOptions(metadata: metadata));
        await allThrow(box, 'a', later);
        await expectLater(box.head('a'), throwsA(later));
        final listed = (await box.walk('', withInfo: true).toList()).single;
        expect(listed.key, 'a');
        expect(listed.info, isNull);
      }
    });

    test('an old object: its reader opens it, and without one it is '
        'refused', () async {
      final plain = _bytes(100);
      await plantOld('a', plain);
      final box = layer(
        EncryptionMode.required,
        encryptorFormat: _encryptorFormat,
      );
      expect(await box.read('a'), plain);
      expect(
        await box.readRange('a', start: 60, length: 10),
        plain.sublist(60, 70),
      );
      final info = (await box.head('a'))!;
      expect((info.encrypted, info.size), (true, 100));
      expect(info.metadata, {'title': 'x'});
      await allThrow(layer(EncryptionMode.byDefault), 'a', _encryptorNotGiven);
    });

    for (final rewrites in [true, false]) {
      final by = rewrites ? 'its store alone' : 'a store that only moves';
      test(
        'a move by $by keeps the names of a later version, as a metadata '
        'change does, and a copy of an encrypted object drops them',
        () async {
          const later = {'cellar.later': 'x'};
          const hint = {'cellar.enc.hint.h': 'y'};
          await plantOld('old', _bytes(30));
          await plantOld('oldChanged', _bytes(30));
          // Plain, under the names an earlier build left on it.
          await store.write(
            'claimChanged',
            _bytes(30),
            const WriteOptions(
              metadata: {'encrypted': 'true', 'originalSize': '30'},
            ),
          );
          final box = layer(
            EncryptionMode.byDefault,
            encryptorFormat: _encryptorFormat,
            over: rewrites ? store : _OnlyMoves(store),
          );
          await box.write('sealed', _bytes(5000));
          await box.write('plain', _bytes(5), const WriteOptions.plaintext());
          for (final key in [
            'sealed',
            'plain',
            'old',
            'oldChanged',
            'claimChanged',
          ]) {
            final record = (await store.head(key))!;
            await store.replaceMetadata(
              key,
              metadata: {
                ...record.metadata,
                ...later,
                if (key == 'sealed') ...hint,
              },
            );
          }
          for (final key in ['sealed', 'plain', 'old']) {
            final plain = await box.read(key);
            await box.copy(key, '$key-copy');
            await box.capabilities.mover!.move(key, '$key-moved');
            final copied = (await store.head('$key-copy'))!.metadata;
            final moved = (await store.head('$key-moved'))!.metadata;
            // A plain copy is the store's own, which takes the whole record.
            if (key != 'plain') {
              expect(copied.keys, isNot(contains('cellar.later')), reason: key);
            }
            expect(moved, containsPair('cellar.later', 'x'), reason: key);
            if (key == 'sealed') {
              expect(copied, containsPair('cellar.enc.hint.h', 'y'));
              expect(moved, containsPair('cellar.enc.hint.h', 'y'));
            }
            if (key == 'old') expect(moved['title'], 'x');
            expect(await box.read('$key-moved'), plain, reason: key);
            expect(await box.read('$key-copy'), plain, reason: key);
            expect(
              (await box.head('$key-moved'))!.metadata.keys,
              isNot(contains('cellar.later')),
            );
          }
          await box.replaceMetadata('claimChanged', metadata: {'new': '1'});
          expect((await store.head('claimChanged'))!.metadata, {
            'new': '1',
            ...later,
          });
          await box.replaceMetadata('oldChanged', metadata: {'new': '1'});
          final changed = (await store.head('oldChanged'))!.metadata;
          expect(
            changed.keys,
            unorderedEquals([
              'new',
              'cellar.later',
              metaEncrypted,
              metaOriginalSize,
            ]),
          );
        },
      );
    }

    test('an old body cut between chunks is not served', () async {
      final body = await plantOld('a', _bytes(200));
      final metadata = (await store.head('a'))!.metadata;
      await store.write(
        'a',
        body.sublist(0, 32 + 2 * 68),
        WriteOptions(metadata: metadata),
      );
      final box = layer(
        EncryptionMode.required,
        encryptorFormat: _encryptorFormat,
      );
      await expectLater(box.read('a'), throwsA(isA<StorageError>()));
      await expectLater(
        box.readStream('a').drain<void>(),
        throwsA(isA<StorageError>()),
      );
    });

    test('an old body that its encryptor does not notice was cut is '
        'refused by its named size', () async {
      final careless = EncryptorFormat(
        encryptor: _Careless(),
        keyResolver: const FixedKeyResolver('old'),
      );
      final body = [
        await for (final part in careless.encryptor.encryptStream(
          Stream.value(_bytes(192)),
          'old',
        ))
          ...part,
      ];
      final box = layer(EncryptionMode.required, encryptorFormat: careless);
      Future<void> plant(List<int> bytes) => store.write(
        'a',
        Uint8List.fromList(bytes),
        const WriteOptions(
          metadata: {metaEncrypted: 'true', metaOriginalSize: '192'},
        ),
      );
      await plant(body);
      expect(await box.read('a'), _bytes(192));
      await plant(body.sublist(0, 32 + 2 * 68));
      final refused = throwsA(isA<CorruptedObjectError>());
      await expectLater(box.read('a'), refused);
      await expectLater(box.readStream('a').drain<void>(), refused);
    });

    test('a sealed object that replaces a plain one under a read is '
        'opened, never handed out as it is stored', () async {
      final watched = _Unbound(store);
      final box = layer(EncryptionMode.byDefault, over: watched);
      final other = layer(EncryptionMode.byDefault);
      for (final read in [
        () => box.read('a'),
        () async => [await for (final part in box.readStream('a')) ...part],
      ]) {
        await other.write('a', _bytes(9), const WriteOptions.plaintext());
        watched.beforeBody = () => other.write('a', _bytes(40, 9));
        expect(await read(), _bytes(40, 9));
      }
    });

    test('a source that changes under a copy is copied as one '
        'version', () async {
      final watched = _Unbound(store);
      final box = layer(EncryptionMode.required, over: watched);
      final other = layer(EncryptionMode.required);
      await other.write('a', _bytes(5000));
      watched.beforeBody = () => other.write('a', _bytes(6000, 9));
      await box.copy('a', 'b');
      expect(await box.read('b'), _bytes(6000, 9));
      expect(await box.read('a'), _bytes(6000, 9));
    });

    test('a claim over a body as long as its plaintext is a plain '
        'object', () async {
      await store.write(
        'a',
        _bytes(10),
        const WriteOptions(
          metadata: {'encrypted': 'true', 'originalSize': '10', 'title': 'x'},
        ),
      );
      for (final encryptorFormat in [null, _encryptorFormat]) {
        expect(
          await layer(
            EncryptionMode.byDefault,
            encryptorFormat: encryptorFormat,
          ).read('a'),
          _bytes(10),
        );
        await allThrow(
          layer(EncryptionMode.required, encryptorFormat: encryptorFormat),
          'a',
          isA<UnencryptedObjectError>(),
        );
      }
    });

    test('the marker of an unreleased build is never read as '
        'plain', () async {
      final plain = _bytes(50);
      final body = await _encryptorFormat.encryptor.encryptBytes(plain, 'old');
      await store.write(
        'a',
        body,
        const WriteOptions(
          metadata: {metaEncrypted: 'true', metaOriginalSize: '50'},
        ),
      );
      await allThrow(layer(EncryptionMode.byDefault), 'a', _encryptorNotGiven);
      expect(
        await layer(
          EncryptionMode.byDefault,
          encryptorFormat: _encryptorFormat,
        ).read('a'),
        plain,
      );
    });

    test('a record the store cannot tie to its body: the entry stands, and a '
        'damaged one is no plain object', () async {
      final loose = _Unbound(store);
      for (final encryptorFormat in [null, _encryptorFormat]) {
        final box = layer(
          EncryptionMode.byDefault,
          over: loose,
          encryptorFormat: encryptorFormat,
        );
        await box.write('a', _bytes(5000));
        loose.loose.add('a');
        expect(await box.read('a'), _bytes(5000));
        expect((await box.head('a'))!.size, 5000);
        loose.loose.clear();
        loose.damaged.add('a');
        final damaged = isA<CorruptedRecordError>();
        await allThrow(box, 'a', damaged);
        await expectLater(box.head('a'), throwsA(damaged));
        loose.damaged.clear();
      }
    });

    test('a cipher that fails its self-test opens nothing', () async {
      final box = layer(
        EncryptionMode.required,
        cipher: brokenCiphers['ignores the nonce'],
      );
      for (final call in [
        () => box.write('a', _bytes(1)),
        () => box.head('a'),
      ]) {
        await expectLater(call(), throwsStateError);
      }
      expect(await store.walk('').isEmpty, isTrue);
    });

    /// What a cellar opens the bucket on when it has no encryption, or none for
    /// this bucket.
    Future<StorageBackend> locked({bool sealsOthers = false}) =>
        LockedBackend.over(
          store,
          bucket: 'photos',
          onNotice: null,
          sealsOthers: sealsOthers,
        );

    test('a cellar with no encryption never serves a sealed object of a marked '
        'store, nor of a bucket of mode none; an unmarked store is read as it '
        'is', () async {
      await layer(EncryptionMode.required).write('a', _bytes(10));
      final marked = await locked();
      await store.delete(encryptedStateKey);
      final modeNone = await locked(sealsOthers: true);
      await store.write(
        'own',
        _bytes(3),
        const WriteOptions(metadata: {'encrypted': 'true'}),
      );
      for (final guard in [marked, modeNone]) {
        for (final read in [
          () => guard.read('a'),
          () => guard.readStream('a').drain<void>(),
          () => guard.readRange('a', start: 0, length: 1),
          () => guard.copy('a', 'b'),
          if (guard.capabilities.mover case final mover?)
            () => mover.move('a', 'b'),
        ]) {
          await expectLater(read(), throwsA(isA<EncryptionKeyMissingError>()));
        }
        expect((await guard.head('a'))!.encrypted, isTrue);
        await guard.replaceMetadata('a', metadata: {'title': 'new'});
      }
      expect(await modeNone.read('own'), _bytes(3));
      expect(await layer(EncryptionMode.required).read('a'), _bytes(10));

      // Without the mark nothing at store level says that an object may be
      // sealed, and the application that never encrypted pays for no look.
      await store.delete(encryptedStateKey);
      expect(await locked(), same(store));
    });

    test('the encrypted objects of an old store are read as they are stored '
        'until a cellar with encryption has opened it', () async {
      final body = await plantOld('a', _bytes(30));
      final before = await locked();
      expect(before, same(store));
      expect(await before.read('a'), body);
      await layer(
        EncryptionMode.required,
        encryptorFormat: _encryptorFormat,
      ).exists('a');
      await expectLater(
        (await locked()).read('a'),
        throwsA(isA<EncryptionKeyMissingError>()),
      );
    });

    test('an info says what its record tells of the seal, and nothing for a '
        'plain or an old object', () async {
      await plantOld('old', _bytes(30));
      final box = layer(
        EncryptionMode.byDefault,
        encryptorFormat: _encryptorFormat,
      );
      await box.write('sealed', _bytes(5000));
      await box.write('plain', _bytes(5), const WriteOptions.plaintext());
      keys.locked = true;
      final listed = {
        await for (final entry in box.walk('', withInfo: true))
          entry.key: entry.info!,
      };
      for (final key in ['old', 'plain', 'sealed']) {
        final info = (await box.head(key))!;
        expect(listed[key], info, reason: key);
        expect(info.encrypted, key != 'plain', reason: key);
        expect(info.seal, key == 'sealed' ? isNotNull : isNull, reason: key);
      }
      final seal = listed['sealed']!.seal!;
      expect(seal.id, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(seal.wrappingKeyId, 'k1');
      expect((seal.cipherId, seal.wrappingCipherId), (1, 1));
      expect(seal.chunkSize, 4096);
      keys.locked = false;

      final locked = LockedBackend(store, storeBorn: 1);
      expect((await locked.head('sealed'))!.seal, seal);
      expect((await locked.head('old'))!.seal, isNull);
      final record = (await store.head('sealed'))!.metadata;
      await store.write(
        'later',
        await store.read('sealed'),
        WriteOptions(metadata: {...record, 'cellar.enc.later': 'x'}),
      );
      final later = (await locked.head('later'))!;
      expect((later.encrypted, later.seal), (true, null));
      await store.delete('later');

      // Its content keeps the id; a new write of the same bytes has another.
      await box.replaceMetadata('sealed', metadata: {'a': 'b'});
      expect((await box.head('sealed'))!.seal, seal);
      await box.write('sealed', _bytes(5000));
      expect((await box.head('sealed'))!.seal!.id, isNot(seal.id));
    });

    test('a move under other settings changes the grant alone', () async {
      final box = layer(EncryptionMode.required);
      await box.write('a', _bytes(5000));
      final before = (await box.head('a'))!.seal!;
      final other = EncryptedBackend(
        inner: store,
        bucket: 'photos',
        encryption: CellarEncryption(
          cipher: testChaCha20Poly1305,
          alsoReads: [testAes256Gcm],
          wrappingKeys: WrappingKeys.ring(
            // The same key under a new id: another key would seal the
            // content anew.
            current: WrappingKey('k2', _bytes(32)),
            retired: [WrappingKey('k1', _bytes(32))],
          ),
        ),
      );
      opened.add(other);
      if (other.capabilities.mover case final mover?) {
        await mover.move('a', 'b');
      } else {
        await other.copy('a', 'b');
      }
      final after = (await other.head('b'))!.seal!;
      expect(after.wrappingKeyId, 'k2');
      expect((after.cipherId, after.wrappingCipherId), (1, 2));
      expect(after.id, before.id);
      expect(after.chunkSize, 4096);
      expect(await other.read('b'), _bytes(5000));
    });

    test('a changed record shows the changed seal, and a read then '
        'fails', () async {
      final box = layer(EncryptionMode.required);
      await box.write('a', _bytes(10));
      await box.write('b', _bytes(10, 9));
      final shown = (await box.head('b'))!.seal!;
      await store.write(
        'a',
        await store.read('a'),
        WriteOptions(metadata: (await store.head('b'))!.metadata),
      );
      expect((await box.head('a'))!.seal, shown);
      await expectLater(
        box.read('a'),
        throwsA(isA<EncryptionKeyRejectedError>()),
      );
    });

    test('a cellar over given backends has a mode for each '
        'bucket', () async {
      final other = InMemoryBackend();
      final settings = CellarEncryption(
        cipher: testAes256Gcm,
        wrappingKeys: keys,
      );
      final cellar = Cellar.withBackends(
        {'one': store, 'two': other},
        defaultBucket: 'one',
        encryption: settings,
        encryptionModes: {'two': EncryptionMode.none},
      );
      await cellar.open();
      await expectLater(
        cellar.write('a', _bytes(3), encrypt: false),
        throwsArgumentError,
      );
      await cellar.write('a', _bytes(3));
      await cellar.write('a', _bytes(3), bucket: 'two');
      expect((await cellar.head('a'))!.seal, isNotNull);
      expect(await other.read('a'), _bytes(3));
      // A sealed object in the bucket with no layer is refused, mark or not.
      final record = (await store.head('a'))!;
      await other.write(
        'b',
        await store.read('a'),
        WriteOptions(metadata: record.metadata),
      );
      await expectLater(
        cellar.read('b', bucket: 'two'),
        throwsA(isA<EncryptionKeyMissingError>()),
      );
      await cellar.dispose();
    });

    test('a guard offers every ability of its store', () async {
      for (final inner in <StorageBackend>[store, _OnlyMoves(store)]) {
        final guard = LockedBackend(inner, storeBorn: 2);
        final (of, has) = (inner.capabilities, guard.capabilities);
        for (final (what, passed, own) in [
          ('volumes', has.volumes, of.volumes),
          ('storedBytes', has.storedBytes, of.storedBytes),
          ('conditions', has.conditions, of.conditions),
          ('encryption', has.encryption, of.encryption),
          ('otherWriters', has.otherWriters, of.otherWriters),
          ('verifier', has.verifier, of.verifier),
          ('persistence', has.persistence, of.persistence),
          ('leftovers', has.leftovers, of.leftovers),
          ('ageStamps', has.ageStamps, of.ageStamps),
          ('clearer', has.clearer, of.clearer),
          ('keyLocks', has.keyLocks, of.keyLocks),
          ('storeAccess', has.storeAccess, of.storeAccess),
          ('durable point', durablePointOf(guard), durablePointOf(inner)),
        ]) {
          expect(passed, same(own), reason: what);
        }
        // The two it answers itself, since they read an object.
        expect(has.materializer == null, of.materializer == null);
        expect(has.mover == null, of.mover == null);
        expect(
          has.mover is MetadataRewritingMover,
          of.mover is MetadataRewritingMover,
        );
      }
    });

    test('a guard moves no object that is sealed right before its store moves '
        'it', () async {
      final writer = layer(EncryptionMode.required);
      await store.write('a', _bytes(3));
      final racing = _BeforeMove(store, () => writer.write('a', _bytes(40)));
      final guard = LockedBackend(racing, storeBorn: 2);
      await expectLater(
        guard.capabilities.mover!.move('a', 'b'),
        throwsA(
          isA<EncryptionKeyMissingError>().having((e) => e.key, 'key', 'a'),
        ),
      );
      expect(await writer.read('a'), _bytes(40));
      expect(await store.exists('b'), isFalse);
      await store.write(
        'p',
        _bytes(3),
        const WriteOptions(metadata: {'m': '1'}),
      );
      racing.before = null;
      await guard.capabilities.mover!.move('p', 'q');
      expect((await store.head('q'))!.metadata, {'m': '1'});
      expect(await store.exists('p'), isFalse);
    });

    test('a read parses the seal entry once', () async {
      final box = layer(EncryptionMode.required);
      await box.write('small', _bytes(10));
      await box.write('large', _bytes(9000));
      final counting = _CountingRecords(store);
      final reader = layer(EncryptionMode.required, over: counting);
      await reader.exists('small');
      for (final key in ['small', 'large']) {
        for (final (what, read) in <(String, Future<void> Function())>[
          ('a read', () => reader.read(key)),
          ('the same again', () => reader.read(key)),
          ('a stream', () => reader.readStream(key).drain<void>()),
          ('a range', () => reader.readRange(key, start: 1, length: 2)),
        ]) {
          counting.looks = 0;
          await read();
          expect(counting.looks, 1, reason: '$what of $key');
        }
      }
    });

    test('a range that starts below 0 is refused, whatever the object '
        'is', () async {
      await plantOld('old', _bytes(300));
      final box = layer(
        EncryptionMode.onRequest,
        encryptorFormat: _encryptorFormat,
      );
      await box.write('sealed', _bytes(300), const WriteOptions(encrypt: true));
      await box.write('plain', _bytes(300));
      for (final key in ['old', 'sealed', 'plain', 'none']) {
        await expectLater(
          box.readRange(key, start: -5, length: 10),
          throwsRangeError,
          reason: key,
        );
      }
    });

    test('a shared handle: a locked key lets no caller join', () async {
      if (store.capabilities.materializer == null) {
        markTestSkipped('the store hands out no handle');
        return;
      }
      final box = layer(EncryptionMode.required);
      await box.write('a', _bytes(5000));
      final first = await box.capabilities.materializer!.materialize('a');
      keys.locked = true;
      await expectLater(
        box.capabilities.materializer!.materialize('a'),
        throwsA(isA<EncryptionKeyMissingError>()),
      );
      keys.locked = false;
      final second = await box.capabilities.materializer!.materialize('a');
      await first.dispose();
      await second.dispose();
    });

    test('a shared handle: a caller that would join the file of a version '
        'written meanwhile is asked for its key', () async {
      if (store.capabilities.materializer == null) {
        markTestSkipped('the store hands out no handle');
        return;
      }
      final slow = _Unbound(store);
      final box = layer(EncryptionMode.required, over: slow);
      final files = box.capabilities.materializer!;
      await box.write('a', _bytes(9000));
      late final MaterializedObject held;
      slow.afterBody = () async {
        await box.write('a', _bytes(9000, 9));
        held = await files.materialize('a');
        keys.locked = true;
      };
      await expectLater(
        files.materialize('a'),
        throwsA(isA<EncryptionKeyMissingError>()),
      );
      await held.dispose();
    });

    test('a copy and a move carry the sealed body, and each place has its '
        'own grant', () async {
      final box = layer(EncryptionMode.required);
      await box.write(
        'a',
        _bytes(9000),
        const WriteOptions(contentType: 'image/png', metadata: {'title': 'x'}),
      );
      final body = await store.read('a');
      final source = (await store.head('a'))!;
      await store.replaceMetadata(
        'a',
        contentType: 'image/png',
        metadata: {...source.metadata, 'cellar.enc.hint.x': 'h'},
      );
      final before = (await store.head('a'))!;

      await box.copy('a', 'b');
      expect((await store.head('a'))!.etag, before.etag);
      expect(await store.read('b'), body);
      expect(await box.read('b'), _bytes(9000));
      final copied = (await box.head('b'))!;
      expect(copied.contentType, 'image/png');
      expect(copied.metadata, {'title': 'x'});
      final record = (await store.head('b'))!.metadata;
      expect(record['cellar.enc.hint.x'], 'h');
      expect(record[metaSeal], isNot(before.metadata[metaSeal]));

      // The records exchanged by hand: neither opens.
      await store.write('c', body, WriteOptions(metadata: before.metadata));
      await expectLater(
        box.read('c'),
        throwsA(isA<EncryptionKeyRejectedError>()),
      );

      final mover = box.capabilities.mover;
      if (mover == null) return;
      await mover.move('a', 'd');
      expect(await store.exists('a'), isFalse);
      expect(await store.read('d'), body);
      expect(await box.read('d'), _bytes(9000));
      expect((await box.head('d'))!.metadata, {'title': 'x'});
      expect((await store.head('d'))!.metadata['cellar.enc.hint.x'], 'h');
    });

    test('a transfer with no key for the new place changes '
        'nothing', () async {
      final box = layer(EncryptionMode.required);
      await box.write('a', _bytes(10));
      await box.write('b', _bytes(20));
      keys.noKeyAt = 'b';
      final missing = throwsA(
        isA<EncryptionKeyMissingError>().having((e) => e.key, 'key', 'b'),
      );
      await expectLater(box.copy('a', 'b'), missing);
      if (box.capabilities.mover case final mover?) {
        await expectLater(mover.move('a', 'b'), missing);
      }
      expect(await box.read('a'), _bytes(10));
      expect(await box.read('b'), _bytes(20));
    });

    test('a metadata change of a sealed object asks for no key', () async {
      final box = layer(EncryptionMode.required);
      await box.write(
        'a',
        _bytes(10),
        const WriteOptions(metadata: {'x': '1'}),
      );
      final entry = (await store.head('a'))!.metadata[metaSeal];
      keys.locked = true;
      await box.replaceMetadata('a', contentType: 'a/b', metadata: {'y': '2'});
      final record = (await store.head('a'))!.metadata;
      expect(record, {'y': '2', metaSeal: entry});
      keys.locked = false;
      expect(await box.read('a'), _bytes(10));
    });

    test('a write, a copy and a move of an old object seal it', () async {
      final plain = _bytes(300);
      final box = layer(
        EncryptionMode.required,
        encryptorFormat: _encryptorFormat,
      );
      for (final key in ['written', 'copied', 'moved']) {
        await plantOld(key, plain);
      }
      await box.write('written', plain);
      await box.copy('copied', 'copy');
      final written = ['written', 'copy'];
      if (box.capabilities.mover case final mover?) {
        await mover.move('moved', 'at');
        expect(await store.exists('moved'), isFalse);
        written.add('at');
      }
      final without = layer(EncryptionMode.required);
      for (final key in written) {
        final names = (await store.head(key))!.metadata.keys;
        expect(names, contains(metaSeal), reason: key);
        expect(
          names,
          isNot(
            anyElement(
              anyOf(
                'encrypted',
                'originalSize',
                metaEncrypted,
                metaOriginalSize,
              ),
            ),
          ),
        );
        expect(await without.read(key), plain, reason: key);
      }
      expect((await box.head('copy'))!.metadata, {'title': 'x'});
    });

    test('a metadata change of an old object changes its record '
        'alone', () async {
      final plain = _bytes(300);
      final body = await plantOld('a', plain);
      final box = layer(
        EncryptionMode.byDefault,
        encryptorFormat: _encryptorFormat,
      );
      await box.exists('a');
      keys.locked = true;
      // The caller's own `encrypted` never decides what the object is.
      for (final metadata in [
        {'y': '2'},
        {'encrypted': 'no', 'originalSize': '7'},
        {'encrypted': 'true'},
        <String, String>{},
      ]) {
        await box.replaceMetadata('a', contentType: 'a/b', metadata: metadata);
        expect(await store.read('a'), body);
        final info = (await box.head('a'))!;
        expect(info.metadata, metadata);
        expect((info.contentType, info.size), ('a/b', 300));
        expect((info.encrypted, info.seal), (true, null));
        expect(await box.read('a'), plain);
        expect(
          await box.readRange('a', start: 60, length: 9),
          plain.sublist(60, 69),
        );
      }
      final etag = (await box.head('a'))!.etag;
      if (etag != null) {
        await expectLater(
          box.replaceMetadata('a', ifMatch: 'x-y'),
          throwsA(isA<PreconditionFailedError>()),
        );
        await box.replaceMetadata('a', metadata: {'z': '1'}, ifMatch: etag);
      }
      await allThrow(layer(EncryptionMode.byDefault), 'a', _encryptorNotGiven);
      expect(await store.read('a'), body);
    });

    test('a metadata change of an old object that was cut is refused, before '
        'and after an earlier change', () async {
      final whole = await plantOld('a', _bytes(200));
      final box = layer(
        EncryptionMode.required,
        encryptorFormat: _encryptorFormat,
      );
      await box.exists('a');
      for (final changed in [false, true]) {
        await store.write(
          'a',
          whole,
          WriteOptions(metadata: (await store.head('a'))!.metadata),
        );
        if (changed) await box.replaceMetadata('a', metadata: {'y': '2'});
        final names = (await store.head('a'))!.metadata;
        await store.write(
          'a',
          whole.sublist(0, 32 + 2 * 68),
          WriteOptions(metadata: names),
        );
        await expectLater(
          box.replaceMetadata('a', metadata: {'y': '3'}),
          throwsA(isA<CorruptedObjectError>()),
        );
        expect((await store.head('a'))!.metadata, names);
        await expectLater(box.read('a'), throwsA(isA<CorruptedObjectError>()));
      }
    });

    test('a copy of an old object onto its own key seals it, and never puts an '
        'earlier version back', () async {
      final plain = _bytes(300);
      await plantOld('a', plain);
      await plantOld('raced', plain);
      final box = layer(
        EncryptionMode.required,
        encryptorFormat: _encryptorFormat,
      );
      final without = layer(EncryptionMode.required);
      final before = (await box.head('a'))!;
      expect((before.encrypted, before.seal), (true, null));
      await box.copy('a', 'a');
      final after = (await without.head('a'))!;
      expect(after.seal, isNotNull);
      expect(after.metadata, before.metadata);
      expect((after.contentType, after.size), (before.contentType, 300));
      expect(await without.read('a'), plain);
      // A sealed one keeps its content and takes a new grant.
      await box.copy('a', 'a');
      expect((await without.head('a'))!.seal!.id, after.seal!.id);
      expect(await without.read('a'), plain);

      // Another writer, right before the copy commits.
      if (!store.capabilities.conditions) return;
      final racing = _BeforeCommit(store);
      final slow = layer(
        EncryptionMode.required,
        encryptorFormat: _encryptorFormat,
        over: racing,
      );
      for (final (key, seed) in [('raced', 9), ('a', 11)]) {
        await slow.exists(key);
        racing.before = () => without.write(key, _bytes(50, seed));
        await slow.copy(key, key);
        expect(racing.before, isNull);
        expect(await without.read(key), _bytes(50, seed), reason: key);
      }
      racing
        ..always = true
        ..before = () => without.write('a', _bytes(60, 12));
      await expectLater(slow.copy('a', 'a'), throwsA(isA<WriteBusyError>()));
      expect(await without.read('a'), _bytes(60, 12));
    });

    test('a copy of a sealed object onto its own key is one change of its '
        'record, where the store has one', () async {
      final stamper = store.capabilities.ageStamps;
      if (stamper is! CellarNamesStamper) return;
      final names = stamper as CellarNamesStamper;
      final old = layer(EncryptionMode.required);
      await old.write(
        'a',
        _bytes(9000),
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      await store.replaceMetadata(
        'a',
        contentType: 'c/t',
        metadata: {
          ...(await store.head('a'))!.metadata,
          'cellar.later': 'x',
          'cellar.enc.hint.h': 'y',
        },
      );
      final body = await store.read('a');
      final before = (await store.head('a'))!;
      final watched = _Stamps(store);
      final next = EncryptedBackend(
        inner: watched,
        bucket: 'photos',
        encryption: CellarEncryption(
          cipher: testAes256Gcm,
          wrappingKeys: WrappingKeys.ring(
            current: WrappingKey('k2', _bytes(32, 5)),
            retired: [WrappingKey('k1', _bytes(32))],
          ),
        ),
      );
      opened.add(next);
      final seal = (await next.head('a'))!.seal!;
      watched.calls.clear();
      await next.copy('a', 'a');
      expect(watched.calls, ['head', 'stamp']);

      final after = (await store.head('a'))!;
      expect(await store.read('a'), body);
      expect(after.etag, before.etag);
      expect(after.lastModified, before.lastModified);
      expect(after.agedFrom, before.agedFrom);
      expect(after.contentType, 'c/t');
      expect(
        {...after.metadata}..remove(metaSeal),
        {...before.metadata}..remove(metaSeal),
      );
      final now = (await next.head('a'))!.seal!;
      expect((now.id, now.wrappingKeyId), (seal.id, 'k2'));
      // The new key alone opens it, at this place alone.
      final alone = layer(EncryptionMode.required);
      await expectLater(
        alone.read('a'),
        throwsA(isA<EncryptionKeyMissingError>()),
      );
      expect(await next.read('a'), _bytes(9000));
      await store.copy('a', 'b');
      await expectLater(
        next.read('b'),
        throwsA(isA<EncryptionKeyRejectedError>()),
      );

      // A write, a metadata change and another key change that land right
      // before the stamp: none is lost.
      // Another instance writes: this one's own writes wait for its copy.
      final other = layer(EncryptionMode.required);
      watched.before = () => other.write('a', _bytes(50, 9));
      await next.copy('a', 'a');
      expect(await next.read('a'), _bytes(50, 9));
      watched.before = () =>
          store.replaceMetadata('a', metadata: {'only': 'this'});
      await expectLater(next.copy('a', 'a'), throwsA(anything));
      expect((await store.head('a'))!.metadata, {'only': 'this'});
      await next.write('a', _bytes(60));
      String? between;
      watched.before = () async {
        final entry = (await store.head('a'))!.metadata[metaSeal]!;
        between = '$entry.x';
        await names.stampCellarNames('a', (m) => {...m, metaSeal: between!});
      };
      await expectLater(next.copy('a', 'a'), throwsA(isA<StorageError>()));
      expect((await store.head('a'))!.metadata[metaSeal], between);
    });

    test('a copy onto its own key that changes no byte keeps the age, and one '
        'that writes the object anew starts it', () async {
      if (store.capabilities.ageStamps is! CellarNamesStamper) return;
      await plantOld('old', _bytes(30));
      final box = layer(
        EncryptionMode.byDefault,
        encryptorFormat: _encryptorFormat,
      );
      final (first, second) = (DateTime.utc(2021), DateTime.utc(2022));
      final scope = StorageScope(box)..writeStamp = () => first;
      await scope.write('sealed', _bytes(5000));
      await scope.write('plain', _bytes(5), const WriteOptions.plaintext());
      scope.writeStamp = () => second;
      for (final (key, age) in [
        ('sealed', first),
        ('plain', second),
        ('old', second),
      ]) {
        await scope.copy(key, key);
        expect((await store.head(key))!.agedFrom, age, reason: key);
      }
      await scope.copy('sealed', 'other');
      expect((await store.head('other'))!.agedFrom, second);
    });

    test('a name of the layer is refused in a caller metadata', () async {
      final box = layer(EncryptionMode.required);
      for (final name in [metaSeal, 'cellar.enc.hint.x', 'cellar.enc.y']) {
        final metadata = {name: 'x'};
        await expectLater(
          box.write('a', _bytes(1), WriteOptions(metadata: metadata)),
          throwsArgumentError,
        );
        await expectLater(
          box.replaceMetadata('a', metadata: metadata),
          throwsArgumentError,
        );
      }
    });
  });

  test('an old encryptor with a headerSize or a chunkMacSize of 0 is '
      'refused when it is given', () {
    for (final (header, mac, name) in [
      (0, 4, 'encryptor.headerSize'),
      (32, 0, 'encryptor.chunkMacSize'),
    ]) {
      expect(
        () => EncryptorFormat(
          encryptor: _Sized(header, mac),
          keyResolver: const FixedKeyResolver('old'),
        ),
        throwsA(isA<ArgumentError>().having((e) => e.name, 'name', name)),
      );
    }
  });

  test('a cellar refuses an encryption layer bound to another bucket, a second '
      'layer, and a mode for no bucket', () {
    final settings = CellarEncryption(
      cipher: testAes256Gcm,
      wrappingKeys: _Keys(),
    );
    EncryptedBackend named(String bucket) => EncryptedBackend(
      inner: InMemoryBackend(),
      bucket: bucket,
      encryption: settings,
    );
    Cellar make(
      StorageBackend backend, {
      CellarEncryption? encryption,
      Map<String, EncryptionMode>? modes,
    }) => Cellar.withBackends(
      {'one': backend},
      defaultBucket: 'one',
      encryption: encryption,
      encryptionModes: modes,
    );
    Matcher refuses(String argument) =>
        throwsA(isA<ArgumentError>().having((e) => e.name, 'name', argument));
    make(named('one'));
    make(_Unbound(named('one')));
    make(InMemoryBackend(), encryption: settings);
    expect(() => make(named('other')), refuses('backends'));
    expect(() => make(_Unbound(named('other'))), refuses('backends'));
    expect(
      () => make(named('one'), encryption: settings),
      refuses('encryption'),
    );
    expect(
      () => make(_Unbound(named('one')), encryption: settings),
      refuses('encryption'),
    );
    expect(
      () => make(
        InMemoryBackend(),
        encryption: settings,
        modes: {'two': EncryptionMode.byDefault},
      ),
      refuses('encryptionModes'),
    );
  });

  test('a metadata change with no condition of the caller never fails as a '
      'condition, and never writes over a record it did not see', () async {
    final settings = CellarEncryption(
      cipher: testAes256Gcm,
      wrappingKeys: _Keys(),
    );
    final store = InMemoryBackend();
    EncryptedBackend layer(StorageBackend over) =>
        EncryptedBackend(inner: over, bucket: 'photos', encryption: settings);
    await layer(store).write('a', _bytes(10));
    final before = (await store.head('a'))!;
    for (final box in <StorageBackend>[
      layer(_Churning(store)),
      LockedBackend(_Churning(store), storeBorn: 2),
    ]) {
      await expectLater(
        box.replaceMetadata('a', metadata: {'title': 'new'}),
        throwsA(isA<WriteBusyError>().having((e) => e.key, 'key', 'a')),
      );
      // The caller's own condition fails as one.
      await expectLater(
        box.replaceMetadata('a', ifMatch: 'x-y'),
        throwsA(isA<PreconditionFailedError>()),
      );
    }
    expect(await store.head('a'), before);
  });

  test('a first write whose bucket mark kept changing is a WriteBusyError '
      'that names its key, never a failed condition', () async {
    final store = InMemoryBackend();
    final racing = _TakesTheMark(store);
    final box = EncryptedBackend(
      inner: racing,
      bucket: 'photos',
      encryption: CellarEncryption(
        cipher: testAes256Gcm,
        wrappingKeys: _Keys(),
      ),
    );
    await expectLater(
      box.write('a', _bytes(10)),
      throwsA(isA<WriteBusyError>().having((e) => e.key, 'key', 'a')),
    );
    expect(racing.tries, greaterThanOrEqualTo(3));
    expect(await store.exists('a'), isFalse);
    racing.taken = false;
    await box.write('a', _bytes(10));
    expect(await box.read('a'), _bytes(10));
  });

  test('a cipher that answers another length after its self-test is a broken '
      'cipher: nothing is stored, and nothing is served', () async {
    final cipher = _BentCipher();
    final store = InMemoryBackend();
    EncryptedBackend open() => EncryptedBackend(
      inner: store,
      bucket: 'photos',
      encryption: CellarEncryption(cipher: cipher, wrappingKeys: _Keys()),
    );
    final broken = throwsA(
      isA<StateError>().having(
        (e) => e.message,
        'message',
        contains('cipher ${cipher.id} '),
      ),
    );
    await open().write('a', _bytes(10));
    for (final by in [-1, 1]) {
      // A grant, a chunk of ten bytes and the end mark.
      for (final plain in [32, 10, 0]) {
        if (plain + by < 0) continue;
        final box = open();
        expect(await box.read('a'), _bytes(10));
        cipher.bend = (sealing: false, plain: plain, by: by);
        await expectLater(box.readStream('a').drain<void>(), broken);
        cipher.bend = (sealing: true, plain: plain, by: by);
        await expectLater(box.write('b', _bytes(10)), broken);
        cipher.bend = null;
        expect(await store.exists('b'), isFalse);
        await box.dispose();
      }
    }
  });

  test('an old object below another, as 1.0.0 stored them in chunks, takes a '
      'metadata change and no copy onto itself', () async {
    final store = InMemoryBackend();
    final body = await _encryptorFormat.encryptor.encryptBytes(
      _bytes(30),
      'old',
    );
    for (final key in ['a', 'a/c']) {
      await store.write('${key}__g0__c0', body);
      await store.write(
        '${key}__manifest',
        Uint8List(0),
        WriteOptions(
          metadata: {
            'generation': '0',
            'chunkCount': '1',
            'totalSize': '${body.length}',
            'encrypted': 'true',
            'originalSize': '30',
          },
        ),
      );
    }
    final box = EncryptedBackend(
      inner: ChunkedBackendUpgrade(oldStore: store, current: store),
      bucket: 'photos',
      encryption: CellarEncryption(
        cipher: testAes256Gcm,
        wrappingKeys: _Keys(),
        encryptorFormat: _encryptorFormat,
      ),
    );
    for (final key in ['a', 'a/c']) {
      await box.replaceMetadata(key, metadata: {'y': key});
      expect((await box.head(key))!.metadata, {'y': key});
      await expectLater(box.copy(key, key), throwsA(isA<KeyConflictError>()));
      expect(await box.read(key), _bytes(30));
    }
    await box.delete('a/c');
    await box.copy('a', 'a');
    expect((await box.head('a'))!.seal, isNotNull);
    expect(await box.read('a'), _bytes(30));
    await box.dispose();
  });

  test('an error names the backend the application gave, also behind the '
      'guard', () async {
    final store = InMemoryBackend(conditions: false);
    final cellar = Cellar.withBackends(
      {'one': store, 'two': InMemoryBackend()},
      defaultBucket: 'one',
      encryption: CellarEncryption(
        cipher: testAes256Gcm,
        wrappingKeys: _Keys(),
      ),
      encryptionModes: {'one': EncryptionMode.none},
    );
    await cellar.open();
    await cellar.write('a', _bytes(3));
    await cellar.write('b', _bytes(3), bucket: 'two');
    for (final (what, call) in <(String, Future<void> Function())>[
      ('verify', () => cellar.verify('a')),
      ('materialize', () => cellar.materialize('a')),
      ('encrypt', () => cellar.write('c', _bytes(3), encrypt: true)),
      ('patch', () => cellar.patchMetadata('a', ifMatch: 'x-y')),
      (
        'copy',
        () => cellar.copy(
          'b',
          'c',
          bucket: 'two',
          toBucket: 'one',
          ifAbsent: true,
        ),
      ),
      (
        'copy of a sealed object',
        () => cellar.copy('b', 'c', bucket: 'two', toBucket: 'one'),
      ),
      ('volume', () => cellar.volumes.forms()),
    ]) {
      await expectLater(
        Future.sync(call),
        throwsA(
          isA<CapabilityMissingError>().having(
            (e) => e.backend,
            'backend',
            'InMemoryBackend',
          ),
        ),
        reason: what,
      );
    }
    await cellar.dispose();
  });

  test('the settings refuse what they cannot use', () {
    final keys = _Keys();
    CellarEncryption make({int chunkSize = 65536, List<SealCipher>? also}) =>
        CellarEncryption(
          cipher: testAes256Gcm,
          wrappingKeys: keys,
          chunkSize: chunkSize,
          alsoReads: also ?? const [],
        );
    expect(make().chunkExponent, 16);
    expect(make(chunkSize: 16777216).chunkExponent, 24);
    for (final size in [0, 1, 2048, 5000, 33554432]) {
      expect(() => make(chunkSize: size), throwsArgumentError);
    }
    expect(() => make(also: [testAes256Gcm]), throwsArgumentError);
    expect(
      () => EncryptedBackend(
        inner: InMemoryBackend(),
        bucket: 'b',
        encryption: make(),
        mode: EncryptionMode.none,
      ),
      throwsArgumentError,
    );
  });
}

/// AES-256-GCM that adds bytes to one kind of answer, or cuts it, when told to.
final class _BentCipher implements SealCipher {
  /// Bends each answer for a plaintext of `plain` bytes by `by` bytes.
  ({bool sealing, int plain, int by})? bend;

  Future<Uint8List> _bent(
    FutureOr<Uint8List> answer, {
    required bool sealing,
  }) async {
    final bytes = await answer;
    final how = bend;
    if (how == null ||
        how.sealing != sealing ||
        bytes.length != how.plain + (sealing ? 16 : 0)) {
      return bytes;
    }
    return Uint8List(bytes.length + how.by)
      ..setRange(0, bytes.length + (how.by < 0 ? how.by : 0), bytes);
  }

  @override
  int get id => testAes256Gcm.id;

  @override
  int get nonceLength => testAes256Gcm.nonceLength;

  @override
  FutureOr<CipherKey> importKey(Uint8List keyBytes) =>
      testAes256Gcm.importKey(keyBytes);

  @override
  Future<Uint8List> seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) => _bent(
    testAes256Gcm.seal(cipherKey, nonce, plaintext, associatedData),
    sealing: true,
  );

  @override
  Future<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) => _bent(
    testAes256Gcm.open(cipherKey, nonce, sealed, associatedData),
    sealing: false,
  );
}

/// A store on which [before] happens once, right before it moves an object.
final class _BeforeMove extends ForwardingBackend
    implements MetadataRewritingMover {
  _BeforeMove(super.inner, this.before);

  Future<void> Function()? before;

  @override
  BackendCapabilities get capabilities {
    final of = inner.capabilities;
    return BackendCapabilities(
      volumes: null,
      mover: this,
      storedBytes: null,
      conditions: of.conditions,
      encryption: of.encryption,
      otherWriters: null,
      verifier: null,
      materializer: null,
      persistence: null,
      clearer: null,
      keyLocks: null,
      storeAccess: null,
      leftovers: null,
      ageStamps: null,
    );
  }

  MetadataRewritingMover get _real =>
      inner.capabilities.mover! as MetadataRewritingMover;

  @override
  Future<void> move(String sourceKey, String destKey) async {
    await before?.call();
    return _real.move(sourceKey, destKey);
  }

  @override
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) async {
    await before?.call();
    return _real.moveRewritingMetadata(sourceKey, destKey, rewrite);
  }
}

/// A store on which [before] runs after the last byte of a streamed write and
/// before its commit: once, or each time when [always] is set.
final class _BeforeCommit extends ForwardingBackend {
  _BeforeCommit(super.inner);

  Future<void> Function()? before;
  bool always = false;

  @override
  BackendCapabilities get capabilities => BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: null,
    conditions: inner.capabilities.conditions,
    encryption: inner.capabilities.encryption,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: null,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
    leftovers: null,
    ageStamps: null,
  );

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    final body = [await for (final part in byteStream) ...part];
    final act = before;
    if (!always) before = null;
    await act?.call();
    return inner.write(key, Uint8List.fromList(body), options);
  }
}

/// Tells the calls that reach the store, its stamps too, and can act right
/// before a stamp.
final class _Stamps extends ForwardingBackend
    implements AgeStamper, CellarNamesStamper {
  _Stamps(super.inner);

  final List<String> calls = [];
  Future<void> Function()? before;

  /// The layer looks at its own mark before each change; that is no call on an
  /// object.
  void _tell(String call, String key) {
    if (!isStateKey(key)) calls.add(call);
  }

  @override
  BackendCapabilities get capabilities {
    final of = inner.capabilities;
    return BackendCapabilities(
      volumes: null,
      mover: null,
      storedBytes: null,
      conditions: of.conditions,
      encryption: of.encryption,
      otherWriters: null,
      verifier: null,
      materializer: null,
      persistence: null,
      clearer: null,
      keyLocks: null,
      storeAccess: null,
      leftovers: null,
      ageStamps: this,
    );
  }

  @override
  Future<ObjectInfo?> head(String key) {
    _tell('head', key);
    return super.head(key);
  }

  @override
  Future<Uint8List> read(String key) {
    _tell('read', key);
    return super.read(key);
  }

  @override
  Stream<List<int>> readStream(String key) {
    _tell('readStream', key);
    return super.readStream(key);
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) {
    _tell('readRange', key);
    return super.readRange(key, start: start, length: length);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) {
    _tell('writeStream', key);
    return super.writeStream(key, byteStream, options);
  }

  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) => inner.capabilities.ageStamps!.stamp(
    key,
    agedFrom: agedFrom,
    ifMatch: ifMatch,
  );

  @override
  Future<void> stampCellarNames(
    String key,
    Map<String, String> Function(Map<String, String> metadata) rewrite, {
    String? ifMatch,
    bool durable = true,
  }) async {
    calls.add('stamp');
    final act = before;
    before = null;
    await act?.call();
    return (inner.capabilities.ageStamps! as CellarNamesStamper)
        .stampCellarNames(key, rewrite, ifMatch: ifMatch, durable: durable);
  }
}

/// A store whose mover can move and nothing more, as an application's own.
final class _OnlyMoves extends ForwardingBackend implements ObjectMover {
  _OnlyMoves(super.inner);

  @override
  BackendCapabilities get capabilities {
    final of = inner.capabilities;
    return BackendCapabilities(
      volumes: null,
      mover: this,
      storedBytes: null,
      conditions: of.conditions,
      encryption: of.encryption,
      otherWriters: null,
      verifier: null,
      materializer: null,
      persistence: null,
      clearer: null,
      keyLocks: null,
      storeAccess: null,
      leftovers: null,
      ageStamps: of.ageStamps,
    );
  }

  @override
  Future<void> move(String sourceKey, String destKey) =>
      inner.capabilities.mover!.move(sourceKey, destKey);
}

/// A store that counts how often the names of its records are gone through, as
/// each parse of a seal entry does once.
final class _CountingRecords extends ForwardingBackend {
  _CountingRecords(super.inner);

  int looks = 0;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await inner.head(key);
    return info?.copyWith(metadata: _CountedNames(info.metadata, this));
  }
}

final class _CountedNames extends MapView<String, String> {
  _CountedNames(super.map, this._of);

  final _CountingRecords _of;

  @override
  Iterable<String> get keys {
    _of.looks++;
    return super.keys;
  }
}

/// A store whose object is another version at each look.
final class _Churning extends ForwardingBackend {
  _Churning(super.inner);

  int _heads = 0;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<ObjectInfo?> head(String key) async =>
      (await inner.head(key))?.copyWith(etag: 'churn-${++_heads}');
}

/// A store where another instance changes the encryption mark before every
/// write of it, while [taken].
final class _TakesTheMark extends ForwardingBackend {
  _TakesTheMark(super.inner);

  bool taken = true;
  int tries = 0;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    if (taken && key == encryptedStateKey) {
      tries++;
      throw PreconditionFailedError(key, expected: options.ifMatch);
    }
    return super.write(key, bytes, options);
  }
}
