/// Database files on the filesystem substrate: a key an engine opens in
/// place, addressed like any other key. The web substrate's suite is
/// `test/platform/web/database_file_battery.dart`.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart'
    as native;
import 'package:test/test.dart';

import '../../harness/capability_wrapper.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/in_memory_backend.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await makeTempDir('cellar_dbfile_');
  });
  tearDown(() async {
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  /// What an engine does: write bytes at the path cellar handed it.
  Future<void> databaseFileWrites(DatabaseFile file, List<int> bytes) async {
    final path = (file as DatabaseFilePath).path;
    await File(path).writeAsBytes(bytes, flush: true);
  }

  group('FileSystemBackend as a DatabaseFileHost', () {
    test(
      'databaseFile answers a path under the key and creates its parent',
      () async {
        final backend = FileSystemBackend('${tempDir.path}/main');
        final file = await backend.databaseFile('profiles/p1/profile.sqlite');
        expect(file, isA<DatabaseFilePath>());
        final native = file as DatabaseFilePath;
        expect(native.key, 'profiles/p1/profile.sqlite');
        expect(native.path, '${tempDir.path}/main/profiles/p1/profile.sqlite');
        expect(
          Directory('${tempDir.path}/main/profiles/p1').existsSync(),
          isTrue,
        );
        expect(
          File(native.path).existsSync(),
          isFalse,
          reason: 'cellar never writes the bytes',
        );
        expect(await backend.databaseFile('profiles/p1/profile.sqlite'), file);
        await backend.dispose();
      },
    );

    test(
      'a filesystem cannot tell a database file apart — isDatabaseFile is false',
      () async {
        final backend = FileSystemBackend('${tempDir.path}/main');
        final file = await backend.databaseFile('db/a.sqlite');
        await databaseFileWrites(file, [1, 2, 3]);
        expect(await backend.isDatabaseFile('db/a.sqlite'), isFalse);
        // …and the ordinary object doors already cover it.
        expect(await backend.exists('db/a.sqlite'), isTrue);
        expect((await backend.head('db/a.sqlite'))!.size, 3);
        await backend.dispose();
      },
    );

    test('a database file whose file exists follows the key rule of every '
        'object', () async {
      final backend = FileSystemBackend('${tempDir.path}/main');
      final file = await backend.databaseFile('d1');
      await databaseFileWrites(file, [1, 2, 3]);

      await expectLater(
        backend.write('d1/x', Uint8List.fromList([1])),
        throwsA(
          isA<KeyConflictError>()
              .having((e) => e.key, 'key', 'd1/x')
              .having((e) => e.conflictsWith, 'conflictsWith', 'd1'),
        ),
      );
      await expectLater(
        backend.databaseFile('d1/db'),
        throwsA(isA<KeyConflictError>()),
      );
      await backend.dispose();
    });

    test('copyDatabaseFile lands at the destination host\'s path', () async {
      final source = FileSystemBackend('${tempDir.path}/a');
      final dest = FileSystemBackend('${tempDir.path}/b');
      await databaseFileWrites(await source.databaseFile('x.sqlite'), [
        7,
        7,
        7,
      ]);
      await source.copyDatabaseFile('x.sqlite', dest, 'y.sqlite');
      expect(await File('${tempDir.path}/b/y.sqlite').readAsBytes(), [7, 7, 7]);
      await source.dispose();
      await dest.dispose();
    });

    test('copyDatabaseFile of a missing source is FileNotFoundError', () async {
      final source = FileSystemBackend('${tempDir.path}/a');
      final dest = FileSystemBackend('${tempDir.path}/b');
      await expectLater(
        source.copyDatabaseFile('missing.sqlite', dest, 'y.sqlite'),
        throwsA(isA<FileNotFoundError>()),
      );
      await source.dispose();
      await dest.dispose();
    });

    test('copyDatabaseFile onto its own key leaves the bytes', () async {
      final backend = FileSystemBackend('${tempDir.path}/a');
      await databaseFileWrites(await backend.databaseFile('x.sqlite'), [
        7,
        8,
        9,
      ]);
      await backend.copyDatabaseFile('x.sqlite', backend, 'x.sqlite');
      expect(await File('${tempDir.path}/a/x.sqlite').readAsBytes(), [7, 8, 9]);
      await backend.dispose();
    });

    test('copyDatabaseFile onto its own key mutates nothing', () async {
      final disk = VolatileFileSystem();
      final backend = native.FileSystemBackend('/store', os: disk);
      await backend.write('x.sqlite', Uint8List.fromList([7, 8, 9]));

      final before = disk.mutations;
      await backend.copyDatabaseFile('x.sqlite', backend, 'x.sqlite');

      expect(disk.mutations, before);
      expect(await backend.read('x.sqlite'), [7, 8, 9]);
      await backend.dispose();
    });

    test(
      'copyDatabaseFile of a missing source onto itself is not found',
      () async {
        final backend = FileSystemBackend('${tempDir.path}/a');
        await expectLater(
          backend.copyDatabaseFile('x.sqlite', backend, 'x.sqlite'),
          throwsA(isA<FileNotFoundError>()),
        );
        await backend.dispose();
      },
    );
  });

  group('Cellar over the filesystem', () {
    late Cellar cellar;

    setUp(() async {
      cellar = Cellar.atPath(
        tempDir.path,
        name: 'home',
        buckets: {
          'profiles': const BucketConfig(),
          'backups': const BucketConfig(),
        },
        defaultBucket: 'profiles',
      );
      await cellar.open();
    });
    tearDown(() => cellar.close());

    test('a database file is a member of the key space', () async {
      final file = await cellar.databaseFile('p1/profile.sqlite');
      await databaseFileWrites(file, [1, 2, 3, 4]);
      // A companion an engine keeps beside its file is a sibling key.
      await File(
        '${tempDir.path}/profiles/p1/profile.sqlite-wal',
      ).writeAsBytes([9]);
      await cellar.write('p1/files/avatar', Uint8List.fromList([5]));

      final keys = await cellar.listKeys('p1/');
      expect(keys.toSet(), {
        'p1/profile.sqlite',
        'p1/profile.sqlite-wal',
        'p1/files/avatar',
      });
      expect(await cellar.exists('p1/profile.sqlite'), isTrue);
      expect((await cellar.head('p1/profile.sqlite'))!.size, 4);
    });

    test(
      'deletePrefix over the key takes the file and its companions',
      () async {
        final file = await cellar.databaseFile('p1/profile.sqlite');
        await databaseFileWrites(file, [1]);
        await File(
          '${tempDir.path}/profiles/p1/profile.sqlite-wal',
        ).writeAsBytes([9]);
        await File(
          '${tempDir.path}/profiles/p1/profile.sqlite-shm',
        ).writeAsBytes([9]);
        await cellar.write('p1/files/keep', Uint8List.fromList([5]));

        await cellar.deletePrefix('p1/profile.sqlite');

        expect((await cellar.listKeys('p1/')).toSet(), {'p1/files/keep'});
      },
    );

    test(
      'copyPrefixAcrossBuckets carries database file, companions and objects',
      () async {
        await databaseFileWrites(
          await cellar.databaseFile('p1/profile.sqlite'),
          [1, 2],
        );
        await File(
          '${tempDir.path}/profiles/p1/profile.sqlite-wal',
        ).writeAsBytes([3]);
        await cellar.write(
          'p1/files/a',
          Uint8List.fromList([4]),
          contentType: 'text/plain',
        );

        await cellar.copyPrefixAcrossBuckets(
          fromBucket: 'profiles',
          fromPrefix: 'p1/',
          toBucket: 'backups',
          toPrefix: 'p1.v3/',
        );

        final copied = await cellar.listKeys('p1.v3/', bucket: 'backups');
        expect(copied.toSet(), {
          'p1.v3/profile.sqlite',
          'p1.v3/profile.sqlite-wal',
          'p1.v3/files/a',
        });
        expect(
          await File(
            '${tempDir.path}/backups/p1.v3/profile.sqlite',
          ).readAsBytes(),
          [1, 2],
        );
        final head = await cellar.head('p1.v3/files/a', bucket: 'backups');
        expect(head!.contentType, 'text/plain', reason: 'metadata travels');
        // The source is untouched.
        expect((await cellar.listKeys('p1/')).length, 3);
      },
    );

    test('move adopts a file under a new key', () async {
      await databaseFileWrites(await cellar.databaseFile('p1/world.sqlite'), [
        1,
      ]);
      await cellar.move('p1/world.sqlite', 'p1/profile.sqlite');
      expect(await cellar.exists('p1/world.sqlite'), isFalse);
      expect(await cellar.exists('p1/profile.sqlite'), isTrue);
    });

    test('a move or a copy onto the same key keeps the file', () async {
      await databaseFileWrites(await cellar.databaseFile('p1/profile.sqlite'), [
        1,
        2,
      ]);
      await cellar.move('p1/profile.sqlite', 'p1/profile.sqlite');
      await cellar.copy('p1/profile.sqlite', 'p1/profile.sqlite');
      await cellar.copyAcrossBuckets(
        fromBucket: 'profiles',
        fromKey: 'p1/profile.sqlite',
        toBucket: 'profiles',
        toKey: 'p1/profile.sqlite',
      );
      await cellar.moveAcrossBuckets(
        fromBucket: 'profiles',
        fromKey: 'p1/profile.sqlite',
        toBucket: 'profiles',
        toKey: 'p1/profile.sqlite',
      );
      expect(
        await File('${tempDir.path}/profiles/p1/profile.sqlite').readAsBytes(),
        [1, 2],
      );
    });

    test('wipeBucket removes database files with everything else', () async {
      await databaseFileWrites(await cellar.databaseFile('p1/profile.sqlite'), [
        1,
      ]);
      await cellar.wipeBucket('profiles');
      expect(await cellar.listKeys(''), isEmpty);
    });
  });

  group('keyPrefix and decorators', () {
    test(
      'the returned key is scope-relative; the path carries the prefix',
      () async {
        final scope = StorageScope(
          FileSystemBackend('${tempDir.path}/main'),
          keyPrefix: 'tenant/t1',
        );
        final file = await scope.databaseFile('db.sqlite') as DatabaseFilePath;
        expect(file.key, 'db.sqlite');
        expect(file.path, '${tempDir.path}/main/tenant/t1/db.sqlite');
      },
    );

    test(
      'EncryptedBackend offers the inner host — database files are outside encryption',
      () async {
        final inner = FileSystemBackend('${tempDir.path}/main');
        final encrypted = EncryptedBackend(
          inner: inner,
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('k'),
        );
        final host = encrypted.capabilities.databaseFiles!;
        expect(host, same(inner));
        expect(
          await host.databaseFile('db.sqlite'),
          await inner.databaseFile('db.sqlite'),
        );
        expect(await host.isDatabaseFile('db.sqlite'), isFalse);
        await encrypted.dispose();
        await inner.dispose();
      },
    );

    test('ChunkedBackend offers a hosting backing', () async {
      final backing = FileSystemBackend('${tempDir.path}/main');
      final chunked = ChunkedBackend(backing: backing);
      expect(chunked.capabilities.databaseFiles, same(backing));
      await chunked.dispose();
      await backing.dispose();
    });

    test('a database file opened through an encrypted stack works', () async {
      final inner = FileSystemBackend('${tempDir.path}/main');
      final encrypted = EncryptedBackend(
        inner: ChunkedBackend(backing: inner),
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('k'),
      );
      final scope = StorageScope(encrypted);
      final file = await scope.databaseFile('db.sqlite');
      await databaseFileWrites(file, [1, 2, 3]);
      expect(await File('${tempDir.path}/main/db.sqlite').readAsBytes(), [
        1,
        2,
        3,
      ]);
      await encrypted.dispose();
      await inner.dispose();
    });

    test('a wrapper that does not pass the host on hides it, typed', () async {
      final inner = FileSystemBackend('${tempDir.path}/main');
      final hidden = CapabilityWrapper(inner);
      final encryptedOverHidden = EncryptedBackend(
        inner: hidden,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('k'),
      );

      for (final stack in <StorageBackend>[hidden, encryptedOverHidden]) {
        expect(stack.capabilities.databaseFiles, isNull);
        final scope = StorageScope(stack);
        expect(await scope.isDatabaseFile('db.sqlite'), isFalse);
        await expectLater(
          scope.databaseFile('db.sqlite'),
          throwsA(isA<DatabaseFileUnsupportedError>()),
        );
      }
      await inner.dispose();
    });

    test('a wrapper that passes the host on offers it', () async {
      final inner = FileSystemBackend('${tempDir.path}/main');
      final open = CapabilityWrapper(inner, passesOn: true);

      expect(open.capabilities.databaseFiles, same(inner));
      final file = await StorageScope(open).databaseFile('db.sqlite');
      expect(file, isA<DatabaseFilePath>());
      await inner.dispose();
    });

    test('every stack over the filesystem says what it can do', () async {
      final inner = FileSystemBackend('${tempDir.path}/main');
      final chunked = ChunkedBackend(backing: inner);
      final encrypted = EncryptedBackend(
        inner: inner,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('k'),
      );
      final encryptedOverChunked = EncryptedBackend(
        inner: chunked,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('k'),
      );
      final chunkedOverEncrypted = ChunkedBackend(backing: encrypted);

      expect(inner.capabilities.databaseFiles, same(inner));
      expect(inner.capabilities.chunkStore, isNull);
      for (final stack in <StorageBackend>[
        chunked,
        encrypted,
        encryptedOverChunked,
        chunkedOverEncrypted,
      ]) {
        expect(stack.capabilities.databaseFiles, same(inner));
        expect(stack.capabilities.chunkStore, isNull);
      }
      await inner.dispose();
    });

    test(
      'a backend with no substrate an engine can open refuses, typed',
      () async {
        final cellar = Cellar.withBackends({
          'main': InMemoryBackend(),
        }, defaultBucket: 'main');
        await cellar.open();
        await expectLater(
          cellar.databaseFile('db.sqlite'),
          throwsA(isA<DatabaseFileUnsupportedError>()),
        );
        final wrapped = EncryptedBackend(
          inner: InMemoryBackend(),
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('k'),
        );
        expect(wrapped.capabilities.databaseFiles, isNull);
        final scope = StorageScope(wrapped);
        await expectLater(
          scope.databaseFile('db.sqlite'),
          throwsA(isA<DatabaseFileUnsupportedError>()),
        );
        expect(await scope.isDatabaseFile('db.sqlite'), isFalse);
        await cellar.close();
      },
    );
  });
}
