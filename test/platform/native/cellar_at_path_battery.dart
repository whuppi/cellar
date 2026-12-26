import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/test_encryption.dart';
import '../../harness/file_of.dart';
import '../../harness/in_memory_backend.dart';
import '../../harness/step_log.dart';
import '../../harness/system_path.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';
import 'cellar_at_path.dart';

/// The owner files under [root] on the fake [disk].
Future<List<String>> _fakeOwnerFiles(
  VolatileFileSystem disk,
  String root,
) async => [
  for (final entry in await disk.listFolder(root, recursive: true).toList())
    if (entry.isFile && entry.path.contains('/owners/')) entry.path,
];

final Uint8List _secret = Uint8List.fromList(
  'the plaintext of an encrypted object'.codeUnits,
);

CellarEncryption _encryption({EncryptorFormat? encryptorFormat}) =>
    testEncryption(encryptorFormat: encryptorFormat);

/// A file-system backend whose deletes wait on [stuck], which the test never
/// completes: the first delete a pass makes is the one that never returns.
final class _StuckDeletes extends ForwardingBackend {
  _StuckDeletes(super.inner, {required this.stuck, required this.entered});

  final Future<bool> stuck;
  final Completer<void> entered;

  @override
  Future<void> delete(String key, {String? ifMatch}) {
    if (!entered.isCompleted) entered.complete();
    return stuck.then((_) {});
  }

  @override
  Future<void> dispose() async {
    await super.dispose();
    await inner.dispose();
  }
}

/// The owner files of the cellar's instances under [root]: one per live
/// backend object, removed by its dispose.
List<String> _ownerFiles(Directory root) => [
  for (final entity in root.listSync(recursive: true))
    if (entity is File && entity.uri.pathSegments.contains('owners'))
      entity.path,
];

bool _contains(Uint8List haystack, Uint8List needle) {
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var at = 0;
    while (at < needle.length && haystack[i + at] == needle[at]) {
      at++;
    }
    if (at == needle.length) return true;
  }
  return false;
}

/// The files anywhere under [root] (the reserved folders included) whose
/// bytes hold the secret.
Future<List<String>> _filesHoldingSecret(Directory root) async {
  final found = <String>[];
  if (!root.existsSync()) return found;
  await for (final entity in root.list(recursive: true, followLinks: false)) {
    if (entity is! File) continue;
    if (_contains(await entity.readAsBytes(), _secret)) found.add(entity.path);
  }
  return found;
}

void registerCellarAtPathTests() {
  group('where a native cellar stores is the caller\'s to say', () {
    test('a cellar given no roots refuses to open and names the three ways '
        'to say where', () async {
      final cellar = Cellar(name: 'no_roots');
      await expectLater(
        cellar.open(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('cellar_flutter'),
              contains('StorageRoots('),
              contains('Cellar.withBackends'),
            ),
          ),
        ),
      );
    });
  });

  group('decrypted files in the folder of a bucket', () {
    late VolatileFileSystem disk;
    final notices = <StorageNotice>[];
    setUp(() {
      disk = VolatileFileSystem();
      notices.clear();
    });

    StorageBackend files(String root) =>
        fileSystemBackendWithSeams(root, os: disk);

    test('are told once at the open, for the encrypted bucket '
        'alone', () async {
      final secret = files('/secret');
      final plain = files('/plain');
      final memory = InMemoryBackend();
      final cellar = Cellar.withBackends(
        {'secret': secret, 'plain': plain, 'memory': memory},
        defaultBucket: 'secret',
        encryption: _encryption(),
        encryptionModes: const {'plain': EncryptionMode.none},
        onNotice: notices.add,
      );
      addTearDown(() async {
        await cellar.dispose();
        for (final backend in [secret, plain, memory]) {
          await backend.dispose();
        }
      });
      await cellar.open();
      expect(notices.map((n) => n.bucket), ['secret']);
      expect(
        notices.single.message,
        allOf(contains('materialize'), contains('plaintextStore')),
      );

      // What it says is so.
      await cellar.write('a', _secret);
      final handle = await cellar.materialize('a') as MaterializedFile;
      expect(handle.path, startsWith('/secret/'));
      await handle.dispose();
      await cellar.open();
      expect(notices, hasLength(1));
    });

    for (final wrapped in [false, true]) {
      test(
        'are told for an encryption layer of the caller\'s own with no store '
        'for them${wrapped ? ', seen through a wrapper' : ''}',
        () async {
          final secret = files('/secret');
          final memory = InMemoryBackend();
          EncryptedBackend over(StorageBackend inner, String bucket) =>
              EncryptedBackend(
                inner: inner,
                bucket: bucket,
                encryption: _encryption(),
              );
          final layer = over(secret, 'secret');
          final cellar = Cellar.withBackends(
            {
              'secret': wrapped ? ForwardingBackend(layer) : layer,
              'memory': over(memory, 'memory'),
            },
            defaultBucket: 'secret',
            onNotice: notices.add,
          );
          addTearDown(() async {
            await cellar.dispose();
            await layer.dispose();
            await secret.dispose();
            await memory.dispose();
          });
          await cellar.open();
          expect(notices.map((n) => n.bucket), ['secret']);
          await layer.write('a', _secret);
          final handle = await layer.capabilities.materializer!.materialize(
            'a',
          ) as MaterializedFile;
          expect(handle.path, startsWith('/secret/'));
          await handle.dispose();
        },
      );
    }

    test('are not there with a store for them, and nothing is told', () async {
      final secret = files('/secret');
      final cache = files('/cache');
      final layer = EncryptedBackend(
        inner: secret,
        bucket: 'secret',
        encryption: _encryption(),
        plaintextStore: cache,
      );
      final cellar = Cellar.withBackends(
        {'secret': layer},
        defaultBucket: 'secret',
        onNotice: notices.add,
      );
      addTearDown(() async {
        await cellar.dispose();
        for (final backend in [layer, secret, cache]) {
          await backend.dispose();
        }
      });
      await cellar.open();
      expect(notices, isEmpty);
      await cellar.write('a', _secret);
      final handle = await cellar.materialize('a') as MaterializedFile;
      expect(handle.path, startsWith('/cache/'));
      await handle.dispose();
    });
  });

  group('Cellar.atPath on a real folder', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await makeTempDir('cellar_atpath_');
    });

    tearDown(() async {
      if (tempDir.existsSync()) await tempDir.delete(recursive: true);
    });

    group('Cellar.atPath notices', () {
      test('a volume with file locks tells nothing, and a callback that throws '
          'fails no open and no write', () async {
        final notices = <String>[];
        final quiet = cellarAtPath(
          tempDir.path,
          name: 'notices',
          onNotice: (notice) => notices.add(notice.message),
        );
        await quiet.open();
        await quiet.write('a', Uint8List.fromList([1, 2, 3]));
        await quiet.disposeWithBackends();
        expect(notices, isEmpty);

        final throwing = cellarAtPath(
          tempDir.path,
          name: 'notices',
          onNotice: (_) => throw StateError('the callback failed'),
        );
        await throwing.open();
        await throwing.write('b', Uint8List.fromList([4]));
        expect(await throwing.read('b'), Uint8List.fromList([4]));
        await throwing.disposeWithBackends();
      });
    });

    group('Cellar.atPath dispose when a pass cannot stop', () {
      test('a stuck pass makes dispose throw, and the backend its caller built can '
          'still be disposed', () async {
        final stuck = Completer<bool>();
        final entered = Completer<void>();
        final backend = _StuckDeletes(
          FileSystemBackend('${tempDir.path}/stuck/cache'),
          stuck: stuck.future,
          entered: entered,
        );
        final cellar = Cellar.withBackends(
          {'cache': backend},
          defaultBucket: 'cache',
          lifecycles: {'cache': const Lifecycle(maxBytes: 10)},
        );
        await cellar.open();
        for (var i = 0; i < 3; i++) {
          await cellar.write('k$i', Uint8List(10));
        }
        unawaited(cellar.runLifecycle());
        await entered.future.boundedStep(
          const Duration(seconds: 5),
          'the pass reaches a delete',
        );
        expect(_ownerFiles(tempDir), isNotEmpty);
        await expectLater(
          cellar.dispose(),
          throwsA(
            isA<LifecycleStopTimeoutError>()
                .having((error) => error.bucket, 'bucket', 'cache')
                .having((error) => error.step, 'step', contains('evicting')),
          ),
        );
        // The cellar does not dispose the backend its caller built,
        // so its owner file is still there after the cellar's dispose threw.
        expect(
          _ownerFiles(tempDir),
          isNotEmpty,
          reason: 'the cellar disposed a backend its caller built',
        );
        // The caller disposes what it built: the wrapper, which passes its
        // dispose on to the file-system backend inside it.
        await backend.dispose();
        expect(
          _ownerFiles(tempDir),
          isEmpty,
          reason: "the caller's backend was not disposed: its owner file stays",
        );
      }, timeout: t(30));
    });

    group('Cellar.atPath dispose with its backends', () {
      test('a second instance finds the first owner gone after '
          'disposeWithBackends', () async {
        final first = cellarAtPath(tempDir.path, name: 'first');
        await first.open();
        await first.write('k', Uint8List(4));
        expect(_ownerFiles(tempDir), isNotEmpty);

        await first.disposeWithBackends();
        expect(
          _ownerFiles(tempDir),
          isEmpty,
          reason: 'the first owner file stays after disposeWithBackends',
        );

        final second = cellarAtPath(tempDir.path, name: 'second');
        addTearDown(() => second.disposeWithBackends());
        await second.open();
        expect((await second.read('k')).length, 4);
      });

      test(
        'disposeWithBackends on a cellar whose dispose throws disposes every '
        'backend it built, and rethrows that error',
        () async {
          final disk = VolatileFileSystem();
          await disk.createFolder('/s');
          final cellar = cellarAtPath(
            '/s',
            name: 'stall',
            buckets: {
              'cache': const BucketConfig(lifecycle: Lifecycle(maxBytes: 10)),
            },
            defaultBucket: 'cache',
            os: disk,
          );
          await cellar.open();
          for (var i = 0; i < 3; i++) {
            await cellar.write('k$i', Uint8List(10));
          }
          expect(await _fakeOwnerFiles(disk, '/s'), isNotEmpty);

          // The pass lists the bucket before it evicts; the listing waits here.
          final entered = Completer<void>();
          final stall = Completer<void>();
          var armed = true;
          disk.beforeList = (path) async {
            if (!armed) return;
            armed = false;
            entered.complete();
            await stall.future;
          };
          unawaited(cellar.runLifecycle());
          await entered.future.boundedStep(
            const Duration(seconds: 5),
            'the pass lists the bucket',
          );
          await expectLater(
            cellar.disposeWithBackends(),
            throwsA(isA<LifecycleStopTimeoutError>()),
          );
          expect(
            await _fakeOwnerFiles(disk, '/s'),
            isEmpty,
            reason: 'the helper did not dispose the backend it built',
          );
        },
        timeout: t(30),
      );
    });

    group('Cellar.atPath with encryption', () {
      test('the plaintext of a materialized object is outside the bucket and '
          'gone at release', () async {
        final cellar = cellarAtPath(
          tempDir.path,
          name: 'exports',
          encryption: _encryption(),
        );
        await cellar.open();
        await cellar.write('k', _secret);

        final handle = fileOf(await cellar.materialize('k'));
        expect(await File(handle.path).readAsBytes(), _secret);
        expect(
          handle.path,
          startsWith(systemPath('${tempDir.path}/.cellar-plaintext/default/')),
        );
        expect(
          await _filesHoldingSecret(Directory('${tempDir.path}/default')),
          isEmpty,
        );

        await handle.dispose();
        expect(
          await _filesHoldingSecret(
            Directory('${tempDir.path}/.cellar-plaintext'),
          ),
          isEmpty,
        );
        await cellar.disposeWithBackends();
      });

      test(
        'a handle outlives the backend that made it: an open of the cellar '
        'keeps it while its owner lives, and its own dispose removes it',
        () async {
          final store = FileSystemBackend(
            '${tempDir.path}/.cellar-plaintext/default',
          );
          final handle = fileOf(
            await store.capabilities.materializer!.materializeStream(
              Stream.value(_secret),
              key: 'k',
            ),
          );
          await store.dispose();
          expect(File(handle.path).existsSync(), isTrue, reason: 'the premise');

          final cellar = cellarAtPath(
            tempDir.path,
            name: 'exports',
            encryption: _encryption(),
          );
          await cellar.open();
          expect(File(handle.path).existsSync(), isTrue);
          await cellar.disposeWithBackends();

          await handle.dispose();
          expect(File(handle.path).existsSync(), isFalse);
        },
      );

      test('list, stored bytes and bucket names do not show the plaintext '
          'store', () async {
        final cellar = cellarAtPath(
          tempDir.path,
          name: 'exports',
          encryption: _encryption(),
        );
        await cellar.open();
        await cellar.write('k', _secret);
        final stored = await cellar.storedBytes();

        final handle = await cellar.materialize('k');
        expect((await cellar.list('')).map((o) => o.key), ['k']);
        expect(await cellar.storedBytes(), stored);
        expect(cellar.bucketNames, ['default']);
        await handle.dispose();
        await cellar.disposeWithBackends();
      });

      test('a plaintext store holding version 1.0.0 entries is empty after the '
          'first open', () async {
        final plainDir = '${tempDir.path}/.cellar-plaintext/default';
        final old = FileSystemBackend(plainDir);
        await old.write(
          'k.dec.1700000000000000-1',
          Uint8List.fromList(_secret),
          const WriteOptions(
            encrypt: false,
            metadata: {'source': 'decrypt-cache'},
          ),
        );
        await old.write(
          'k.__decrypted.1700000000000000-0',
          Uint8List.fromList(_secret),
          const WriteOptions(
            encrypt: false,
            metadata: {'source': 'decrypt-fresh'},
          ),
        );
        await old.dispose();

        final cellar = cellarAtPath(
          tempDir.path,
          name: 'exports',
          encryption: _encryption(),
        );
        await cellar.open();
        await cellar.disposeWithBackends();

        final after = FileSystemBackend(plainDir);
        expect(await listAll(after, ''), isEmpty);
        await after.dispose();
      });

      test('a second open walks nothing: a leftover that appears after the '
          'first open stays', () async {
        final first = cellarAtPath(
          tempDir.path,
          name: 'exports',
          encryption: _encryption(),
        );
        await first.open();
        await first.write('k', _secret);
        await first.disposeWithBackends();

        final bucket = FileSystemBackend('${tempDir.path}/default');
        await bucket.write(
          'k.__decrypted.1700000000000000-0',
          Uint8List.fromList(_secret),
          const WriteOptions(
            encrypt: false,
            metadata: {'source': 'decrypt-fresh'},
          ),
        );
        await bucket.dispose();

        final second = cellarAtPath(
          tempDir.path,
          name: 'exports',
          encryption: _encryption(),
        );
        await second.open();
        await second.disposeWithBackends();

        final after = FileSystemBackend('${tempDir.path}/default');
        expect(
          (await listAll(after, '')).map((o) => o.key),
          contains('k.__decrypted.1700000000000000-0'),
        );
        await after.dispose();
      });

      test('an opened bucket with version 1.0.0 leftovers lists none of them '
          'and counts none in its stored bytes, before any materialize', () async {
        // A version 1.0.0 bucket: an encrypted object and no record of 2.0.0's
        // (so no sweep has completed in it), with a decrypted temp beside it.
        final bucketDir = '${tempDir.path}/default';
        final bucket = FileSystemBackend(bucketDir);
        await plantEncryptorFormat(bucket, 'k', _secret);
        await bucket.write(
          'k.__decrypted.1700000000000000-0',
          Uint8List.fromList(_secret),
          const WriteOptions(
            encrypt: false,
            metadata: {'source': 'decrypt-fresh'},
          ),
        );
        final stored = (await bucket.head('k'))!.size;
        await bucket.dispose();

        final cellar = cellarAtPath(
          tempDir.path,
          name: 'exports',
          encryption: _encryption(encryptorFormat: testEncryptorFormat()),
        );
        await cellar.open();
        expect((await cellar.list('')).map((o) => o.key), ['k']);
        expect(await cellar.storedBytes(), stored);
        await cellar.disposeWithBackends();
      });
    });

    group('Cellar with roots and encryption', () {
      test(
        'the plaintext is under the cache root, never the support root',
        () async {
          final support = await makeTempDir('cellar_support_');
          final cache = await makeTempDir('cellar_cache_');
          addTearDown(() async {
            await support.delete(recursive: true);
            await cache.delete(recursive: true);
          });
          final cellar = Cellar(
            name: 'app',
            roots: StorageRoots(
              persistent: support.path,
              purgeable: cache.path,
            ),
            encryption: _encryption(),
          );
          await cellar.open();
          await cellar.write('k', _secret);

          final handle = fileOf(await cellar.materialize('k'));
          expect(await File(handle.path).readAsBytes(), _secret);
          expect(
            handle.path,
            startsWith(
              systemPath('${cache.path}/app/.cellar-plaintext/default/'),
            ),
          );
          expect(await _filesHoldingSecret(support), isEmpty);
          await handle.dispose();
          await cellar.dispose();
        },
      );

      test('a decrypted file that a crash left is gone once open returns, with '
          'no materialize', () async {
        final support = await makeTempDir('cellar_support_');
        final cache = await makeTempDir('cellar_cache_');
        addTearDown(() async {
          await support.delete(recursive: true);
          await cache.delete(recursive: true);
        });
        Cellar built() => Cellar(
          name: 'app',
          roots: StorageRoots(persistent: support.path, purgeable: cache.path),
          encryption: _encryption(),
        );
        final first = built();
        await first.open();
        await first.write('k', _secret);
        final held = fileOf(await first.materialize('k'));
        // What a crash leaves beside the file that is still held: the owner's
        // file with no lock on it, and its handle.
        const dead = '00112233445566ff';
        final own = File(held.path).parent.parent.parent.parent;
        final left = File('${own.path}/handles/$dead/0/k');
        await left.create(recursive: true);
        await left.writeAsBytes(_secret);
        await File('${own.path}/owners/$dead').create();

        final second = built();
        await second.open();

        expect(left.existsSync(), isFalse);
        expect(await File(held.path).readAsBytes(), _secret);
        await held.dispose();
        await second.dispose();
        await first.dispose();
      }, timeout: t(20));
    });

    group('Cellar.atPath', () {
      test('default bucket writes to {path}/default', () async {
        final cellar = cellarAtPath(tempDir.path, name: 'exports');
        await cellar.open();

        await cellar.write('a', Uint8List.fromList([1, 2, 3]));
        expect(
          File('${tempDir.path}/default/a').existsSync(),
          isTrue,
          reason: 'default bucket should land under {path}/default/',
        );

        await cellar.disposeWithBackends();
      });

      test('multi-bucket lays out as {path}/{bucket}/...', () async {
        final cellar = cellarAtPath(
          tempDir.path,
          name: 'exports',
          buckets: {
            'main': const BucketConfig(),
            'cache': const BucketConfig(),
          },
          defaultBucket: 'main',
        );
        await cellar.open();

        await cellar.write('a', Uint8List.fromList([1]));
        await cellar.write('b', Uint8List.fromList([2]), bucket: 'cache');

        expect(File('${tempDir.path}/main/a').existsSync(), isTrue);
        expect(File('${tempDir.path}/cache/b').existsSync(), isTrue);

        await cellar.disposeWithBackends();
      });

      test('keyPrefix prefixes keys in every bucket', () async {
        final cellar = cellarAtPath(
          tempDir.path,
          name: 'exports',
          buckets: {
            'main': const BucketConfig(),
            'cache': const BucketConfig(),
          },
          defaultBucket: 'main',
          keyPrefix: 'user/alice',
        );
        await cellar.open();

        await cellar.write('photos/x', Uint8List.fromList([1]));
        await cellar.write('thumb/y', Uint8List.fromList([2]), bucket: 'cache');

        expect(
          File('${tempDir.path}/main/user/alice/photos/x').existsSync(),
          isTrue,
        );
        expect(
          File('${tempDir.path}/cache/user/alice/thumb/y').existsSync(),
          isTrue,
        );

        await cellar.disposeWithBackends();
      });

      test('rejects unknown defaultBucket', () {
        expect(
          () => cellarAtPath(
            tempDir.path,
            name: 'exports',
            buckets: {'main': const BucketConfig()},
            defaultBucket: 'cache',
          ),
          throwsArgumentError,
        );
      });

      test('rejects invalid bucket names', () {
        expect(
          () => cellarAtPath(
            tempDir.path,
            name: 'exports',
            buckets: {'Main': const BucketConfig()},
            defaultBucket: 'Main',
          ),
          throwsArgumentError,
        );
      });

      test('operations on unopened cellar throw StateError', () {
        final cellar = cellarAtPath(tempDir.path, name: 'exports');
        expect(
          () => cellar.write('a', Uint8List.fromList([1])),
          throwsA(isA<StateError>()),
        );
      });

      test('open() is idempotent', () async {
        final cellar = cellarAtPath(tempDir.path, name: 'exports');
        await cellar.open();
        await cellar.open(); // should be a no-op, not throw
        await cellar.write('a', Uint8List.fromList([1]));
        expect(File('${tempDir.path}/default/a').existsSync(), isTrue);
        await cellar.disposeWithBackends();
      });

      test(
        'an open that fails in the clear of a later bucket rethrows that error, '
        'and open can be called again once the cause is gone',
        () async {
          // A folder nobody may read where the scratch bucket's belongs: opening
          // it fails.
          final blocked = Directory('${tempDir.path}/cache')..createSync();
          File('${blocked.path}/a').writeAsStringSync('x');
          Process.runSync('chmod', ['000', blocked.path]);
          addTearDown(() => Process.runSync('chmod', ['755', blocked.path]));
          Cellar make() => cellarAtPath(
            tempDir.path,
            name: 'exports',
            buckets: {
              'main': const BucketConfig(),
              'cache': BucketConfig(lifecycle: Lifecycle.scratch()),
            },
            defaultBucket: 'main',
          );
          final cellar = make();

          final error = await cellar.open().then<Object?>(
            (_) => null,
            onError: (Object e) => e,
          );
          expect(error, isNotNull);
          expect(cellar.isOpen, isFalse);
          final again = await cellar.open().then<Object?>(
            (_) => null,
            onError: (Object e) => e,
          );
          expect(again.runtimeType, error.runtimeType);

          Process.runSync('chmod', ['755', blocked.path]);
          await cellar.open();
          await cellar.write('b', Uint8List.fromList([1]), bucket: 'cache');
          expect(File('${tempDir.path}/cache/b').existsSync(), isTrue);
          expect(File('${tempDir.path}/cache/a').existsSync(), isFalse);
          await cellar.disposeWithBackends();
        },
        // The folder is made unreadable with chmod, which Windows has not.
        skip: Platform.isWindows ? 'POSIX permissions' : false,
      );

      test('close() prevents re-open', () async {
        final cellar = cellarAtPath(tempDir.path, name: 'exports');
        await cellar.open();
        await cellar.disposeWithBackends();
        expect(() => cellar.open(), throwsA(isA<StateError>()));
      });
    });
  });
}
