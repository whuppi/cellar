/// A bucket's folder is its name through the file system's name rule. A bucket
/// named like a Windows device is opened in its encoded folder, and a store an
/// earlier build made under the plain name is renamed to it. Real folders, so
/// the system's own refusals are the ones tested.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/cellar/cellar.dart';
import 'package:cellar/src/cellar/bucket_config.dart';
import 'package:cellar/src/cellar/default_backend/default_backend_io.dart';
import 'package:cellar/src/cellar/storage_roots.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

const _encoded = {
  'con': '!!con',
  'nul': '!!nul',
  'com1': '!!com1',
  'main': 'main',
};

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

/// A store at [folder] holding [key] as [text], written by a backend of that
/// folder and closed.
Future<void> _storeAt(String folder, String key, String text) async {
  final backend = FileSystemBackend(folder);
  await backend.write(key, _bytes(text));
  await backend.dispose();
}

/// Whether the system lets a folder with [name] be made under [parent]: a
/// Windows device name does not, and the plain-name tests cannot run there.
bool _canMake(String parent, String name) {
  try {
    Directory('$parent/$name').createSync(recursive: true);
    Directory('$parent/$name').deleteSync(recursive: true);
    return true;
  } on FileSystemException {
    return false;
  }
}

/// Runs `chmod`; a system without it changes nothing, and the probe of the test
/// that needs a refusal then finds none.
void _chmod(List<String> arguments) {
  try {
    Process.runSync('chmod', arguments);
  } on ProcessException {
    // No such program here.
  }
}

/// Whether [path] holds a folder. A system that has no such name (a Windows
/// device) answers with an error, which is no.
bool _holdsFolder(String path) {
  try {
    return Directory(path).existsSync();
  } on FileSystemException {
    return false;
  }
}

void registerBucketFolderTests() {
  group('a bucket named like a Windows device', () {
    late Directory tempDir;
    late String root;
    late StorageRoots roots;

    setUp(() async {
      tempDir = await makeTempDir('cellar_bucket_');
      root = tempDir.path;
      roots = StorageRoots(persistent: root, purgeable: '$root/purgeable');
    });

    tearDown(() async {
      // A test that made the parent read-only gives its write back, or the
      // delete below fails.
      _chmod(['-R', 'u+w', root]);
      if (tempDir.existsSync()) await tempDir.delete(recursive: true);
    });

    for (final bucket in _encoded.keys) {
      final folder = _encoded[bucket]!;

      test('$bucket: a fresh store opens in the folder $folder', () async {
        final backend = await initBackendForBucket(
          name: 'app',
          bucket: bucket,
          purgeable: false,
          roots: roots,
        );
        addTearDown(backend.dispose);

        await backend.write('k', _bytes('v'));

        expect(await backend.read('k'), _bytes('v'));
        expect(Directory('$root/app/$folder').existsSync(), isTrue);
        if (folder != bucket) {
          expect(_holdsFolder('$root/app/$bucket'), isFalse);
        }
      });

      test('$bucket: a store at the plain name is opened, read, listed and '
          'renamed to $folder', () async {
        if (folder == bucket) return;
        if (!_canMake(root, bucket)) {
          markTestSkipped('this system has no plain folder named $bucket');
          return;
        }
        await _storeAt('$root/app/$bucket', 'k', 'v');

        final backend = await initBackendForBucket(
          name: 'app',
          bucket: bucket,
          purgeable: false,
          roots: roots,
        );
        addTearDown(backend.dispose);

        expect(await backend.read('k'), _bytes('v'));
        expect(
          [
            for (final entry in (await backend.listPage('', limit: 10)).entries)
              entry.key,
          ],
          ['k'],
        );
        expect(_holdsFolder('$root/app/$bucket'), isFalse);
        expect(Directory('$root/app/$folder').existsSync(), isTrue);
      });

      test('$bucket: with both folders the encoded one is used and the plain '
          'one is untouched', () async {
        if (folder == bucket) return;
        if (!_canMake(root, bucket)) {
          markTestSkipped('this system has no plain folder named $bucket');
          return;
        }
        await _storeAt('$root/app/$bucket', 'p', 'plain');
        await _storeAt('$root/app/$folder', 'e', 'encoded');

        final backend = await initBackendForBucket(
          name: 'app',
          bucket: bucket,
          purgeable: false,
          roots: roots,
        );
        addTearDown(backend.dispose);

        expect(await backend.read('e'), _bytes('encoded'));
        expect(await backend.exists('p'), isFalse);
        final plain = FileSystemBackend('$root/app/$bucket');
        addTearDown(plain.dispose);
        expect(await plain.read('p'), _bytes('plain'));
      });

      test('$bucket: a rename the system refuses leaves the plain folder in '
          'use', () async {
        if (folder == bucket) return;
        if (!_canMake(root, bucket)) {
          markTestSkipped('this system has no plain folder named $bucket');
          return;
        }
        await _storeAt('$root/app/$bucket', 'k', 'v');
        // The probe: a read-only parent refuses a new name. A user the system
        // lets write there (root) cannot be refused, so the test is skipped.
        _chmod(['u-w', '$root/app']);
        try {
          File('$root/app/probe').createSync();
        } on FileSystemException {
          // Refused, as the test needs.
        }
        if (File('$root/app/probe').existsSync()) {
          File('$root/app/probe').deleteSync();
          _chmod(['u+w', '$root/app']);
          markTestSkipped('the parent folder is writable here: no refusal');
          return;
        }

        final backend = await initBackendForBucket(
          name: 'app',
          bucket: bucket,
          purgeable: false,
          roots: roots,
        );
        addTearDown(backend.dispose);

        expect(await backend.read('k'), _bytes('v'));
        expect(_holdsFolder('$root/app/$bucket'), isTrue);
        expect(Directory('$root/app/$folder').existsSync(), isFalse);
      });
    }

    for (final path in ['/root/app/!!con', '/root/app/con']) {
      test('an open whose look at $path the system refuses is a StoreOpenError '
          'naming the bucket, and the next open works', () async {
        const refused = FileSystemException(
          'Permission denied',
          '/root/app',
          OSError('Permission denied', 13),
        );
        final disk = VolatileFileSystem()
          ..throwOnRead(path, refused, existence: true);
        final cellar = Cellar(
          name: 'app',
          buckets: const {'con': BucketConfig()},
          defaultBucket: 'con',
          roots: const StorageRoots(persistent: '/root', purgeable: '/cache'),
        );
        addTearDown(cellar.dispose);

        await expectLater(
          withFileSystemOs(disk, cellar.open),
          throwsA(
            isA<StoreOpenError>()
                .having((e) => e.key, 'key', 'con')
                .having((e) => e.causeName, 'name', 'FileSystemException')
                .having(
                  (e) => e.causeMessage,
                  'message',
                  startsWith('Permission denied, path = '),
                )
                .having((e) => e.cause, 'cause', same(refused)),
          ),
        );
        expect(disk.mutations, 0, reason: 'nothing was made');

        final healed = VolatileFileSystem();
        await withFileSystemOs(healed, cellar.open);
        expect(cellar.isOpen, isTrue);
      });
    }

    test('a look at another root, made only to tell of it, skips a root the '
        'system refuses: the open works and tells of the others', () async {
      const refused = FileSystemException(
        'Permission denied',
        '/closed/app',
        OSError('Permission denied', 13),
      );
      final disk = VolatileFileSystem()
        ..throwOnRead('/closed/app/main', refused, existence: true);
      await disk.createFolder('/kept/app/main');
      final notices = <String>[];
      final cellar = Cellar(
        name: 'app',
        buckets: const {'main': BucketConfig()},
        defaultBucket: 'main',
        roots: const StorageRoots(
          persistent: '/root',
          purgeable: '/closed',
          noBackup: '/kept',
        ),
        onNotice: (notice) => notices.add(notice.message),
      );
      addTearDown(cellar.dispose);

      await withFileSystemOs(disk, cellar.open);
      expect(cellar.isOpen, isTrue);
      await cellar.write('k', _bytes('v'));
      expect(await cellar.read('k'), _bytes('v'));
      expect(notices.where((notice) => notice.contains('Another folder of')), [
        contains('/kept/app/main'),
      ]);
      expect(notices.where((notice) => notice.contains('/closed')), isEmpty);
    });

    test('the plaintext store of con uses its encoded folder and does not '
        'rename a plain one', () async {
      if (!_canMake('$root/store/.cellar-plaintext', 'con')) {
        markTestSkipped('this system has no plain folder named con');
        return;
      }
      await _storeAt('$root/store/.cellar-plaintext/con', 'p', 'plain');

      final backend = await initPlaintextBackend(
        root: '$root/store',
        bucket: 'con',
      );
      addTearDown(backend!.dispose);
      await backend.write('k', _bytes('v'));

      expect(
        Directory('$root/store/.cellar-plaintext/!!con').existsSync(),
        isTrue,
      );
      final plain = FileSystemBackend('$root/store/.cellar-plaintext/con');
      addTearDown(plain.dispose);
      expect(await plain.read('p'), _bytes('plain'));
    });
  });
}
