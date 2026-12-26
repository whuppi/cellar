/// The rules of the key namespace over the filesystem: the substrate that
/// keeps an object's metadata, a write's temp file and a delete's tombstone in
/// files beside the objects, so a key can collide with them.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart'
    show
        EncryptedBackend,
        ObjectNotFoundError,
        KeyConflictError,
        StorageBackend,
        StorageScope,
        WriteError,
        WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../batteries/key_namespace_battery.dart';
import '../../batteries/move_bucket_battery.dart';
import '../../batteries/move_prefix_battery.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

Future<List<String>> filesOf(VolatileFileSystem disk) async => [
  await for (final entry in disk.listFolder('/s', recursive: true))
    if (entry.isFile && !entry.path.startsWith('/s/.cellar/')) entry.path,
]..sort();

T tracked<T extends StorageBackend>(T backend) {
  addTearDown(backend.dispose);
  return backend;
}

void registerFileSystemKeyNamespaceTests() {
  group('key namespace on the filesystem', () {
    late Directory tempRoot;
    var counter = 0;
    setUpAll(() async => tempRoot = await makeTempDir('key_namespace_fs_'));
    tearDownAll(() async {
      try {
        await tempRoot.delete(recursive: true);
      } on FileSystemException {
        // A failed delete is ignored: the folder is left in the temp area.
      }
    });

    group('FileSystemBackend over VolatileFileSystem', () {
      late VolatileFileSystem disk;
      late FileSystemBackend backend;
      final one = Uint8List.fromList([1]);

      setUp(() {
        disk = VolatileFileSystem();
        backend = fileSystemBackendWithSeams('/s', os: disk);
        addTearDown(() => backend.dispose());
      });

      test('a write at depth 4 asks the disk for nothing the rule needs', () async {
        // The opening step is its own: the write is counted after it.
        await backend.exists('probe');
        disk.resetCounts();
        await backend.write('d1/d2/d3/k', one);

        // The reads, one comment line per number:
        //   readFile 4: the clock, three times: the fill's permission, the
        //     commit's permission, and the commit's tick (part 17's rule), and
        //     the format mark's content, read under the volume lock before the
        //     first write (P2)
        //   fileExists 2: the format mark's existence, before its read (P2,
        //     readFileSystemFormatMark), and the sidecar's existence, before the
        //     clock is taken (commitLocked's hadSidecar)
        //   statFile 2, folderExists 4: as before; no listing: the commit needs
        //     no walk. The folders look: the reserved folder and the bucket,
        //     before the pass that flushes their names, and the reserved and the
        //     owners folder, before the owner file is made.
        expect(disk.calls, {
          'statFile': 2,
          'fileExists': 2,
          'readFile': 4,
          'folderExists': 4,
        });
        // Derived from the commit's mutations, one per call the fake counts (a
        // write is two; a flush is one per path). In the order of the calls:
        //   2  the bucket and the reserved folder are created
        //   3  the reserved folder, the bucket and the root are flushed
        //   2  the owners folder is created, and the owner file with its lock
        //   4  the owner file, the owners folder, the reserved folder and the
        //      bucket are flushed
        //   5  the format mark's temp is written (2), flushed, renamed over the
        //      mark, and the reserved folder is flushed
        //   2  before the mark's temp, the locks folder and the volume's lock
        //      file are created: the mark is written under that lock
        //   1  the key's folder is created
        //   2  the body's temp is written
        //   1  the stripe's lock file is created
        //   2  the clock is created and written
        //   6  the sidecar's temp is written (2), the two temps are flushed (2),
        //      the sidecar's is renamed over it, and its folder is flushed
        //   1  the body is renamed over the key
        //   4  the chain is flushed: d3, d2, d1 and the bucket
        expect(disk.mutations, 35);
        expect(disk.listings, isEmpty);
      });

      test('a folder that holds a file a writer may still be filling is not '
          'removed, and the write fails as a write', () async {
        await backend.dispose();
        disk = VolatileFileSystem(now: DateTime.now);
        backend = fileSystemBackendWithSeams('/s', os: disk);
        await disk.createFolder('/s/a');
        const owner = '0123456789abcdef';
        const temp = '/s/a/x.cellar_write.${owner}fedcba9876543210';
        await disk.writeFile(temp, one);
        final lock = await disk.lockFile('/s/.cellar/owners/$owner');
        addTearDown(lock.release);

        await expectLater(
          backend.write('a', one),
          throwsA(allOf(isA<WriteError>(), isNot(isA<KeyConflictError>()))),
        );
        expect(await disk.fileExists(temp), isTrue);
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
            scope.materialize('present', privateCopy: true),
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
        // Each object holds its body and its sidecar (every object has one);
        // the two refused writes add nothing.
        expect(
          files,
          unorderedEquals([
            '/s/a',
            '/s/a.meta.json',
            '/s/d/x',
            '/s/d/x.meta.json',
          ]),
        );
      });
    });

    runKeyNamespaceBattery(
      'FileSystemBackend',
      () => tracked(FileSystemBackend('${tempRoot.path}/${counter++}')),
    );
    runKeyNamespaceBattery(
      'FileSystemBackend over VolatileFileSystem',
      () => tracked(
        fileSystemBackendWithSeams(
          '/volatile/${counter++}',
          os: VolatileFileSystem(),
        ),
      ),
    );
    runKeyNamespaceBattery(
      'EncryptedBackend over FileSystemBackend',
      () => tracked(
        EncryptedBackend(
          inner: tracked(
            fileSystemBackendWithSeams(
              '/volatile/${counter++}',
              os: VolatileFileSystem(),
            ),
          ),
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('namespace-key'),
        ),
      ),
    );

    runBulkOverlapBattery(
      'FileSystemBackend',
      () => FileSystemBackend('${tempRoot.path}/${counter++}'),
    );
    runBulkOverlapBattery(
      'EncryptedBackend over FileSystemBackend',
      () => tracked(
        EncryptedBackend(
          inner: tracked(FileSystemBackend('${tempRoot.path}/${counter++}')),
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('namespace-key'),
        ),
      ),
    );
    runMoveBucketBattery(
      'FileSystemBackend',
      () => tracked(FileSystemBackend('${tempRoot.path}/${counter++}')),
    );
    runMoveBucketBattery(
      'EncryptedBackend over FileSystemBackend',
      () => tracked(
        EncryptedBackend(
          inner: tracked(FileSystemBackend('${tempRoot.path}/${counter++}')),
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('namespace-key'),
        ),
      ),
    );
  });
}
