// Behavior matrix for `StorageBackend.materialize` per the
// cellar_reimagination.md spec.
//
// Covers every row of the (backend × encrypted × decrypt × exclusive)
// matrix that's runnable off-device:
//
// - Local, unencrypted, exclusive=false → a hard link of the file (no copy)
// - Local, unencrypted, exclusive=true  → copy to temp (caller owns)
// - Encrypted + decrypt=true, exclusive=false → decrypt to cache; reused
// - Encrypted + decrypt=true, exclusive=true  → decrypt fresh; release cleans
// - Encrypted + decrypt=false → raw ciphertext path (no decryption)
//
// IndexedDB is web-only; tested by interface contract conformance
// when a web test harness is wired up. Not exercised here.

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

import '../../harness/file_of.dart';
import '../../harness/system_path.dart';
import '../../harness/timeouts.dart';

// ══════════════════════════════════════════════════════════════════════════
// Helpers
// ══════════════════════════════════════════════════════════════════════════

Future<Directory> _makeTempDir(String prefix) =>
    Directory.systemTemp.createTemp('cellar_matrix_$prefix');

/// Minimal fake encryptor with identifiable "ENC{...}" wrapping — sufficient
/// to prove the encrypted path decrypts vs. not. Does NOT implement real
/// cryptography; tests are about the materialize plumbing, not crypto
/// correctness (that's covered by the real EncryptedBackend tests).
class _FakeObjectEncryptor implements ObjectEncryptor {
  static final _magic = Uint8List.fromList('ENC{'.codeUnits);
  static final _close = Uint8List.fromList('}'.codeUnits);

  @override
  int get headerSize => _magic.length;

  // The closing byte plays the part of the chunk's MAC, so the bytes alone
  // say where the plaintext ends.
  @override
  int get chunkMacSize => _close.length;

  @override
  bool isEncrypted(Uint8List bytes) {
    if (bytes.length < _magic.length) return false;
    for (var i = 0; i < _magic.length; i++) {
      if (bytes[i] != _magic[i]) return false;
    }
    return true;
  }

  @override
  Future<Uint8List> encryptBytes(
    Uint8List plain,
    Object key, {
    int chunkSize = 262144,
  }) async {
    return Uint8List.fromList([..._magic, ...plain, ..._close]);
  }

  @override
  Future<Uint8List> decryptBytes(Uint8List bytes, Object key) async {
    return Uint8List.fromList(
      bytes.sublist(_magic.length, bytes.length - _close.length),
    );
  }

  @override
  Stream<List<int>> encryptStream(
    Stream<List<int>> plain,
    Object key, {
    int chunkSize = 262144,
  }) async* {
    yield _magic;
    await for (final chunk in plain) {
      yield chunk;
    }
    yield _close;
  }

  @override
  Stream<List<int>> decryptStream(
    Stream<List<int>> ciphertext,
    Object key,
  ) async* {
    // The encrypted adapter uses readRange + decryptChunk, not this
    // method. Unused in tests; kept to satisfy the interface.
    final builder = BytesBuilder();
    await for (final chunk in ciphertext) {
      builder.add(chunk);
    }
    yield (await decryptBytes(builder.takeBytes(), key)).toList();
  }

  @override
  Future<Uint8List> decryptChunk(
    Uint8List chunk,
    Object key,
    Uint8List nonce,
    int index, {
    required bool isFinalChunk,
  }) async => Uint8List.sublistView(chunk, 0, chunk.length - _close.length);

  @override
  ({
    int chunkSize,
    int originalSize,
    Uint8List nonce,
    int headerSize,
    int chunkCount,
  })
  parseHeader(Uint8List headerBytes) => (
    originalSize: 0,
    chunkSize: 1 << 20,
    chunkCount: 0,
    nonce: Uint8List(0),
    headerSize: _magic.length,
  );
}

class _FixedKeyResolver implements EncryptionKeyResolver {
  @override
  Future<Object?> resolveKey(String key) async => 'test-key';
  @override
  void clearCache() {}
}

/// Counts writeStream calls — used to prove single-flight cache fills.
class _CountingBackend extends ForwardingBackend {
  _CountingBackend(super.inner);

  int writeStreamCalls = 0;

  @override
  BackendCapabilities get capabilities => BackendCapabilities(
    volumes: null,
    chunkStore: null,
    mover: null,
    storedBytes: null,
    conditions: inner.capabilities.conditions,
    otherWriters: null,
    verifier: null,
    materializer: inner.capabilities.materializer,
    persistence: inner.capabilities.persistence,
  );

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) {
    writeStreamCalls++;
    return super.writeStream(key, byteStream, options);
  }
}

/// Removes the object once, just before its first materialize, as another
/// instance that wipes the store between the check and the call does.
class _VanishingOnce extends ForwardingBackend implements ObjectMaterializer {
  _VanishingOnce(super.inner);

  bool armed = true;

  @override
  BackendCapabilities get capabilities => BackendCapabilities(
    volumes: null,
    chunkStore: null,
    mover: null,
    storedBytes: null,
    conditions: inner.capabilities.conditions,
    otherWriters: null,
    verifier: null,
    materializer: this,
    persistence: null,
  );

  @override
  Future<MaterializedObject> materialize(
    String key, {
    bool decrypt = true,
    bool exclusive = false,
  }) async {
    if (armed) {
      armed = false;
      await inner.delete(key);
    }
    return inner.capabilities.materializer!.materialize(
      key,
      decrypt: decrypt,
      exclusive: exclusive,
    );
  }
}

// ══════════════════════════════════════════════════════════════════════════
// Tests
// ══════════════════════════════════════════════════════════════════════════

void registerMaterializeBehaviorTests() {
  group('materialize behavior matrix', () {
    // ────────────────────────────────────────────────────────────────────
    // Local, unencrypted
    // ────────────────────────────────────────────────────────────────────
    group('Local + unencrypted', () {
      late Directory baseDir;
      late FileSystemBackend adapter;

      setUp(() async {
        baseDir = await _makeTempDir('local');
        adapter = FileSystemBackend(baseDir.path);
        await adapter.write('hello', Uint8List.fromList('world'.codeUnits));
      });

      tearDown(() async {
        try {
          await baseDir.delete(recursive: true);
        } catch (_) {}
      });

      test(
        'exclusive=false returns a hard link of the file (no copy)',
        () async {
          final handle = await adapter.materialize('hello', exclusive: false);
          expect(
            handle.path,
            startsWith(systemPath('${baseDir.path}/.cellar/handles/')),
          );
          expect(handle.path, isNot(systemPath('${baseDir.path}/hello')));
          expect(handle.uri, Uri.file(handle.path));
          expect(handle.isSnapshot, isTrue);
          expect(
            await File(handle.path).readAsBytes(),
            Uint8List.fromList('world'.codeUnits),
          );
          await handle.dispose();
          // Release removes the link; the original must still exist.
          expect(await File(handle.path).exists(), isFalse);
          expect(await File('${baseDir.path}/hello').exists(), isTrue);
        },
      );

      test('exclusive=true returns a temp copy, release deletes it', () async {
        final handle = await adapter.materialize('hello', exclusive: true);
        expect(handle.path, isNot(systemPath('${baseDir.path}/hello')));
        expect(handle.uri, Uri.file(handle.path));
        expect(handle.isSnapshot, isTrue);
        expect(await File(handle.path).exists(), isTrue);

        // Contents match
        final bytes = await File(handle.path).readAsBytes();
        expect(bytes, Uint8List.fromList('world'.codeUnits));

        await handle.dispose();
        expect(await File(handle.path).exists(), isFalse);
      });

      test('a root with a space and a non-ASCII letter: path opens, uri is '
          'percent-encoded', () async {
        final outer = await _makeTempDir('spaced');
        addTearDown(() => outer.delete(recursive: true));
        final root = Directory('${outer.path}/a root é');
        await root.create();
        final spaced = FileSystemBackend(root.path);
        addTearDown(spaced.dispose);
        await spaced.write('hello', Uint8List.fromList('world'.codeUnits));
        final handle = await spaced.materialize('hello');
        addTearDown(handle.dispose);
        expect(await File(handle.path).readAsBytes(), 'world'.codeUnits);
        expect(handle.uri.toFilePath(), handle.path);
        expect(
          await File(handle.uri.toFilePath()).readAsBytes(),
          'world'.codeUnits,
        );
        if (Platform.isWindows) expect(handle.path, isNot(contains('/')));
        expect(
          FileSystemEntity.identicalSync(handle.uri.toFilePath(), handle.path),
          isTrue,
        );
        expect(handle.uri.toString(), isNot('file://${handle.path}'));
      }, timeout: t(10));

      test('a second release does nothing more', () async {
        final handle = await adapter.materialize('hello', exclusive: true);
        final first = handle.dispose();
        expect(handle.dispose(), same(first));
        await first;
        await handle.dispose();
        expect(await File(handle.path).exists(), isFalse);
      });
    });

    // ────────────────────────────────────────────────────────────────────
    // Encrypted (wraps local)
    // ────────────────────────────────────────────────────────────────────
    group('Encrypted + fake encryptor', () {
      late Directory dataDir;
      late Directory cacheDir;
      late FileSystemBackend innerAdapter;
      late FileSystemBackend cacheAdapter;
      late EncryptedBackend encryptedWithCache;
      late EncryptedBackend encryptedNoCache;

      setUp(() async {
        dataDir = await _makeTempDir('enc_data');
        cacheDir = await _makeTempDir('enc_cache');
        innerAdapter = FileSystemBackend(dataDir.path);
        cacheAdapter = FileSystemBackend(cacheDir.path);

        encryptedWithCache = EncryptedBackend(
          inner: innerAdapter,
          encryptor: _FakeObjectEncryptor(),
          keyResolver: _FixedKeyResolver(),
          decryptCache: cacheAdapter,
        );
        encryptedNoCache = EncryptedBackend(
          inner: innerAdapter,
          encryptor: _FakeObjectEncryptor(),
          keyResolver: _FixedKeyResolver(),
        );

        // Write encrypted content via the encrypted decorator (the bytes
        // on disk are ciphertext: "ENC{plaintext}").
        await encryptedWithCache.write(
          'secret',
          Uint8List.fromList('plaintext'.codeUnits),
          const WriteOptions(encrypt: true),
        );
      });

      tearDown(() async {
        try {
          await dataDir.delete(recursive: true);
        } catch (_) {}
        try {
          await cacheDir.delete(recursive: true);
        } catch (_) {}
      });

      test(
        'decrypt=true + exclusive=false shares plaintext while held; removed '
        'at the last release',
        () async {
          final h1 = fileOf(
            await encryptedWithCache.materialize('secret', decrypt: true),
          );
          final bytes1 = await File(h1.path).readAsBytes();
          expect(bytes1, Uint8List.fromList('plaintext'.codeUnits));
          // Path lives inside the cache dir — not the original ciphertext
          // location.
          expect(h1.path.startsWith(systemPath(cacheDir.path)), isTrue);
          expect(h1.isSnapshot, isTrue);
          await h1.dispose();
          // Release removes the handle's link and, as the last handle, the
          // cached plaintext entry: no plaintext stays at rest.
          expect(await File(h1.path).exists(), isFalse);
          expect(await cacheAdapter.list(''), isEmpty);

          // The next call decrypts again.
          final h2 = fileOf(
            await encryptedWithCache.materialize('secret', decrypt: true),
          );
          expect(await File(h2.path).readAsBytes(), bytes1);
          expect(
            (await cacheAdapter.list(
              '',
            )).where((o) => o.key.startsWith('secret.dec.')),
            hasLength(1),
          );
          await h2.dispose();
          expect(await cacheAdapter.list(''), isEmpty);
        },
      );

      test('decrypt=true + exclusive=true writes fresh plaintext; release '
          'deletes it', () async {
        final h = fileOf(
          await encryptedWithCache.materialize(
            'secret',
            decrypt: true,
            exclusive: true,
          ),
        );
        expect(
          await File(h.path).readAsBytes(),
          Uint8List.fromList('plaintext'.codeUnits),
        );
        expect(h.isSnapshot, isTrue);
        await h.dispose();
        expect(await File(h.path).exists(), isFalse);
      });

      test(
        'decrypt=false returns the raw ciphertext path (no decryption)',
        () async {
          final h = fileOf(
            await encryptedWithCache.materialize('secret', decrypt: false),
          );
          final raw = await File(h.path).readAsBytes();
          // Must START with the magic sentinel; decryption has NOT happened.
          expect(raw.sublist(0, 4), Uint8List.fromList('ENC{'.codeUnits));
          await h.dispose();
        },
      );

      test(
        'the one-shot plaintext entry is gone while its handle is held',
        () async {
          final h = fileOf(
            await encryptedNoCache.materialize(
              'secret',
              decrypt: true,
              exclusive: true,
            ),
          );
          // The store that received the entry lists nothing of the marker,
          // and the handle, a snapshot, still reads the plaintext.
          expect(
            (await innerAdapter.list(
              '',
            )).where((o) => o.key.contains(EncryptedBackend.decryptTempMarker)),
            isEmpty,
          );
          expect(
            await File(h.path).readAsBytes(),
            Uint8List.fromList('plaintext'.codeUnits),
          );
          await h.dispose();
          expect(await File(h.path).exists(), isFalse);
          expect(
            (await innerAdapter.list(
              '',
            )).where((o) => o.key.contains(EncryptedBackend.decryptTempMarker)),
            isEmpty,
          );
        },
      );

      test(
        'no cache wired: decrypt=true works, fresh plaintext each call',
        () async {
          final h = fileOf(
            await encryptedNoCache.materialize('secret', decrypt: true),
          );
          expect(
            await File(h.path).readAsBytes(),
            Uint8List.fromList('plaintext'.codeUnits),
          );
          await h.dispose();
          // No cache, so the fresh plaintext sibling gets cleaned on release.
          expect(await File(h.path).exists(), isFalse);
        },
      );
    });

    // ────────────────────────────────────────────────────────────────────
    // Decrypt-cache architecture — key escaping, version reaping,
    // single-flight fills, temp hygiene
    // ────────────────────────────────────────────────────────────────────
    group('decrypt cache architecture', () {
      late Directory dataDir;
      late Directory cacheDir;
      late FileSystemBackend innerAdapter;
      late FileSystemBackend cacheAdapter;

      EncryptedBackend build({StorageBackend? cache}) => EncryptedBackend(
        inner: innerAdapter,
        encryptor: _FakeObjectEncryptor(),
        keyResolver: _FixedKeyResolver(),
        decryptCache: cache,
      );

      setUp(() async {
        dataDir = await _makeTempDir('dec_data');
        cacheDir = await _makeTempDir('dec_cache');
        innerAdapter = FileSystemBackend(dataDir.path);
        cacheAdapter = FileSystemBackend(cacheDir.path);
      });

      tearDown(() async {
        for (final d in [dataDir, cacheDir]) {
          try {
            await d.delete(recursive: true);
          } catch (_) {}
        }
      });

      test('colliding keys a/b and a_b get distinct cache entries', () async {
        final enc = build(cache: cacheAdapter);
        final contentSlash = Uint8List.fromList('slash-content'.codeUnits);
        final contentUnder = Uint8List.fromList('under'.codeUnits);
        await enc.write('a/b', contentSlash);
        await enc.write('a_b', contentUnder);

        final hSlash = fileOf(await enc.materialize('a/b'));
        final hUnder = fileOf(await enc.materialize('a_b'));
        expect(await File(hSlash.path).readAsBytes(), contentSlash);
        expect(await File(hUnder.path).readAsBytes(), contentUnder);

        // The injective escape keeps the two namespaces apart:
        // a/b → a_sb.dec.*, a_b → a__b.dec.*
        final cacheKeys = (await cacheAdapter.list('')).map((o) => o.key);
        expect(cacheKeys.where((k) => k.startsWith('a_sb.dec.')), hasLength(1));
        expect(cacheKeys.where((k) => k.startsWith('a__b.dec.')), hasLength(1));
        await hSlash.dispose();
        await hUnder.dispose();
      });

      test('rewriting an object reaps its superseded cache entries', () async {
        final enc = build(cache: cacheAdapter);
        await enc.write('k', Uint8List.fromList(List.filled(100, 1)));
        final h1 = await enc.materialize('k');

        // Different length → different version tag, deterministically.
        final v2 = Uint8List.fromList(List.filled(40, 2));
        await enc.write('k', v2);
        final h2 = fileOf(await enc.materialize('k'));
        expect(await File(h2.path).readAsBytes(), v2);

        final entries = (await cacheAdapter.list(
          '',
        )).where((o) => o.key.startsWith('k.dec.')).toList();
        expect(
          entries,
          hasLength(1),
          reason: 'the v1 entry must be reaped, not orphaned forever',
        );
        await h1.dispose();
        await h2.dispose();
        expect(await cacheAdapter.list(''), isEmpty);
      });

      test('concurrent materialize misses share a single cache fill', () async {
        final counting = _CountingBackend(cacheAdapter);
        final enc = build(cache: counting);
        final content = Uint8List.fromList(List<int>.generate(64, (i) => i));
        await enc.write('shared', content);

        final handles = await Future.wait([
          enc.materialize('shared'),
          enc.materialize('shared'),
          enc.materialize('shared'),
        ]);
        for (final h in handles) {
          expect(await File(fileOf(h).path).readAsBytes(), content);
          await h.dispose();
        }
        expect(
          counting.writeStreamCalls,
          1,
          reason: 'three concurrent misses must not race three fills',
        );
      });

      test('exclusive materialize with a cache keeps plaintext out of the '
          'primary store', () async {
        final enc = build(cache: cacheAdapter);
        await enc.write('k', Uint8List.fromList('data'.codeUnits));
        final h = fileOf(await enc.materialize('k', exclusive: true));
        expect(h.path.startsWith(systemPath(cacheDir.path)), isTrue);
        expect(
          (await innerAdapter.list(
            '',
          )).where((o) => o.key.contains(EncryptedBackend.decryptTempMarker)),
          isEmpty,
          reason: 'plaintext temps belong in the designated cache store',
        );
        await h.dispose();
        expect(await File(h.path).exists(), isFalse);
      });

      test(
        'the last release of a shared handle removes the cache entry',
        () async {
          final enc = build(cache: cacheAdapter);
          await enc.write('k', Uint8List.fromList('data'.codeUnits));
          final h = await enc.materialize('k');
          expect(await cacheAdapter.list(''), hasLength(1));
          await h.dispose();
          expect(await cacheAdapter.list(''), isEmpty);
        },
      );

      test('a shared entry stays until the second of two handles is '
          'released', () async {
        final enc = build(cache: cacheAdapter);
        final content = Uint8List.fromList('data'.codeUnits);
        await enc.write('k', content);
        final h1 = await enc.materialize('k');
        final h2 = fileOf(await enc.materialize('k'));
        await h1.dispose();
        expect(await cacheAdapter.list(''), hasLength(1));
        expect(await File(h2.path).readAsBytes(), content);
        await h2.dispose();
        expect(await cacheAdapter.list(''), isEmpty);
      });

      test('a materialize after the last release decrypts again', () async {
        final enc = build(cache: cacheAdapter);
        final content = Uint8List.fromList('data'.codeUnits);
        await enc.write('k', content);
        await (await enc.materialize('k')).dispose();
        final h = fileOf(await enc.materialize('k'));
        expect(await File(h.path).readAsBytes(), content);
        await h.dispose();
        expect(await cacheAdapter.list(''), isEmpty);
      });

      test('sweepDecryptCache while a handle is held leaves the handle '
          'readable and the object materializable again', () async {
        final first = build(cache: cacheAdapter);
        final other = build(cache: cacheAdapter);
        final content = Uint8List.fromList(List<int>.generate(5000, (i) => i));
        await first.write('k', content);
        final held = fileOf(await first.materialize('k'));
        await other.sweepDecryptCache();
        expect(await cacheAdapter.list(''), isEmpty);
        expect(await File(held.path).readAsBytes(), content);

        final again = fileOf(await first.materialize('k'));
        expect(await File(again.path).readAsBytes(), content);
        await again.dispose();
        await held.dispose();
        expect(await cacheAdapter.list(''), isEmpty);
      });

      test('an entry removed between the check and the call is filled '
          'again', () async {
        final vanishing = _VanishingOnce(cacheAdapter);
        final enc = build(cache: vanishing);
        final content = Uint8List.fromList(List<int>.generate(5000, (i) => i));
        await enc.write('k', content);

        final handle = fileOf(await enc.materialize('k'));

        expect(vanishing.armed, isFalse);
        expect(await File(handle.path).readAsBytes(), content);
        await handle.dispose();
        expect(await cacheAdapter.list(''), isEmpty);
      });

      test('sweepDecryptCache does nothing without a cache', () async {
        await build().sweepDecryptCache();
      });

      test('the first materialize removes the one-shot temps a layer '
          'without a cache left in the inner store', () async {
        final enc = build(cache: cacheAdapter);
        await enc.write('k', Uint8List.fromList('data'.codeUnits));
        final leftover = '${EncryptedBackend.decryptTempMarker}1-0';
        await innerAdapter.write(
          'k$leftover',
          Uint8List.fromList('plaintext'.codeUnits),
        );
        final h = await enc.materialize('k');
        expect(
          (await innerAdapter.list(
            '',
          )).where((o) => o.key.contains(EncryptedBackend.decryptTempMarker)),
          isEmpty,
        );
        await h.dispose();
      });

      test('cacheless temps are not listed while held', () async {
        final enc = build();
        await enc.write('k', Uint8List.fromList('data'.codeUnits));
        final h = await enc.materialize('k', exclusive: true);

        // The handle is a snapshot, so the temp left the inner store at once…
        expect(
          (await innerAdapter.list(
            '',
          )).where((o) => o.key.contains(EncryptedBackend.decryptTempMarker)),
          isEmpty,
        );
        // …and the decorator never shows one as a user object.
        expect(
          (await enc.list(
            '',
          )).where((o) => o.key.contains(EncryptedBackend.decryptTempMarker)),
          isEmpty,
        );
        await h.dispose();
      });

      test('crash leftovers are swept on the next materialize', () async {
        final enc = build();
        await enc.write('k', Uint8List.fromList('data'.codeUnits));
        // Simulate a crashed process: a temp whose release() never ran.
        await innerAdapter.write(
          'ghost${EncryptedBackend.decryptTempMarker}123-0',
          Uint8List.fromList('stale plaintext'.codeUnits),
        );

        final fresh = build(); // new instance = new process
        final h = await fresh.materialize('k', exclusive: true);
        await h.dispose();

        expect(
          (await innerAdapter.list(
            '',
          )).where((o) => o.key.contains(EncryptedBackend.decryptTempMarker)),
          isEmpty,
          reason: 'the ghost temp and the call\'s own temp must both be gone',
        );
      });
    });

    // ────────────────────────────────────────────────────────────────────
  });
}
