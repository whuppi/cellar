/// The rules of the key namespace over the filesystem: the substrate that
/// keeps an object's metadata, a write's temp file and a delete's tombstone in
/// files beside the objects, so a key can collide with them.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart'
    show
        ChunkedBackend,
        EncryptedBackend,
        ObjectNotFoundError,
        KeyConflictError,
        StorageScope,
        WriteError,
        WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../batteries/key_namespace_battery.dart';
import '../../batteries/move_bucket_battery.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

Future<List<String>> filesOf(VolatileFileSystem disk) async => [
  await for (final entry in disk.listFolder('/s', recursive: true))
    if (entry.isFile && !entry.path.startsWith('/s/.cellar/')) entry.path,
]..sort();

void registerFileSystemKeyNamespaceTests() {
  group('key namespace on the filesystem', () {
    late Directory tempRoot;
    var counter = 0;
    setUpAll(() async => tempRoot = await makeTempDir('key_namespace_fs_'));
    tearDownAll(() async {
      try {
        await tempRoot.delete(recursive: true);
      } on FileSystemException {
        // Best-effort cleanup of a temp folder.
      }
    });

    group('FileSystemBackend over VolatileFileSystem', () {
      late VolatileFileSystem disk;
      late FileSystemBackend backend;
      final one = Uint8List.fromList([1]);

      setUp(() {
        disk = VolatileFileSystem();
        backend = FileSystemBackend('/s', os: disk);
      });

      test(
        'a write at depth 4 asks the disk for nothing the rule needs',
        () async {
          await backend.write('d1/d2/d3/k', one);

          // The one read of a file is the bucket's clock.
          expect(disk.calls, {'statFile': 2, 'fileExists': 1, 'readFile': 1});
          // The ten of the write, and the five of its commit's lock: the folder
          // of the lock files, the stripe's file, the clock's file, the clock's
          // write, and the time set on the body's temp.
          expect(disk.mutations, 15);
          expect(disk.listings, isEmpty);
        },
      );

      test('a folder that holds a file no object owns, one that a writer may '
          'still be filling, is not removed, and the write fails as a '
          'write', () async {
        // The fake's default clock stamps files at the start of 1970, which
        // is a leftover; a writer in flight stamps them now.
        disk = VolatileFileSystem(now: DateTime.now);
        backend = FileSystemBackend('/s', os: disk);
        await disk.createFolder('/s/a');
        await disk.writeFile('/s/a/x.cellar_write.0123456789abcdef', one);

        await expectLater(
          backend.write('a', one),
          throwsA(allOf(isA<WriteError>(), isNot(isA<KeyConflictError>()))),
        );
        expect(
          await disk.fileExists('/s/a/x.cellar_write.0123456789abcdef'),
          isTrue,
        );
      });

      test(
        'a refused write with metadata leaves no metadata file behind',
        () async {
          await backend.write('d/x', one);

          await expectLater(
            backend.write('d', one, const WriteOptions(metadata: {'m': '1'})),
            throwsA(isA<KeyConflictError>()),
          );

          expect(await disk.fileExists('/s/d.meta.json'), isFalse);
          expect(await backend.read('d/x'), one);
        },
      );

      test(
        'a prefixed scope names the caller\'s key when materialize fails',
        () async {
          final scope = StorageScope(backend, keyPrefix: 'user/u1');
          await expectLater(
            scope.materialize('missing'),
            throwsA(
              isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'missing'),
            ),
          );

          await scope.write('present', one);
          disk.throwAt(
            1,
            FileSystemException('No space left on device', '/tmp'),
          );
          await expectLater(
            scope.materialize('present', exclusive: true),
            throwsA(isA<WriteError>().having((e) => e.key, 'key', 'present')),
          );
        },
      );

      test('a move onto a key below the source, or onto the folder of the '
          'source, leaves no file for the destination', () async {
        final options = const WriteOptions(contentType: 'c/t');
        await backend.write('a', one, options);
        await expectLater(
          backend.move('a', 'a/x'),
          throwsA(isA<KeyConflictError>()),
        );
        expect(await filesOf(disk), ['/s/a', '/s/a.meta.json']);

        await backend.delete('a');
        await backend.write('b/x', one, options);
        await expectLater(
          backend.move('b/x', 'b'),
          throwsA(isA<KeyConflictError>()),
        );
        expect(await filesOf(disk), ['/s/b/x', '/s/b/x.meta.json']);
      });

      test('a refused write leaves no temp behind', () async {
        await backend.write('a', one);
        await backend.write('d/x', one);

        await expectLater(
          backend.write('a/x', one),
          throwsA(isA<KeyConflictError>()),
        );
        await expectLater(
          backend.write('d', one),
          throwsA(isA<KeyConflictError>()),
        );

        final files = [
          await for (final entry in disk.listFolder('/s', recursive: true))
            if (entry.isFile && !entry.path.startsWith('/s/.cellar/'))
              entry.path,
        ];
        expect(files, unorderedEquals(['/s/a', '/s/d/x']));
      });
    });

    runKeyNamespaceBattery(
      'FileSystemBackend',
      () => FileSystemBackend('${tempRoot.path}/${counter++}'),
    );
    runKeyNamespaceBattery(
      'FileSystemBackend over VolatileFileSystem',
      () =>
          FileSystemBackend('/volatile/${counter++}', os: VolatileFileSystem()),
    );
    runKeyNamespaceBattery(
      'ChunkedBackend over FileSystemBackend',
      () => ChunkedBackend(
        inner: FileSystemBackend(
          '/volatile/${counter++}',
          os: VolatileFileSystem(),
        ),
      ),
    );
    runKeyNamespaceBattery(
      'EncryptedBackend over FileSystemBackend',
      () => EncryptedBackend(
        inner: FileSystemBackend(
          '/volatile/${counter++}',
          os: VolatileFileSystem(),
        ),
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('namespace-key'),
      ),
    );

    runMoveBucketBattery(
      'FileSystemBackend',
      () => FileSystemBackend('${tempRoot.path}/${counter++}'),
    );
    runMoveBucketBattery(
      'EncryptedBackend over FileSystemBackend',
      () => EncryptedBackend(
        inner: FileSystemBackend('${tempRoot.path}/${counter++}'),
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('namespace-key'),
      ),
    );
  });
}
