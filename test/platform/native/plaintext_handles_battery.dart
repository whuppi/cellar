// Laws of plan A9, group 7: a decrypted handle belongs to the instance that
// made it. The encryption layer hands its plaintext to the backend's own
// handles folder, which the backend's owner lock guards, and no instance
// removes a handle of another. Runs on the volatile disk, so two instances
// share one disk as two processes share one folder.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/decorators/encrypted/format/encrypted_ladder.dart'
    show decryptTempMarker, isDecryptedTempKey;
import 'package:cellar/src/rules/key_validation.dart' as keys;
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/test_seal_ciphers.dart';
import '../../harness/test_encryption.dart';
import '../../harness/file_of.dart';
import '../../harness/volatile_file_system.dart';
import '../../harness/whole_second_disk.dart';

Uint8List _text(String s) => Uint8List.fromList(s.codeUnits);

/// Cipher 1, counting the decrypts that give one of [_bodies], the plaintexts
/// of a test: each is one chunk. The layer opens grants and end marks with the
/// same cipher, and tests the cipher itself before the first use.
final class _CountingCipher implements SealCipher {
  _CountingCipher(this._bodies);

  final Set<String> _bodies;
  int decrypts = 0;

  @override
  int get id => testAes256Gcm.id;

  @override
  int get nonceLength => testAes256Gcm.nonceLength;

  @override
  FutureOr<CipherKey> importKey(Uint8List keyBytes) =>
      testAes256Gcm.importKey(keyBytes);

  @override
  FutureOr<Uint8List> seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) => testAes256Gcm.seal(cipherKey, nonce, plaintext, associatedData);

  @override
  Future<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) async {
    final opened = await testAes256Gcm.open(
      cipherKey,
      nonce,
      sealed,
      associatedData,
    );
    if (_bodies.contains(String.fromCharCodes(opened))) decrypts++;
    return opened;
  }
}

/// One process's instance of the layer over [disk]: its own backends, which
/// [die] lets go of as a killed process does, leaving its handles behind.
final class _Instance {
  _Instance(this.disk, {SealCipher? cipher, WrappingKeys? wrappingKeys})
    : inner = fileSystemBackendWithSeams('/data', os: disk),
      plain = fileSystemBackendWithSeams('/plain', os: disk),
      _encryption = testEncryption(cipher: cipher, wrappingKeys: wrappingKeys);

  final VolatileFileSystem disk;
  final FileSystemBackend inner;
  final FileSystemBackend plain;
  final CellarEncryption _encryption;

  late final EncryptedBackend layer = encryptedOver(
    inner,
    encryption: _encryption,
    plaintextStore: plain,
  );

  Future<void> die() async {
    await inner.dispose();
    await plain.dispose();
  }
}

/// An inner store whose first delete of a decrypted temp fails.
final class _RefusesDeleteOnce extends ForwardingBackend {
  _RefusesDeleteOnce(super.inner);

  bool refused = false;

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    if (!refused && isDecryptedTempKey(key)) {
      refused = true;
      throw WriteError(key, cause: 'injected');
    }
    return inner.delete(key, ifMatch: ifMatch);
  }
}

/// A plaintext store whose sweep fails.
final class _RefusesSweep extends ForwardingBackend implements LeftoverSweeper {
  _RefusesSweep(super.inner);

  @override
  BackendCapabilities get capabilities => BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: null,
    conditions: inner.capabilities.conditions,
    encryption: inner.capabilities.encryption,
    otherWriters: null,
    verifier: null,
    materializer: inner.capabilities.materializer,
    persistence: null,
    leftovers: this,
    ageStamps: null,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );

  @override
  Future<void> sweep({DateTime? deletionNow}) async =>
      throw const WriteError('', cause: 'injected');
}

/// A plaintext store whose first fill of a handle fails, and counts fills.
final class _FailOnceStore extends ForwardingBackend
    implements ObjectMaterializer {
  _FailOnceStore(super.inner);

  int fills = 0;

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: null,
    conditions: inner.capabilities.conditions,
    encryption: inner.capabilities.encryption,
    otherWriters: null,
    verifier: null,
    materializer: this,
    persistence: null,
    leftovers: inner.capabilities.leftovers,
    ageStamps: inner.capabilities.ageStamps,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );

  @override
  Future<MaterializedObject> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) => inner.capabilities.materializer!.materialize(
    key,
    decrypt: decrypt,
    privateCopy: privateCopy,
  );

  @override
  Future<MaterializedObject> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) async {
    fills++;
    if (fills == 1) {
      await for (final _ in stream) {}
      throw WriteError(key, cause: 'the first fill fails');
    }
    return inner.capabilities.materializer!.materializeStream(stream, key: key);
  }
}

/// The owner files in the plaintext store on [disk]: one per instance that
/// still holds its owner lock.
Future<List<String>> _ownerFiles(VolatileFileSystem disk) async {
  const owners = '/plain/${keys.reservedFolderName}/owners';
  if (!await disk.folderExists(owners)) return const [];
  return [
    await for (final entry in disk.listFolder(owners, recursive: false))
      if (entry.isFile) entry.path,
  ];
}

/// The files under a handles folder of either store on [disk].
Future<List<String>> _handleFiles(VolatileFileSystem disk) async => [
  for (final root in ['/data', '/plain'])
    if (await disk.folderExists(root))
      await for (final entry in disk.listFolder(root, recursive: true))
        if (entry.isFile && entry.path.contains('/handles/')) entry.path,
];

void registerPlaintextHandlesTests() {
  group(
    'A9 group 7: a decrypted handle belongs to the instance that made it',
    () {
      test("a second instance's first materialize leaves the first instance's "
          'handles readable, on a filesystem that refuses links', () async {
        final disk = VolatileFileSystem()..refuseHardLinks = true;
        final a = _Instance(disk);
        final content = _text('plain bytes');
        await a.layer.write('k', content);
        final shared = fileOf(
          await a.layer.capabilities.materializer!.materialize('k'),
        );
        final privateCopy = fileOf(
          await a.layer.capabilities.materializer!.materialize(
            'k',
            privateCopy: true,
          ),
        );

        final b = _Instance(disk);
        final bShared = fileOf(
          await b.layer.capabilities.materializer!.materialize('k'),
        );
        expect(await disk.readFile(shared.path), content);
        expect(await disk.readFile(privateCopy.path), content);

        await bShared.dispose();
        await shared.dispose();
        await privateCopy.dispose();
      });

      test("a dead instance's plaintext goes at the next sweep, the clock "
          'frozen', () async {
        final now = DateTime.utc(2026, 12, 16);
        final disk = VolatileFileSystem(now: () => now)..refuseHardLinks = true;
        final a = _Instance(disk);
        await a.layer.write('k', _text('plain bytes'));
        final shared = fileOf(
          await a.layer.capabilities.materializer!.materialize('k'),
        );
        final privateCopy = fileOf(
          await a.layer.capabilities.materializer!.materialize(
            'k',
            privateCopy: true,
          ),
        );
        // The process ends: its locks go, its handles stay on the disk.
        final killed = disk.afterKill();

        final b = _Instance(killed);
        await b.layer.capabilities.materializer!
            .materialize('k', privateCopy: true)
            .then((h) => h.dispose());
        await b.plain.capabilities.leftovers!.sweep();
        await b.inner.capabilities.leftovers!.sweep();

        expect(
          await killed.fileExists(privateCopy.path),
          isFalse,
          reason: 'the owner is dead, so its privateCopy handle goes',
        );
        expect(
          await killed.fileExists(shared.path),
          isFalse,
          reason: 'the owner is dead, so its shared handle goes',
        );
      });

      test(
        "a dead instance's plaintext is gone once the first call of the next "
        'one has returned, with no materialize',
        () async {
          final disk = VolatileFileSystem()..refuseHardLinks = true;
          final a = _Instance(disk);
          await a.layer.write('k', _text('plain bytes'));
          final left = fileOf(
            await a.layer.capabilities.materializer!.materialize('k'),
          );
          final killed = disk.afterKill();
          expect(await killed.fileExists(left.path), isTrue);

          final b = _Instance(killed);
          await b.layer.head('k');

          expect(await _handleFiles(killed), isEmpty);
          expect(await _ownerFiles(killed), isEmpty);
        },
      );

      test(
        "the layer's own sweep removes the plaintext of an instance that "
        'died after this one opened, and leaves that of a live one',
        () async {
          final disk = VolatileFileSystem()..refuseHardLinks = true;
          final live = _Instance(disk);
          await live.layer.write('k', _text('plain bytes'));
          final held = fileOf(
            await live.layer.capabilities.materializer!.materialize('k'),
          );
          final b = _Instance(disk);
          await b.layer.head('k');
          expect(
            await disk.fileExists(held.path),
            isTrue,
            reason: 'the opening of another instance leaves a held file',
          );

          // What a process that died meanwhile leaves: its owner file with no
          // lock on it, and its handle.
          const dead = '00112233445566ff';
          const root = '/plain/${keys.reservedFolderName}';
          await disk.writeFile('$root/owners/$dead', Uint8List(0));
          await disk.createFolder('$root/handles/$dead');
          await disk.createFolder('$root/handles/$dead/0');
          await disk.writeFile('$root/handles/$dead/0/k', _text('plain bytes'));

          await b.layer.capabilities.leftovers!.sweep();

          expect(await _handleFiles(disk), [held.path]);
          expect(await disk.fileExists('$root/owners/$dead'), isFalse);
          await held.dispose();
        },
      );

      test('an opening and a sweep make no plaintext store', () async {
        final disk = VolatileFileSystem();
        final a = _Instance(disk);
        await a.layer.write('k', _text('plain bytes'));
        final before = disk.mutations;

        final b = _Instance(disk);
        await b.layer.head('k');
        await b.layer.capabilities.leftovers!.sweep();

        expect(disk.mutations, before);
        expect(await disk.folderExists('/plain'), isFalse);
      });

      test('a plaintext store that cannot be swept fails no read, and the '
          "layer's sweep names its error", () async {
        final disk = VolatileFileSystem();
        final a = _Instance(disk);
        await a.layer.write('k', _text('plain bytes'));
        final b = _Instance(disk);
        final layer = encryptedOver(
          b.inner,
          encryption: testEncryption(),
          plaintextStore: _RefusesSweep(b.plain),
        );

        expect(await layer.read('k'), _text('plain bytes'));
        await expectLater(
          layer.capabilities.leftovers!.sweep(),
          throwsA(
            isA<WriteError>().having((e) => e.cause, 'cause', 'injected'),
          ),
        );
      });

      test('a live handle survives a clock a year ahead and a sweep by another '
          'instance', () async {
        var clock = DateTime.utc(2026, 12, 16);
        final disk = VolatileFileSystem(now: () => clock)
          ..refuseHardLinks = true;
        final a = _Instance(disk);
        await a.layer.write('k', _text('plain bytes'));
        final shared = fileOf(
          await a.layer.capabilities.materializer!.materialize('k'),
        );
        final privateCopy = fileOf(
          await a.layer.capabilities.materializer!.materialize(
            'k',
            privateCopy: true,
          ),
        );

        clock = DateTime.utc(2027, 12, 16);
        final b = _Instance(disk);
        await b.plain.capabilities.leftovers!.sweep();
        await b.inner.capabilities.leftovers!.sweep();
        await b.layer.capabilities.materializer!
            .materialize('k', privateCopy: true)
            .then((h) => h.dispose());

        expect(await disk.fileExists(shared.path), isTrue);
        expect(await disk.fileExists(privateCopy.path), isTrue);
        await shared.dispose();
        await privateCopy.dispose();
      });

      test('2.0.0 writes no key of its own into either store, after any mix of '
          'shared and privateCopy materializes and disposes', () async {
        final disk = VolatileFileSystem();
        final a = _Instance(disk);
        await a.layer.write('k', _text('one'));
        await a.layer.write('j', _text('two'));
        final h1 = await a.layer.capabilities.materializer!.materialize('k');
        final h2 = await a.layer.capabilities.materializer!.materialize(
          'k',
          privateCopy: true,
        );
        final h3 = await a.layer.capabilities.materializer!.materialize('j');
        await h1.dispose();

        expect(
          (await listAll(a.plain, '')).map((o) => o.key),
          isEmpty,
          reason: 'the plaintext store holds no object while a handle is held',
        );
        expect(
          (await listAll(a.inner, '')).map((o) => o.key),
          unorderedEquals([keys.encryptedStateKey, 'j', 'k']),
        );

        await h2.dispose();
        await h3.dispose();
        expect((await listAll(a.plain, '')).map((o) => o.key), isEmpty);
        expect(
          (await listAll(a.inner, '')).map((o) => o.key),
          unorderedEquals([keys.encryptedStateKey, 'j', 'k']),
        );
      });

      test('nothing at rest after the last dispose: no handles folder holds a '
          'file of this instance', () async {
        final disk = VolatileFileSystem();
        final a = _Instance(disk);
        await a.layer.write('k', _text('plain bytes'));
        final shared = await a.layer.capabilities.materializer!.materialize(
          'k',
        );
        final privateCopy = await a.layer.capabilities.materializer!
            .materialize('k', privateCopy: true);
        expect(await _handleFiles(disk), isNotEmpty, reason: 'premise');

        await shared.dispose();
        await privateCopy.dispose();
        expect(await _handleFiles(disk), isEmpty);
      });

      test(
        'two materializes of one etag decrypt once; after a rewrite a new '
        'materialize decrypts again and the old handle keeps the old bytes',
        () async {
          final disk = VolatileFileSystem();
          final counting = _CountingCipher({'first', 'second!'});
          final a = _Instance(disk, cipher: counting);
          await a.layer.write('k', _text('first'));
          final h1 = fileOf(
            await a.layer.capabilities.materializer!.materialize('k'),
          );
          final h2 = fileOf(
            await a.layer.capabilities.materializer!.materialize('k'),
          );
          expect(
            counting.decrypts,
            1,
            reason:
                'the second materialize of one etag shares the first decrypt',
          );

          await a.layer.write('k', _text('second!'));
          final h3 = fileOf(
            await a.layer.capabilities.materializer!.materialize('k'),
          );
          expect(counting.decrypts, 2, reason: 'a new etag is decrypted again');
          expect(await disk.readFile(h1.path), _text('first'));
          expect(await disk.readFile(h2.path), _text('first'));
          expect(await disk.readFile(h3.path), _text('second!'));

          await h1.dispose();
          await h2.dispose();
          await h3.dispose();
        },
      );

      test('a write that lands during the decrypt gives a handle of the new '
          'bytes and no handle of mixed bytes', () async {
        final disk = VolatileFileSystem();
        final a = _Instance(disk);
        final writer = _Instance(disk);
        await a.layer.write('k', _text('old-bytes!'));
        disk.hook = () => writer.layer.write('k', _text('new-bytes!'));

        final handle = fileOf(
          await a.layer.capabilities.materializer!.materialize('k'),
        );
        expect(await disk.readFile(handle.path), _text('new-bytes!'));
        await handle.dispose();
      });

      test("a 1.0.0 leftover in the bucket is removed when the bucket opens, "
          "and a caller's own object is never taken for one", () async {
        final disk = VolatileFileSystem();
        final a = _Instance(disk);
        final leftover = 'k${decryptTempMarker}1700000000000000-0';
        await a.inner.write(
          leftover,
          _text('plaintext'),
          const WriteOptions(
            encrypt: false,
            metadata: {'source': 'decrypt-fresh'},
          ),
        );
        await a.inner.write(
          'own${decryptTempMarker}x',
          _text('mine'),
          const WriteOptions(encrypt: false),
        );
        await a.inner.write(
          'shape${decryptTempMarker}2-1',
          _text('mine too'),
          const WriteOptions(encrypt: false),
        );

        // The first operation of the layer is its opening step.
        await a.layer.exists('k');
        await a.layer.write('k', _text('data'));
        final h = await a.layer.capabilities.materializer!.materialize(
          'k',
          privateCopy: true,
        );
        final keys = (await listAll(a.inner, '')).map((o) => o.key).toSet();
        expect(keys, isNot(contains(leftover)));
        expect(
          keys,
          containsAll([
            'k',
            'own${decryptTempMarker}x',
            'shape${decryptTempMarker}2-1',
          ]),
        );
        await h.dispose();
      });

      test("a directly used layer removes a 1.0.0 leftover at its first "
          'operation, with no call', () async {
        final disk = VolatileFileSystem();
        final a = _Instance(disk);
        const leftover = 'k${decryptTempMarker}1700000000000000-0';
        await a.inner.write(
          leftover,
          _text('plaintext'),
          const WriteOptions(
            encrypt: false,
            metadata: {'source': 'decrypt-fresh'},
          ),
        );

        await a.layer.exists('k');

        expect(await a.inner.exists(leftover), isFalse);
      });

      test(
        'a stream that fails part-way leaves no file in a handles folder',
        () async {
          final disk = VolatileFileSystem();
          final a = _Instance(disk);
          Stream<List<int>> failing() async* {
            yield _text('part');
            throw StateError('the source failed');
          }

          await expectLater(
            a.layer.capabilities.materializer!.materializeStream(
              failing(),
              key: 'k',
            ),
            throwsStateError,
          );
          expect(await _handleFiles(disk), isEmpty);
        },
      );

      test('concurrent materializes of one etag share one decrypt', () async {
        final disk = VolatileFileSystem();
        final counting = _CountingCipher({'shared'});
        final a = _Instance(disk, cipher: counting);
        await a.layer.write('k', _text('shared'));

        final handles = await Future.wait([
          a.layer.capabilities.materializer!.materialize('k'),
          a.layer.capabilities.materializer!.materialize('k'),
          a.layer.capabilities.materializer!.materialize('k'),
        ]);
        expect(counting.decrypts, 1);
        for (final h in handles) {
          expect(await disk.readFile(fileOf(h).path), _text('shared'));
          await h.dispose();
        }
      });

      test(
        'a materialize asks for the encryption key, also when another caller '
        'holds a handle of the same bytes',
        () async {
          final disk = VolatileFileSystem();
          final wrappingKeys = TestWrappingKeys();
          final a = _Instance(disk, wrappingKeys: wrappingKeys);
          await a.layer.write('k', _text('secret'));
          final held = await a.layer.capabilities.materializer!.materialize(
            'k',
          );
          wrappingKeys.locked = true;
          final noKey = throwsA(
            isA<EncryptionKeyMissingError>().having((e) => e.key, 'key', 'k'),
          );
          await expectLater(a.layer.read('k'), noKey);
          await expectLater(
            a.layer.capabilities.materializer!.materialize('k'),
            noKey,
          );
          await expectLater(
            a.layer.capabilities.materializer!.materialize(
              'k',
              privateCopy: true,
            ),
            noKey,
          );
          // The handle that was given out stays its holder's.
          expect(await disk.readFile(fileOf(held).path), _text('secret'));
          await held.dispose();
          expect(await _handleFiles(disk), isEmpty);
        },
      );

      test('a shared handle stays until its last holder is disposed', () async {
        final disk = VolatileFileSystem();
        final a = _Instance(disk);
        await a.layer.write('k', _text('held'));
        final first = await a.layer.capabilities.materializer!.materialize('k');
        final second = fileOf(
          await a.layer.capabilities.materializer!.materialize('k'),
        );

        await first.dispose();
        expect(await disk.readFile(second.path), _text('held'));
        await second.dispose();
        expect(await _handleFiles(disk), isEmpty);
      });

      test(
        'a shared decrypt that failed is not kept: a caller after the failure '
        'decrypts again',
        () async {
          final disk = VolatileFileSystem();
          final store = _FailOnceStore(
            fileSystemBackendWithSeams('/plain', os: disk),
          );
          final a = _Instance(disk);
          final layer = encryptedOver(a.inner, plaintextStore: store);
          await layer.write('k', _text('after the failure'));

          final failing = layer.capabilities.materializer!.materialize('k');
          final joining = layer.capabilities.materializer!.materialize('k');
          await expectLater(failing, throwsA(isA<StorageError>()));
          final handle = fileOf(await joining);
          expect(await disk.readFile(handle.path), _text('after the failure'));
          expect(store.fills, 2);
          await handle.dispose();
        },
      );

      test('a handle outlives its backend: after the backend is disposed and a '
          'second instance sweeps, the handle still reads its bytes', () async {
        final disk = VolatileFileSystem();
        final a = _Instance(disk);
        await a.layer.write('k', _text('held past dispose'));
        final shared = fileOf(
          await a.layer.capabilities.materializer!.materialize('k'),
        );
        final privateCopy = fileOf(
          await a.layer.capabilities.materializer!.materialize(
            'k',
            privateCopy: true,
          ),
        );
        await a.die();

        final b = _Instance(disk);
        await b.plain.capabilities.leftovers!.sweep();
        await b.inner.capabilities.leftovers!.sweep();

        expect(await disk.readFile(shared.path), _text('held past dispose'));
        expect(
          await disk.readFile(privateCopy.path),
          _text('held past dispose'),
        );
        await shared.dispose();
        await privateCopy.dispose();
      });

      test('a handle disposed after its backend removes its file, and then the '
          'owner is free', () async {
        final disk = VolatileFileSystem();
        final a = _Instance(disk);
        await a.layer.write('k', _text('released'));
        final handle = fileOf(
          await a.layer.capabilities.materializer!.materialize('k'),
        );
        await a.die();
        await handle.dispose();

        expect(await disk.fileExists(handle.path), isFalse);
        expect(await _ownerFiles(disk), isEmpty, reason: 'the owner let go');
        final b = _Instance(disk);
        await b.plain.capabilities.leftovers!.sweep();
        expect(await _handleFiles(disk), isEmpty);
      });

      test(
        'a process that ends with a live handle: the next sweep removes it',
        () async {
          final disk = VolatileFileSystem();
          final a = _Instance(disk);
          await a.layer.write('k', _text('left behind'));
          final handle = fileOf(
            await a.layer.capabilities.materializer!.materialize('k'),
          );
          final killed = disk.afterKill();

          final b = _Instance(killed);
          await b.plain.capabilities.leftovers!.sweep();
          expect(await killed.fileExists(handle.path), isFalse);
        },
      );

      test('a materialize after the last release decrypts again', () async {
        final disk = VolatileFileSystem();
        final counting = _CountingCipher({'again'});
        final a = _Instance(disk, cipher: counting);
        await a.layer.write('k', _text('again'));
        await (await a.layer.capabilities.materializer!.materialize('k'))
            .dispose();
        final h = fileOf(
          await a.layer.capabilities.materializer!.materialize('k'),
        );
        expect(counting.decrypts, 2);
        expect(await disk.readFile(h.path), _text('again'));
        await h.dispose();
      });

      test('colliding keys a/b and a_b keep their own handles', () async {
        final disk = VolatileFileSystem();
        final a = _Instance(disk);
        await a.layer.write('a/b', _text('slash'));
        await a.layer.write('a_b', _text('under'));
        final slash = fileOf(
          await a.layer.capabilities.materializer!.materialize('a/b'),
        );
        final under = fileOf(
          await a.layer.capabilities.materializer!.materialize('a_b'),
        );
        expect(await disk.readFile(slash.path), _text('slash'));
        expect(await disk.readFile(under.path), _text('under'));
        await slash.dispose();
        await under.dispose();
      });

      test('two writes of one key, one modification time: the handle holds the '
          'second bytes', () async {
        final disk = wholeSecondDisk(
          DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456),
        );
        final a = _Instance(disk);
        await a.layer.write('k', _text('first-body'));
        final first = fileOf(
          await a.layer.capabilities.materializer!.materialize('k'),
        );
        await a.layer.write('k', _text('other-body'));
        final second = fileOf(
          await a.layer.capabilities.materializer!.materialize('k'),
        );
        expect(await disk.readFile(first.path), _text('first-body'));
        expect(await disk.readFile(second.path), _text('other-body'));
        await first.dispose();
        await second.dispose();
      });

      test('the leftovers rung writes its own mark, hidden from listings, and '
          'leaves a leftover that appears after it', () async {
        final disk = VolatileFileSystem();
        final a = _Instance(disk);
        await a.layer.write('k', _text('data'));

        expect(await a.inner.exists(keys.encryptedStateKey), isTrue);
        expect(
          utf8.decode(await a.inner.read(keys.encryptedStateKey)),
          '{"v":2,"born":2,"minor":0}',
        );
        expect((await listAll(a.layer, '')).map((o) => o.key), ['k']);
        expect(
          (await a.layer.listPage('', limit: 10)).entries.map((e) => e.key),
          ['k'],
        );
        expect(await a.layer.walk('').map((e) => e.key).toList(), ['k']);

        final later = 'j${decryptTempMarker}1700000000000000-0';
        await a.inner.write(
          later,
          _text('temp'),
          const WriteOptions(
            encrypt: false,
            metadata: {'source': 'decrypt-fresh'},
          ),
        );
        final b = _Instance(disk);
        await b.layer.exists('k');
        expect(await b.inner.exists(later), isTrue);
        expect(
          utf8.decode(await b.inner.read(keys.encryptedStateKey)),
          '{"v":2,"born":2,"minor":0}',
        );
        await a.die();
        await b.die();
      });

      test('a failed delete of a leftover leaves no mark, hides it, and the '
          'next open removes it', () async {
        final disk = VolatileFileSystem();
        final inner = fileSystemBackendWithSeams('/data', os: disk);
        final plain = fileSystemBackendWithSeams('/plain', os: disk);
        const leftover = 'k${decryptTempMarker}1700000000000000-0';
        await inner.write(
          leftover,
          _text('plaintext'),
          const WriteOptions(
            encrypt: false,
            metadata: {'source': 'decrypt-fresh'},
          ),
        );
        final refusing = _RefusesDeleteOnce(inner);
        final first = encryptedOver(refusing, plaintextStore: plain);
        await first.exists('k');
        expect(refusing.refused, isTrue);
        expect(await inner.exists(leftover), isTrue);
        expect(
          await inner.exists(keys.encryptedStateKey),
          isFalse,
          reason: 'no mark while the rung is unfinished',
        );
        expect((await listAll(first, '')).map((o) => o.key), isEmpty);
        await first.dispose();

        final second = encryptedOver(inner, plaintextStore: plain);
        await second.exists('k');
        expect(await inner.exists(leftover), isFalse);
        expect(await inner.exists(keys.encryptedStateKey), isTrue);
        await second.dispose();
        await inner.dispose();
        await plain.dispose();
      });

      test('a mark without born reads as 1 and a rewrite keeps unknown '
          'fields', () async {
        final disk = VolatileFileSystem();
        final inner = fileSystemBackendWithSeams('/data', os: disk);
        await inner.write(
          keys.encryptedStateKey,
          _text('{"v":1,"future":"keep"}'),
          const WriteOptions(encrypt: false),
        );
        final layer = encryptedOver(inner);
        await layer.write('k', _text('data'));
        final mark = jsonDecode(
          utf8.decode(await inner.read(keys.encryptedStateKey)),
        ) as Map<String, Object?>;
        expect(mark, {'v': 2, 'born': 1, 'minor': 0, 'future': 'keep'});
        await layer.dispose();
        await inner.dispose();
      });

      test('a mark of a newer version refuses the store, changes nothing, and '
          'clearing the bucket is refused too', () async {
        final disk = VolatileFileSystem();
        final inner = fileSystemBackendWithSeams('/data', os: disk);
        final plain = fileSystemBackendWithSeams('/plain', os: disk);
        await inner.write(
          keys.encryptedStateKey,
          _text('{"v":3}'),
          const WriteOptions(encrypt: false),
        );
        final layer = encryptedOver(inner, plaintextStore: plain);
        final refused = throwsA(
          isA<IncompatibleStoreError>()
              .having((e) => e.found, 'found', 3)
              .having((e) => e.opensOldest, 'opensOldest', 1)
              .having((e) => e.opensNewest, 'opensNewest', 2),
        );
        await expectLater(layer.exists('k'), refused);
        await expectLater(layer.write('k', _text('data')), refused);
        await expectLater(layer.read('k'), refused);

        // Nothing changed.
        expect(
          utf8.decode(await inner.read(keys.encryptedStateKey)),
          '{"v":3}',
        );
        expect(await inner.exists('k'), isFalse);

        // clearBucket is refused too: the inner store keeps its files and the
        // newer state mark.
        await expectLater(layer.capabilities.clearer!.clear(), refused);
        expect(await inner.exists('k'), isFalse);
        expect(
          utf8.decode(await inner.read(keys.encryptedStateKey)),
          '{"v":3}',
        );
        await layer.dispose();
        await inner.dispose();
        await plain.dispose();
      });

      test(
        'a present state mark that cannot be read throws '
        'CorruptedRecordError and leaves the inner store unchanged',
        () async {
          final disk = VolatileFileSystem();
          final inner = fileSystemBackendWithSeams('/data', os: disk);
          await inner.write(
            keys.encryptedStateKey,
            _text('{"v":2,'),
            const WriteOptions(encrypt: false),
          );
          final keysBefore = [for (final o in await listAll(inner, '')) o.key];
          final markBefore = await inner.read(keys.encryptedStateKey);
          final layer = encryptedOver(inner);
          await expectLater(
            layer.exists('k'),
            throwsA(isA<CorruptedRecordError>()),
          );
          await expectLater(
            layer.write('k', _text('data')),
            throwsA(isA<CorruptedRecordError>()),
          );
          expect([for (final o in await listAll(inner, '')) o.key], keysBefore);
          expect(await inner.read(keys.encryptedStateKey), markBefore);
          expect(await inner.exists('k'), isFalse);
          await layer.dispose();
          await inner.dispose();
        },
      );
    },
  );

  // Without file locks nobody can tell a held file from one a crash left. An
  // opening removes both, since the other choice leaves decrypted bytes at
  // rest; a sweep of a running instance removes neither.
  group('a decrypted handle on a system without file locks', () {
    for (final own in [true, false]) {
      final where = own ? 'the plaintext store' : 'the bucket';
      test('an opening takes the file another instance holds in $where, and a '
          'later sweep takes none', () async {
        final disk = VolatileFileSystem()..lockSupported = false;
        EncryptedBackend open() => encryptedOver(
          fileSystemBackendWithSeams('/data', os: disk),
          plaintextStore: own
              ? fileSystemBackendWithSeams('/plain', os: disk)
              : null,
        );
        final a = open();
        await a.write('k', _text('plain bytes'));
        final before = fileOf(
          await a.capabilities.materializer!.materialize('k'),
        );
        expect(await _handleFiles(disk), [before.path]);

        final b = open();
        await b.head('k');
        expect(await _handleFiles(disk), isEmpty);

        final after = fileOf(
          await a.capabilities.materializer!.materialize(
            'k',
            privateCopy: true,
          ),
        );
        await b.capabilities.leftovers!.sweep();
        expect(await _handleFiles(disk), [after.path]);
      });
    }
  });
}
