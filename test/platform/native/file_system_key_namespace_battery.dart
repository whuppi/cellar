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

        // The reads: the bucket's clock (readFile 1), and the file lookups of
        // the write (statFile 2, fileExists 1). The folder look is new: the
        // sidecar's folder is checked before it is flushed (folderExists 1).
        // No listing: the commit needs no walk.
        // The owner (plan A8, group 2) is taken at the write's first temp: the
        // folder check of the reserved folder and of the owners folder, both
        // missing on this fresh disk (+2 folderExists), and the write's own
        // store format mark, written before the object, flushes the bucket and
        // reserved folders it creates, which checks the folder of each one's
        // parent (+2; the bucket's own check is gone). The owners folder is
        // created here, so the owner file's flush first checks the parent of
        // that folder (+1): the owner file is on the disk before its first temp.
        expect(disk.calls, {
          'statFile': 2,
          'fileExists': 1,
          'readFile': 1,
          'folderExists': 6,
        });
        // Derived from the commit's mutations, one per call the fake counts (a
        // write is two). Before: the ten of the write and the five of its lock,
        // with the time set on the body's temp among them. The time set is gone
        // (-1). New: the sidecar's temp written (+2), flushed (+1), renamed over
        // the sidecar (+1), and its folder flushed (+1). 15 - 1 + 5 = 19.
        // Traced on the group 1 commit (19) and on this code (22): the owner
        // adds three mutations, its reserved folder `.cellar` (createFolder,
        // since the owners folder needs it), its `owners` folder (createFolder),
        // and its lock file (lockFile creates it). The lock path costs the same
        // 2 mutations as before, since the fake makes `.cellar/locks` inside it.
        // The store's format mark is written by temp and rename on the first
        // write: its temp is written (+2), flushed (+1), renamed over the mark
        // (+1), and the reserved folder is flushed (+1). 22 + 5 = 27. The mark
        // comes before the object now, and it creates the bucket folder first:
        // that creation is a folder call (+1) and its flush (+1). 27 + 2 = 29.
        // The owner file is flushed before its first temp: the file (+1), its
        // folder (+1), and the parent of the owners folder created here (+1).
        // 29 + 3 = 32.
        expect(disk.mutations, 32);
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
