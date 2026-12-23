// Behavior matrix for `StorageBackend.materialize` per the
// cellar_reimagination.md spec.
//
// Covers every row of the (backend × encrypted × decrypt × privateCopy)
// matrix that's runnable off-device:
//
// - Local, unencrypted, privateCopy=false → a hard link of the file (no copy)
// - Local, unencrypted, privateCopy=true  → copy to temp (caller owns)
// - Encrypted + decrypt=true, privateCopy=false → decrypt to cache; reused
// - Encrypted + decrypt=true, privateCopy=true  → decrypt fresh; release cleans
// - Encrypted + decrypt=false → raw ciphertext path (no decryption)
//
// IndexedDB is web-only; tested by interface contract conformance
// when a web test harness is wired up. Not exercised here.

import '../../harness/host_win32_calls.dart';

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/decorators/encrypted/format/encrypted_ladder.dart'
    show decryptTempMarker;
import 'package:cellar/src/testing/kit/list_all.dart';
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

/// The port of this system with its hard links refused, so a handle is the
/// store's own file, not a link to it.
mixin _RefusesHardLinks on FileSystemOs {
  @override
  Future<void> hardLink(String existingPath, String linkPath) => Future.error(
    FileSystemException('links refused', linkPath, const OSError('EPERM', 1)),
  );
}

final class _PosixNoLinksOs extends LinuxFileSystemOs with _RefusesHardLinks {}

final class _WindowsNoLinksOs extends WindowsFileSystemOs
    with _RefusesHardLinks {
  _WindowsNoLinksOs() : super(calls: hostWin32Calls());
}

FileSystemOs _noLinksOs() =>
    Platform.isWindows ? _WindowsNoLinksOs() : _PosixNoLinksOs();

class _FixedKeyResolver implements EncryptionKeyResolver {
  @override
  Future<Object?> resolveKey(String key) async => 'test-key';
  @override
  void clearCache() {}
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
        await adapter.dispose();
        try {
          await baseDir.delete(recursive: true);
        } catch (_) {}
      });

      test(
        'privateCopy=false returns a hard link of the file (no copy)',
        () async {
          final handle = await adapter.materialize('hello', privateCopy: false);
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

      test(
        'privateCopy=true returns a temp copy, release deletes it',
        () async {
          final handle = await adapter.materialize('hello', privateCopy: true);
          expect(handle.path, isNot(systemPath('${baseDir.path}/hello')));
          expect(handle.uri, Uri.file(handle.path));
          expect(handle.isSnapshot, isTrue);
          expect(await File(handle.path).exists(), isTrue);

          // Contents match
          final bytes = await File(handle.path).readAsBytes();
          expect(bytes, Uint8List.fromList('world'.codeUnits));

          await handle.dispose();
          expect(await File(handle.path).exists(), isFalse);
        },
      );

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
        final handle = await adapter.materialize('hello', privateCopy: true);
        final first = handle.dispose();
        expect(handle.dispose(), same(first));
        await first;
        await handle.dispose();
        expect(await File(handle.path).exists(), isFalse);
      });
    });

    // ────────────────────────────────────────────────────────────────────
    // Two instances over one store (plan A8, group 3)
    // ────────────────────────────────────────────────────────────────────
    group('two instances over one store', () {
      test('never give a decrypt temp the name of an entry another left', () async {
        final dir = await _makeTempDir('enc_names');
        // The first instance materializes and crashes: its handle is never
        // released, so its entry stays in the store.
        final firstInner = fileSystemBackendWithSeams(
          dir.path,
          os: _noLinksOs(),
        );
        final first = EncryptedBackend(
          inner: firstInner,
          encryptor: _FakeObjectEncryptor(),
          keyResolver: _FixedKeyResolver(),
        );
        await first.write('k', Uint8List.fromList('one'.codeUnits));
        final crashed = (await first.materialize('k')) as MaterializedFile;
        // The key changes after the crash, so the second instance writes other
        // bytes over the same name, if it takes it.
        await first.write('k', Uint8List.fromList('two'.codeUnits));
        // A second instance, another process: its counter starts at zero.
        final secondInner = fileSystemBackendWithSeams(
          dir.path,
          os: _noLinksOs(),
        );
        final second = EncryptedBackend(
          inner: secondInner,
          encryptor: _FakeObjectEncryptor(),
          keyResolver: _FixedKeyResolver(),
        );
        MaterializedFile? next;
        try {
          // Without links the handle is the entry itself, so its path is the
          // name the instance chose for it.
          next = (await second.materialize('k')) as MaterializedFile;
          expect(
            next.path,
            isNot(crashed.path),
            reason: 'the second instance took the crashed entry\'s name',
          );
        } finally {
          await next?.dispose();
          await crashed.dispose();
          await second.dispose();
          await secondInner.dispose();
          await first.dispose();
          await firstInner.dispose();
          await dir.delete(recursive: true);
        }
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
          plaintextMaterializer: cacheAdapter,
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
        await encryptedWithCache.dispose();
        await encryptedNoCache.dispose();
        await innerAdapter.dispose();
        await cacheAdapter.dispose();
        try {
          await dataDir.delete(recursive: true);
        } catch (_) {}
        try {
          await cacheDir.delete(recursive: true);
        } catch (_) {}
      });

      test(
        'decrypt=true + privateCopy=false shares plaintext while held; removed '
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
          // Release removes the handle's file: no plaintext stays at rest.
          expect(await File(h1.path).exists(), isFalse);
          expect(await cacheAdapter.list(''), isEmpty);

          // The next call decrypts again.
          final h2 = fileOf(
            await encryptedWithCache.materialize('secret', decrypt: true),
          );
          expect(await File(h2.path).readAsBytes(), bytes1);
          expect(await cacheAdapter.list(''), isEmpty);
          await h2.dispose();
          expect(await cacheAdapter.list(''), isEmpty);
        },
      );

      test('decrypt=true + privateCopy=true writes fresh plaintext; release '
          'deletes it', () async {
        final h = fileOf(
          await encryptedWithCache.materialize(
            'secret',
            decrypt: true,
            privateCopy: true,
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
              privateCopy: true,
            ),
          );
          // The store that received the entry lists nothing of the marker,
          // and the handle, a snapshot, still reads the plaintext.
          expect(
            (await innerAdapter.list(''))
                .where((o) => o.key.contains(decryptTempMarker)),
            isEmpty,
          );
          expect(
            await File(h.path).readAsBytes(),
            Uint8List.fromList('plaintext'.codeUnits),
          );
          await h.dispose();
          expect(await File(h.path).exists(), isFalse);
          expect(
            (await innerAdapter.list(''))
                .where((o) => o.key.contains(decryptTempMarker)),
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
    // Plaintext store architecture — key escaping, entries kept while held,
    // single-flight fills, temp hygiene
    // ────────────────────────────────────────────────────────────────────
    group('plaintext store architecture', () {
      late Directory dataDir;
      late Directory cacheDir;
      late FileSystemBackend innerAdapter;
      late FileSystemBackend cacheAdapter;

      EncryptedBackend build({StorageBackend? cache}) => EncryptedBackend(
        inner: innerAdapter,
        encryptor: _FakeObjectEncryptor(),
        keyResolver: _FixedKeyResolver(),
        plaintextMaterializer: cache,
      );

      setUp(() async {
        dataDir = await _makeTempDir('dec_data');
        cacheDir = await _makeTempDir('dec_cache');
        innerAdapter = FileSystemBackend(dataDir.path);
        cacheAdapter = FileSystemBackend(cacheDir.path);
      });

      tearDown(() async {
        await innerAdapter.dispose();
        await cacheAdapter.dispose();
        for (final d in [dataDir, cacheDir]) {
          try {
            await d.delete(recursive: true);
          } catch (_) {}
        }
      });

      test('privateCopy materialize with a cache keeps plaintext out of the '
          'primary store', () async {
        final enc = build(cache: cacheAdapter);
        await enc.write('k', Uint8List.fromList('data'.codeUnits));
        final h = fileOf(await enc.materialize('k', privateCopy: true));
        expect(h.path.startsWith(systemPath(cacheDir.path)), isTrue);
        expect(
          (await innerAdapter.list(''))
              .where((o) => o.key.contains(decryptTempMarker)),
          isEmpty,
          reason: 'plaintext temps belong in the designated cache store',
        );
        await h.dispose();
        expect(await File(h.path).exists(), isFalse);
      });

      test('cacheless temps are not listed while held', () async {
        final enc = build();
        await enc.write('k', Uint8List.fromList('data'.codeUnits));
        final h = await enc.materialize('k', privateCopy: true);

        // The handle is a snapshot, so the temp left the inner store at once…
        expect(
          (await innerAdapter.list(''))
              .where((o) => o.key.contains(decryptTempMarker)),
          isEmpty,
        );
        // …and the decorator never shows one as a user object.
        expect(
          (await enc.list('')).where((o) => o.key.contains(decryptTempMarker)),
          isEmpty,
        );
        await h.dispose();
      });
    });

    // ────────────────────────────────────────────────────────────────────
  });
}
