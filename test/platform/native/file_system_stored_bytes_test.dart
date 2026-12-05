/// Stored-bytes reports of the filesystem backend: the shared battery over a
/// real folder, the volatile disk and the encryption layer, the database-file
/// rows, and the rule that a report is made exactly when the listing changes,
/// at every point where an operation is made to fail.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../batteries/stored_bytes_battery.dart';
import '../../batteries/stored_total_model_battery.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/kill_points.dart';
import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

Uint8List _bytes(int length, [int salt = 1]) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (i * 7 + salt) % 251]);

Future<Map<String, int>> _walk(StorageBackend backend) async {
  final sizes = <String, int>{};
  String? cursor;
  for (var i = 0; i < 10000; i++) {
    final page = await backend.listPage('', cursor: cursor, limit: 3);
    for (final entry in page.entries) {
      if (entry.storedBytes > 0) sizes[entry.key] = entry.storedBytes;
    }
    cursor = page.cursor;
    if (cursor == null) return sizes;
  }
  fail('a walk did not end');
}

/// A disk whose `fileExists` of [watched] throws once a rename has happened
/// while [armed], as a volume that fails after the rename does.
final class _FailsAfterRename extends VolatileFileSystem {
  _FailsAfterRename(this.watched);

  final String watched;
  bool armed = false;
  bool _renamed = false;

  @override
  Future<void> renameOver(String fromPath, String toPath) async {
    await super.renameOver(fromPath, toPath);
    if (armed) _renamed = true;
  }

  @override
  Future<bool> fileExists(String path) async {
    if (_renamed && path == watched) {
      throw FileSystemException('injected', path);
    }
    return super.fileExists(path);
  }
}

EncryptedBackend _encrypted(StorageBackend inner) => EncryptedBackend(
  inner: inner,
  encryptor: FakeEncryptor(streamChunkSize: 64),
  keyResolver: const FixedKeyResolver('stored-bytes'),
);

void main() {
  late Directory tempRoot;
  var counter = 0;
  setUpAll(() async => tempRoot = await makeTempDir('stored_bytes_fs_'));
  tearDownAll(() async {
    try {
      await tempRoot.delete(recursive: true);
    } on FileSystemException {
      // Best-effort cleanup of a scratch folder.
    }
  });

  FileSystemBackend realFolder() =>
      FileSystemBackend('${tempRoot.path}/${counter++}');
  FileSystemBackend volatileDisk() =>
      FileSystemBackend('/volatile/${counter++}', os: VolatileFileSystem());

  runStoredBytesBattery('FileSystemBackend on a real folder', () {
    return plainStack(realFolder());
  });
  runStoredBytesBattery('FileSystemBackend on the volatile disk', () {
    return plainStack(volatileDisk());
  });
  runStoredBytesBattery('EncryptedBackend over a real folder', () {
    return plainStack(_encrypted(realFolder()), materializes: true);
  });
  runStoredBytesBattery('EncryptedBackend over the volatile disk', () {
    return plainStack(_encrypted(volatileDisk()));
  });
  runStoredBytesBattery('a StorageScope over a real folder', () {
    return scopedStack(realFolder());
  });

  runStoredTotalModelBattery(
    'FileSystemBackend on a real folder',
    () => plainStack(realFolder()),
    seeds: 20,
  );
  runStoredTotalModelBattery(
    'FileSystemBackend on the volatile disk',
    () => plainStack(volatileDisk()),
    seeds: 20,
  );
  runStoredTotalModelBattery(
    'EncryptedBackend over a real folder',
    () => plainStack(_encrypted(realFolder())),
    seeds: 20,
  );

  test('a move whose source check fails after the rename closes the source '
      'with unknown', () async {
    final disk = _FailsAfterRename('/store/a');
    final backend = FileSystemBackend('/store', os: disk);
    await backend.write('a', _bytes(50));
    final got = <StoredBytesReport>[];
    backend.capabilities.storedBytes!.listen(got.add);
    disk.armed = true;

    await expectLater(backend.move('a', 'b'), throwsA(anything));

    expect(got, [
      const StoredBytesChanging('b', before: 0),
      const StoredBytesChanging('a', before: 50),
      const StoredBytesChanged('b', before: 0, after: 50),
      const StoredBytesUnknown('a'),
    ]);
  });

  group('database files', () {
    late List<StoredBytesReport> got;

    FileSystemBackend watched() {
      final backend = realFolder();
      got = [];
      addTearDown(backend.capabilities.storedBytes!.listen(got.add));
      return backend;
    }

    test('databaseFile reports unknown for its key', () async {
      final backend = watched();
      await backend.databaseFile('db/main.sqlite');
      expect(got, [const StoredBytesUnknown('db/main.sqlite')]);
    });

    test('a failed databaseFile reports nothing', () async {
      final backend = watched();
      await backend.write('db', _bytes(10));
      got.clear();
      await expectLater(
        backend.databaseFile('db/main.sqlite'),
        throwsA(isA<KeyConflictError>()),
      );
      expect(got, isEmpty);
    });

    test('copyDatabaseFile reports on the destination backend only', () async {
      final source = watched();
      final sourceGot = got;
      final dest = realFolder();
      final destGot = <StoredBytesReport>[];
      addTearDown(dest.capabilities.storedBytes!.listen(destGot.add));
      await source.write('db/main.sqlite', _bytes(40));
      sourceGot.clear();
      destGot.clear();
      await source.copyDatabaseFile('db/main.sqlite', dest, 'copy.sqlite');
      expect(sourceGot, isEmpty);
      expect(destGot, [
        const StoredBytesUnknown('copy.sqlite'),
        const StoredBytesUnknown('copy.sqlite'),
      ]);
      expect(await _walk(dest), {'copy.sqlite': 40});
    });

    test('copyDatabaseFile within one backend reports unknown', () async {
      final backend = watched();
      await backend.write('db/main.sqlite', _bytes(40));
      got.clear();
      await backend.copyDatabaseFile('db/main.sqlite', backend, 'b.sqlite');
      expect(got, everyElement(const StoredBytesUnknown('b.sqlite')));
      expect(got, isNotEmpty);
      expect(await _walk(backend), {'db/main.sqlite': 40, 'b.sqlite': 40});
    });
  });

  group('a report is made exactly when the listing changes', () {
    final failure = FileSystemException('injected', '/volatile');
    Map<String, int> known = {};
    var open = <String, int>{};

    Future<void> arrangeWith(
      FileSystemBackend backend,
      Future<void> Function(FileSystemBackend) seed,
    ) async {
      await seed(backend);
      known = await _walk(backend);
      open = {};
      backend.capabilities.storedBytes!.listen((report) {
        switch (report) {
          case StoredBytesChanging():
            expect(open, isNot(contains(report.key)), reason: 'one notice');
            expect(known[report.key] ?? 0, report.before, reason: 'before');
            open[report.key] = report.before;
          case StoredBytesChanged():
            expect(open.remove(report.key), report.before, reason: 'closes');
            if (report.after == 0) {
              known.remove(report.key);
            } else {
              known[report.key] = report.after;
            }
          case StoredBytesUnknown():
            open.removeWhere((key, _) => key.startsWith(report.prefix));
        }
      });
    }

    Future<void> everyPoint(
      String label, {
      required Future<void> Function(FileSystemBackend) seed,
      required Future<void> Function(FileSystemBackend) act,
    }) {
      return forEveryThrowPoint(
        error: failure,
        arrange: (backend) => arrangeWith(backend, seed),
        act: act,
        thrown: isA<Object>(),
        mayComplete: true,
        check: (fresh, left, at) async {
          expect(
            open,
            isEmpty,
            reason: '$label: failure at mutation $at left a notice open',
          );
          expect(
            known,
            await _walk(fresh),
            reason: '$label: failure at mutation $at',
          );
        },
      );
    }

    Future<void> nothing(FileSystemBackend backend) async {}

    test('a first write', () {
      return everyPoint(
        'first write',
        seed: nothing,
        act: (backend) => backend.write(
          'dir/a',
          _bytes(90),
          const WriteOptions(metadata: {'k': 'v'}),
        ),
      );
    });

    test('an overwrite', () {
      return everyPoint(
        'overwrite',
        seed: (backend) => backend.write('dir/a', _bytes(20)),
        act: (backend) => backend.write(
          'dir/a',
          _bytes(90),
          const WriteOptions(contentType: 'text/plain'),
        ),
      );
    });

    test('a delete', () {
      return everyPoint(
        'delete',
        seed: (backend) => backend.write(
          'dir/a',
          _bytes(20),
          const WriteOptions(metadata: {'k': 'v'}),
        ),
        act: (backend) => backend.delete('dir/a'),
      );
    });

    test('a move', () {
      return everyPoint(
        'move',
        seed: (backend) async {
          await backend.write(
            'dir/a',
            _bytes(20),
            const WriteOptions(metadata: {'k': 'v'}),
          );
          await backend.write('other/b', _bytes(55));
        },
        act: (backend) => backend.move('dir/a', 'other/b'),
      );
    });
  });
}
