/// A callback that only hears cannot fail the filesystem's work: each call
/// that tells one is run twice on equal disks, once with a callback that
/// listens and once with one that throws, and both leave the same store.
library;

import 'dart:convert';
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/format/file_system_names_rung.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart'
    show mayChangeForTesting;
import 'package:test/test.dart';

import '../../harness/heard_by_zone.dart';
import '../../harness/volatile_file_system.dart';

const _root = '/store';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// Every file under the store with its bytes, a sidecar's random rev left out.
Future<Map<String, String>> _contents(VolatileFileSystem disk) async =>
    {
      if (await disk.folderExists(_root))
        await for (final entry in disk.listFolder(_root, recursive: true))
          if (entry.isFile)
            entry.path: base64Encode(await disk.readFile(entry.path)),
    }.map(
      (path, body) => MapEntry(
        path,
        path.endsWith('.meta.json')
            ? utf8
                  .decode(base64Decode(body))
                  .replaceAll(RegExp('"rev":"[^"]*"'), '"rev":""')
            : body,
      ),
    );

/// Writes a 1.0.0 store of three plain names onto [disk].
Future<void> _writePlainNames(VolatileFileSystem disk) async {
  await disk.createFolder('$_root/Photos');
  await disk.writeFile('$_root/aA', _bytes('one'));
  await disk.writeFile('$_root/Photos/B', _bytes('two'));
  await disk.writeFile('$_root/v.txt', _bytes('three'));
  disk.settle();
}

/// Runs [work] on two equal disks that [prepare] made, once told and once with
/// a callback that throws; [work] gives the callback to what it calls. The
/// notices heard, the errors the zone got and both stores must agree.
Future<List<String>> _bothWays({
  required Future<void> Function(VolatileFileSystem disk) prepare,
  required Future<void> Function(
    VolatileFileSystem disk,
    void Function(StorageNotice notice) onNotice,
  )
  work,
}) async {
  final told = <String>[];
  final clean = VolatileFileSystem();
  await prepare(clean);
  await work(clean, (notice) => told.add(notice.message));

  final failing = VolatileFileSystem();
  await prepare(failing);
  final heard = await heardByZone(
    () => work(failing, (notice) => throw StateError(notice.message)),
  );

  expect(
    [for (final error in heard) (error as StateError).message],
    told,
    reason: 'each throw reaches the zone once',
  );
  expect(await _contents(failing), await _contents(clean));
  return told;
}

FileSystemBackend _backend(
  VolatileFileSystem disk,
  void Function(StorageNotice notice) onNotice, {
  bool excludeFromBackup = false,
}) {
  var temps = 0;
  return fileSystemBackendWithSeams(
    _root,
    os: disk,
    excludeFromBackup: excludeFromBackup,
    ownerId: '0123456789abcdef',
    tempName: () => (temps++).toRadixString(16).padLeft(16, '0'),
    onNotice: onNotice,
  );
}

void registerFileSystemHearingCallbackTests() {
  group('an onNotice that throws fails no work of the filesystem', () {
    test(
      'a backup exclusion the system cannot make: the write lands',
      () async {
        final told = await _bothWays(
          prepare: (disk) async {},
          work: (disk, onNotice) async {
            final backend = _backend(disk, onNotice, excludeFromBackup: true);
            await backend.write('k', _bytes('body'));
            expect(await backend.read('k'), _bytes('body'));
            await backend.dispose();
          },
        );
        expect(told, [contains('out of its backup')]);
      },
    );

    test('a backup exclusion that cannot be taken off: the open and the read '
        'go on', () async {
      final told = await _bothWays(
        prepare: (disk) async {
          await disk.createFolder(_root);
          await disk.writeFile('$_root/k', _bytes('body'));
          disk.backupRemovalFailure = const FileSystemException('refused');
        },
        work: (disk, onNotice) async {
          final backend = _backend(disk, onNotice);
          expect(await backend.read('k'), _bytes('body'));
          await backend.dispose();
        },
      );
      expect(told, [contains('could not return the bucket')]);
    });

    test('the rename of plain names: every name is renamed and the mark is '
        'written', () async {
      final told = await _bothWays(
        prepare: _writePlainNames,
        work: (disk, onNotice) async {
          final backend = _backend(disk, onNotice);
          expect(await backend.read('aA'), _bytes('one'));
          expect(await backend.read('Photos/B'), _bytes('two'));
          await backend.dispose();
          expect(await disk.fileExists('$_root/aA'), isFalse);
          expect(await disk.fileExists('$_root/.cellar/format'), isTrue);
        },
      );
      expect(told, [
        contains('renaming'),
        matches(RegExp(r'renamed \d+ names')),
      ]);
    });

    test('the progress of a long rename: it runs to its end', () async {
      final told = await _bothWays(
        prepare: _writePlainNames,
        work: (disk, onNotice) async {
          final os = SpecCheckedFileSystemOs(disk, base: _root);
          await FileSystemNamesRung(
            os: os,
            folder: _root,
            durability: Durability.relaxed,
            onNotice: onNotice,
            noticeEvery: 1,
          ).renameAll(mayChangeForTesting(os));
          expect(await disk.fileExists('$_root/aA'), isFalse);
        },
      );
      expect(told.where((m) => m.contains('so far')), isNotEmpty);
    });

    test('names that cannot be renamed: the open goes on and they are '
        'read', () async {
      final told = await _bothWays(
        prepare: (disk) async {
          await _writePlainNames(disk);
          disk.refuseRename(
            '$_root/aA',
            const FileSystemException('Permission denied', '$_root/aA'),
          );
        },
        work: (disk, onNotice) async {
          final backend = _backend(disk, onNotice);
          expect(await backend.read('aA'), _bytes('one'));
          await backend.dispose();
        },
      );
      expect(told, contains(contains('names stay')));
    });

    test('a format mark that cannot be written: the open goes on', () async {
      final told = await _bothWays(
        prepare: (disk) async {
          await _writePlainNames(disk);
          disk.beforeRename = (from) async {
            if (from.contains('/.cellar/format.')) {
              throw FileSystemException('refused', from);
            }
          };
        },
        work: (disk, onNotice) async {
          final backend = _backend(disk, onNotice);
          expect(await backend.read('aA'), _bytes('one'));
          await backend.dispose();
        },
      );
      expect(told, contains(contains('could not write the format mark')));
    });

    test('a filesystem with no file locks: the write lands', () async {
      final told = await _bothWays(
        prepare: (disk) async => disk.lockSupported = false,
        work: (disk, onNotice) async {
          final backend = _backend(disk, onNotice);
          await backend.write('k', _bytes('body'));
          expect(await backend.read('k'), _bytes('body'));
          await backend.dispose();
        },
      );
      expect(told, [contains('no file locks')]);
    });

    test('a filesystem with no links: the handle is handed out', () async {
      final told = await _bothWays(
        prepare: (disk) async => disk.refuseHardLinks = true,
        work: (disk, onNotice) async {
          final backend = _backend(disk, onNotice);
          await backend.write('k', _bytes('body'));
          final handle = await backend.capabilities.materializer!.materialize(
            'k',
          );
          expect(handle.isSnapshot, isFalse);
          await handle.dispose();
          await backend.dispose();
        },
      );
      expect(told, [contains('no hard links')]);
    });
  });

  test('an onProgress that throws does not fail a filesystem write: each throw '
      'reaches the zone once and the object is whole', () async {
    final disk = VolatileFileSystem();
    final backend = fileSystemBackendWithSeams(_root, os: disk);
    addTearDown(backend.dispose);
    final heard = await heardByZone(
      () => backend.writeStream(
        'k',
        Stream.fromIterable([_bytes('one'), _bytes('two')]),
        WriteOptions(onProgress: (written, total) => throw StateError('no')),
      ),
    );
    expect(heard, hasLength(2));
    expect(await backend.read('k'), _bytes('onetwo'));
  });

  test('a source stream that ends with an error stops a filesystem write: the '
      'write ends with that error and nothing is stored', () async {
    final disk = VolatileFileSystem();
    final backend = fileSystemBackendWithSeams(_root, os: disk);
    addTearDown(backend.dispose);
    await backend.write('old', _bytes('kept'));
    final before = await _contents(disk);
    final cancelled = StateError('cancelled');
    Stream<List<int>> source() async* {
      yield _bytes('one');
      throw cancelled;
    }

    for (final key in ['old', 'new']) {
      await expectLater(
        backend.writeStream(key, source()),
        throwsA(same(cancelled)),
      );
    }
    expect(await backend.read('old'), _bytes('kept'));
    expect(await backend.exists('new'), isFalse);
    expect(await _contents(disk), before);
  });
}
