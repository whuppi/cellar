import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:cellar/cellar.dart';

import '../../harness/fake_encryptor.dart';
import '../../harness/file_of.dart';
import '../../harness/system_path.dart';
import '../../harness/temp_dir.dart';

final Uint8List _secret = Uint8List.fromList(
  'the plaintext of an encrypted object'.codeUnits,
);

CellarEncryption _encryption() => CellarEncryption(
  encryptor: FakeEncryptor(),
  keyResolver: const FixedKeyResolver('key'),
);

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
              contains('Cellar.atPath'),
            ),
          ),
        ),
      );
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
        final quiet = Cellar.atPath(
          tempDir.path,
          name: 'notices',
          onNotice: notices.add,
        );
        await quiet.open();
        await quiet.write('a', Uint8List.fromList([1, 2, 3]));
        await quiet.dispose();
        expect(notices, isEmpty);

        final throwing = Cellar.atPath(
          tempDir.path,
          name: 'notices',
          onNotice: (_) => throw StateError('the callback failed'),
        );
        await throwing.open();
        await throwing.write('b', Uint8List.fromList([4]));
        expect(await throwing.read('b'), Uint8List.fromList([4]));
        await throwing.dispose();
      });
    });

    group('Cellar.atPath with encryption', () {
      test('the plaintext of a materialized object is outside the bucket and '
          'gone at release', () async {
        final cellar = Cellar.atPath(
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
        await cellar.dispose();
      });

      test('a leftover in the plaintext store is gone after open', () async {
        final leftover = File(
          '${tempDir.path}/.cellar-plaintext/default/k.dec.1-1',
        );
        await leftover.parent.create(recursive: true);
        await leftover.writeAsBytes(_secret);

        final cellar = Cellar.atPath(
          tempDir.path,
          name: 'exports',
          encryption: _encryption(),
        );
        await cellar.open();
        expect(leftover.existsSync(), isFalse);
        await cellar.dispose();
      });

      test('list, stored bytes and bucket names do not show the plaintext '
          'store', () async {
        final cellar = Cellar.atPath(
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
        await cellar.dispose();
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
            roots: StorageRoots(support: support.path, cache: cache.path),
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
    });

    group('Cellar.atPath', () {
      test('default bucket writes to {path}/default', () async {
        final cellar = Cellar.atPath(tempDir.path, name: 'exports');
        await cellar.open();

        await cellar.write('a', Uint8List.fromList([1, 2, 3]));
        expect(
          File('${tempDir.path}/default/a').existsSync(),
          isTrue,
          reason: 'default bucket should land under {path}/default/',
        );

        await cellar.dispose();
      });

      test('multi-bucket lays out as {path}/{bucket}/...', () async {
        final cellar = Cellar.atPath(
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

        await cellar.dispose();
      });

      test('keyPrefix prefixes keys in every bucket', () async {
        final cellar = Cellar.atPath(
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

        await cellar.dispose();
      });

      test('rejects unknown defaultBucket', () {
        expect(
          () => Cellar.atPath(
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
          () => Cellar.atPath(
            tempDir.path,
            name: 'exports',
            buckets: {'Main': const BucketConfig()},
            defaultBucket: 'Main',
          ),
          throwsArgumentError,
        );
      });

      test('operations on unopened cellar throw StateError', () {
        final cellar = Cellar.atPath(tempDir.path, name: 'exports');
        expect(
          () => cellar.write('a', Uint8List.fromList([1])),
          throwsA(isA<StateError>()),
        );
      });

      test('open() is idempotent', () async {
        final cellar = Cellar.atPath(tempDir.path, name: 'exports');
        await cellar.open();
        await cellar.open(); // should be a no-op, not throw
        await cellar.write('a', Uint8List.fromList([1]));
        expect(File('${tempDir.path}/default/a').existsSync(), isTrue);
        await cellar.dispose();
      });

      test(
        'an open that fails in the wipe of a later bucket rethrows that error, '
        'and open can be called again once the cause is gone',
        () async {
          // A folder nobody may read where the scratch bucket's belongs: opening
          // it fails.
          final blocked = Directory('${tempDir.path}/cache')..createSync();
          File('${blocked.path}/a').writeAsStringSync('x');
          Process.runSync('chmod', ['000', blocked.path]);
          addTearDown(() => Process.runSync('chmod', ['755', blocked.path]));
          Cellar make() => Cellar.atPath(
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
          await cellar.dispose();
        },
        // The folder is made unreadable with chmod, which Windows has not.
        skip: Platform.isWindows ? 'POSIX permissions' : false,
      );

      test('close() prevents re-open', () async {
        final cellar = Cellar.atPath(tempDir.path, name: 'exports');
        await cellar.open();
        await cellar.dispose();
        expect(() => cellar.open(), throwsA(isA<StateError>()));
      });
    });
  });
}
