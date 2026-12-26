/// `deletePrefix` never leaves a body listed without the metadata it had.
///
/// Checked over every disk state a power cut can leave
/// (`forEveryCrashState`), with three objects that have metadata under the
/// prefix: each key is absent, or listed with the content type and metadata
/// it was written with. After the call returned every key under the prefix
/// is absent, and keys outside it are untouched.
library;

import 'dart:io' show FileSystemException, OSError;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/volume.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/kill_points.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

const _options = WriteOptions(contentType: 'image/png', metadata: {'a': 'b'});

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

/// The call takes every stripe, and a used store has every stripe lock file on
/// disk, so the call creates none: the lock files are durable before the crash
/// states are taken.
Future<void> _makeStripeLocks(VolatileFileSystem disk) async {
  for (var stripe = 0; stripe <= 16; stripe++) {
    final lock = await disk.lockFile(
      '/store/.cellar/locks/${stripe.toRadixString(16)}',
    );
    await lock.release();
  }
}

/// A disk on which one file is open as Windows holds it: its folder cannot be
/// renamed, and the file itself cannot be deleted until [open] is null.
final class _OpenFileDisk extends VolatileFileSystem {
  String? open = '/store/dir/k2';

  void _refuse(String path) => throw FileSystemException(
    'in use',
    path,
    const OSError('The file is in use by another process', 32),
  );

  @override
  Future<void> deleteFile(String path) async {
    if (path == open) _refuse(path);
    await super.deleteFile(path);
  }

  @override
  Future<void> renameFolder(String fromPath, String toPath) async {
    if (open?.startsWith('$fromPath/') ?? false) _refuse(fromPath);
    await super.renameFolder(fromPath, toPath);
  }

  @override
  Future<void> deleteFolder(String path, {required bool recursive}) async {
    if (open?.startsWith('$path/') ?? false) _refuse(path);
    await super.deleteFolder(path, recursive: recursive);
  }
}

/// A volume whose full flush the system does not support, as `man 2 fcntl` says
/// of every filesystem but HFS, FAT, UDF and APFS.
final class _NoFullFlush extends VolatileFileSystem {
  @override
  bool isFlushRefusal(FileSystemException error) =>
      error.osError?.errorCode == 45;

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) {
    if (level == Durability.strict) {
      throw FileSystemException(
        'fcntl(F_FULLFSYNC) failed',
        [...files, ...folders].first,
        const OSError('Operation not supported', 45),
      );
    }
    return super.flush(files: files, folders: folders, level: level);
  }
}

const _trash = '/store/.cellar/trash';

const _folderKeys = ['dir/k1', 'dir/k2'];

Future<void> _writeFolder(FileSystemBackend backend) async {
  for (final key in _folderKeys) {
    await backend.write(key, _bytes('body of $key'), _options);
  }
}

/// Every key [backend] lists has the content type, metadata and body it was
/// written with. Answers the keys.
Future<List<String>> _wholeKeys(FileSystemBackend backend) async {
  final keys = <String>[];
  for (final info in await listAll(backend, 'dir/')) {
    keys.add(info.key);
    expect(info.contentType, 'image/png', reason: info.key);
    expect(info.metadata, {'a': 'b'}, reason: info.key);
    expect(await backend.read(info.key), _bytes('body of ${info.key}'));
  }
  return keys;
}

void registerFileSystemDeletePrefixTests() {
  _registerWholeFolder();
  _registerRefusedPartWay();
  const cases = <String, (String, List<String>)>{
    'a prefix that ends with a slash': ('dir/', ['dir/k1', 'dir/k2', 'dir/k3']),
    'a bare prefix that names the keys': (
      'dir/k',
      ['dir/k1', 'dir/k2', 'dir/k3'],
    ),
    'a bare prefix at the root': ('k', ['k1', 'k2', 'k3']),
    'the empty prefix': ('', ['k1', 'k2', 'k3', 'dir/k1', 'dir/k2']),
  };
  // Null is the durable disk; at `relaxed` the flush is a barrier, and a
  // returned delete may come back, whole.
  for (final level in [null, Durability.relaxed]) {
    for (final MapEntry(key: name, value: (prefix, keys)) in cases.entries) {
      // The empty prefix takes every folder, so it has the most states.
      final parts = prefix.isEmpty ? 4 : 1;
      for (var part = 0; part < parts; part++) {
        test('$name${level == null ? '' : ', on a barrier disk'}'
            '${parts == 1 ? '' : ', part ${part + 1} of $parts'}', () async {
          await forEveryCrashState(
            level: level,
            slice: (part, parts),
            arrange: (b) async {
              for (final key in keys) {
                await b.write(key, _bytes('body of $key'), _options);
              }
              await b.write('other/z', _bytes('kept'), _options);
            },
            arrangeOnDisk: _makeStripeLocks,
            act: (b) => b.deletePrefix(prefix),
            check: (fresh, returned) async {
              final listed = await fresh.list('');
              if (prefix.isEmpty || prefix.endsWith('/')) {
                // A whole folder goes in one rename.
                final inFolder = [
                  for (final key in keys)
                    if (key.startsWith('dir/')) key,
                ];
                expect(
                  [
                    for (final info in listed)
                      if (info.key.startsWith('dir/')) info.key,
                  ],
                  anyOf(isEmpty, unorderedEquals(inFolder)),
                  reason: 'a part of the folder is gone',
                );
              }
              for (final key in keys) {
                final found = [
                  for (final info in listed)
                    if (info.key == key) info,
                ];
                if (found.isEmpty) continue;
                if (level != Durability.relaxed) {
                  expect(
                    returned,
                    isFalse,
                    reason: '$key is back after the call',
                  );
                }
                expect(
                  found.single.contentType,
                  'image/png',
                  reason: '$key is listed without the content type it had',
                );
                expect(found.single.metadata, {
                  'a': 'b',
                }, reason: '$key is listed without the metadata it had');
              }
              if (prefix.isEmpty) return;
              final kept = (await fresh.head('other/z'))!;
              expect(kept.metadata, {'a': 'b'});
            },
          );
        }, timeout: level == null ? null : t(20));
      }
    }
  }
}

/// A prefix that is one whole folder: the folder is renamed into the trash.
void _registerWholeFolder() {
  group('a whole folder', () {
    for (final level in [Durability.strict, Durability.relaxed]) {
      test('goes as one, ${level.name}', () async {
        await forEveryCrashState(
          level: level,
          arrange: _writeFolder,
          arrangeOnDisk: _makeStripeLocks,
          act: (b) => b.deletePrefix('dir/'),
          check: (fresh, returned) async {
            // Only `strict` promises that a returned delete stays done.
            expect(
              await _wholeKeys(fresh),
              returned && level == Durability.strict
                  ? isEmpty
                  : anyOf(isEmpty, unorderedEquals(_folderKeys)),
            );
          },
        );
      }, timeout: t(10));
    }

    test('goes file by file, bodies first, where its rename is refused as '
        'Windows refuses it while a file in it is open', () async {
      var refused = 0;
      await forEveryCrashState(
        arrange: _writeFolder,
        arrangeOnDisk: (disk) async {
          await _makeStripeLocks(disk);
          disk.refuseRename(
            '/store/dir',
            const FileSystemException(
              'Rename failed',
              '/store/dir',
              OSError('The file is in use by another process', 32),
            ),
          );
          refused++;
        },
        act: (b) => b.deletePrefix('dir/'),
        check: (fresh, returned) async {
          final keys = await _wholeKeys(fresh);
          if (returned) expect(keys, isEmpty);
        },
      );
      // One disk per kill point: the per-file path makes a mutation for each
      // of the four files, where the rename path makes one for the folder.
      expect(refused, greaterThan(_folderKeys.length * 2));
    });

    test('leaves the trash to the next open when a cut stops the delete '
        'after the rename', () async {
      Future<(VolatileFileSystem, FileSystemBackend)> open() async {
        final disk = VolatileFileSystem();
        final backend = fileSystemBackendWithSeams('/store', os: disk);
        await _writeFolder(backend);
        await _makeStripeLocks(disk);
        disk.settle();
        return (disk, backend);
      }

      final (probe, probed) = await open();
      final before = probe.mutations;
      await probed.deletePrefix('dir/');
      final points = probe.mutations - before;
      var found = 0;
      for (var kill = 1; kill <= points; kill++) {
        final (disk, backend) = await open();
        disk.failAt(kill);
        await expectLater(
          backend.deletePrefix('dir/'),
          throwsA(isA<SimulatedCrash>()),
        );
        for (final state in disk.crashStates()) {
          if (await state.listFolder(_trash, recursive: false).isEmpty) {
            continue;
          }
          found++;
          final fresh = fileSystemBackendWithSeams('/store', os: state);
          expect(await listAll(fresh, 'dir/'), isEmpty);
          await fresh.capabilities.leftovers!.sweep();
          expect(
            await state.listFolder(_trash, recursive: false).toList(),
            isEmpty,
          );
          await fresh.dispose();
        }
      }
      expect(
        found,
        greaterThan(0),
        reason: 'no cut left anything in the trash',
      );
    });

    for (final level in Durability.values) {
      // Every crash state of two folders with an object each; three folders
      // with two objects each are over the cap, so each unit is cut alone.
      for (final (prefix, folders, names) in [
        ('p', ['p1/', 'p2/'], ['a']),
        ('', ['p1/', 'p2/'], ['a']),
        ('p', ['p1/', 'p2/', 'p3/'], ['a', 'b']),
      ]) {
        test('each of ${folders.length} folders goes as one under the prefix '
            '"$prefix", ${level.name}', () async {
          final keys = [
            for (final folder in folders)
              for (final name in names) '$folder$name',
          ];
          await forEveryCrashState(
            level: level,
            arrange: (b) async {
              for (final key in keys) {
                await b.write(key, _bytes('body of $key'), _options);
              }
            },
            arrangeOnDisk: _makeStripeLocks,
            oneOff: folders.length > 2,
            act: (b) => b.deletePrefix(prefix),
            check: (fresh, returned) async {
              final listed = await listAll(fresh, '');
              for (final info in listed) {
                expect(info.contentType, 'image/png', reason: info.key);
                expect(info.metadata, {'a': 'b'}, reason: info.key);
              }
              for (final folder in folders) {
                expect([
                  for (final info in listed)
                    if (info.key.startsWith(folder)) info.key,
                ], anyOf(isEmpty, [for (final name in names) '$folder$name']));
              }
              // Only `strict` promises that a returned delete stays done.
              if (returned && level == Durability.strict) {
                expect(listed, isEmpty);
              }
            },
          );
        }, timeout: t(20));
      }

      test('stays whole or gone when the next instance sweeps the trash of a '
          'killed delete and the power is cut, ${level.name}', () async {
        Future<VolatileFileSystem> killedAt(int kill) async {
          final disk = VolatileFileSystem(
            flushModel: level == Durability.strict
                ? FlushModel.durable
                : FlushModel.barrier,
          );
          final backend = fileSystemBackendWithSeams(
            '/store',
            os: disk,
            durability: level,
          );
          await _writeFolder(backend);
          await _makeStripeLocks(disk);
          disk
            ..settle()
            ..failAt(kill);
          await expectLater(
            backend.deletePrefix('dir/'),
            throwsA(isA<SimulatedCrash>()),
          );
          return disk.killed();
        }

        Future<void> sweep(VolatileFileSystem disk) async {
          final next = fileSystemBackendWithSeams(
            '/store',
            os: disk,
            durability: level,
          );
          await listAll(next, '');
          await next.capabilities.leftovers!.sweep();
        }

        Future<void> check(VolatileFileSystem disk) async {
          for (final state in disk.oneOffStates()) {
            final fresh = fileSystemBackendWithSeams('/store', os: state);
            expect(
              await _wholeKeys(fresh),
              anyOf(isEmpty, unorderedEquals(_folderKeys)),
            );
            await fresh.dispose();
          }
        }

        // The kill that leaves the rename done and not flushed.
        var kill = 1;
        while (await (await killedAt(kill)).folderExists('/store/dir')) {
          kill++;
        }
        final probe = await killedAt(kill);
        final before = probe.mutations;
        await sweep(probe);
        await check(probe);
        final points = probe.mutations - before;
        expect(points, greaterThan(0));
        for (var cut = 1; cut <= points; cut++) {
          final disk = await killedAt(kill);
          disk.failAt(cut);
          try {
            await sweep(disk);
          } on SimulatedCrash catch (_) {
            // A sweep the open runs swallows it; the disk is what is judged.
          }
          await check(disk);
        }
      });
    }

    for (final level in Durability.values) {
      test('on a volume with no full flush, ${level.name}', () async {
        final disk = _NoFullFlush();
        final backend = fileSystemBackendWithSeams('/store', os: disk);
        await _writeFolder(backend);
        await backend.dispose();
        final deleting = fileSystemBackendWithSeams(
          '/store',
          os: disk,
          durability: level,
        );
        final delete = deleting.deletePrefix('dir/');
        if (level == Durability.strict) {
          // As every write of a strict bucket does there.
          await expectLater(delete, throwsA(isA<WriteError>()));
          return;
        }
        await delete;
        expect(await disk.listFolder(_trash, recursive: false).isEmpty, isTrue);
        // A trash another delete left does not stop the next open.
        await disk.createFolder('$_trash/0123456789abcdef');
        final next = fileSystemBackendWithSeams('/store', os: disk);
        addTearDown(next.dispose);
        expect(await listAll(next, ''), isEmpty);
        await next.capabilities.leftovers!.sweep();
        expect(await disk.listFolder(_trash, recursive: false).isEmpty, isTrue);
      });
    }

    test('flushes the folder that held it, not the folder itself', () async {
      final disk = VolatileFileSystem();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      addTearDown(backend.dispose);
      await backend.write('a/b/k', _bytes('body'), _options);
      final flushed = <String>[];
      disk.beforeFlush = (path) async => flushed.add(path);
      await backend.deletePrefix('a/b/');
      expect(flushed, containsAll(['/store/a', _trash]));
      expect(flushed, isNot(contains(startsWith('/store/a/b'))));
    });

    test('takes no volume: one under the same key stays, with its bytes, '
        'through a prefix delete and through the empty prefix', () async {
      final disk = VolatileFileSystem();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      addTearDown(backend.dispose);
      await _writeFolder(backend);
      final volume = await backend.capabilities.volumes!.create('dir/v');
      final file = '${(volume as VolumeDirectory).path}/data';
      await disk.writeFile(file, _bytes('engine'));
      for (final prefix in ['dir/', '']) {
        await backend.deletePrefix(prefix);
        expect(await backend.capabilities.volumes!.keys(''), ['dir/v']);
        expect(await disk.readFile(file), _bytes('engine'));
      }
    });
  });
}

/// A prefix delete that a file refuses part way: the bodies before it are gone
/// and their metadata files are left, since those go last.
void _registerRefusedPartWay() {
  group('a prefix delete refused part way', () {
    const sidecar = '/store/dir/k1.meta.json';

    Future<(_OpenFileDisk, FileSystemBackend)> refused() async {
      final disk = _OpenFileDisk();
      final backend = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        durability: Durability.strict,
      );
      await _writeFolder(backend);
      await _makeStripeLocks(disk);
      disk.settle();
      await expectLater(
        backend.deletePrefix('dir/'),
        throwsA(isA<WriteError>()),
      );
      expect(await disk.fileExists('/store/dir/k1'), isFalse);
      expect(await disk.fileExists(sidecar), isTrue);
      return (disk, backend);
    }

    test(
      'the key of a metadata file left alone is absent on every path',
      () async {
        final (_, backend) = await refused();
        addTearDown(backend.dispose);
        expect(await backend.head('dir/k1'), isNull);
        expect(await backend.exists('dir/k1'), isFalse);
        await expectLater(
          backend.read('dir/k1'),
          throwsA(isA<ObjectNotFoundError>()),
        );
        for (final prefix in ['', 'dir/', 'dir/k', 'dir/k1']) {
          final left = prefix == 'dir/k1' ? isEmpty : ['dir/k2'];
          expect([
            for (final info in await backend.list(prefix)) info.key,
          ], left);
          for (final withInfo in [true, false]) {
            final page = await backend.listPage(
              prefix,
              limit: 10,
              withInfo: withInfo,
            );
            expect([for (final entry in page.entries) entry.key], left);
            expect([
              await for (final entry in backend.walk(
                prefix,
                withInfo: withInfo,
              ))
                entry.key,
            ], left);
          }
        }
      },
    );

    final writes = <String, Future<void> Function(FileSystemBackend)>{
      'write': (b) => b.write('dir/k1', _bytes('new')),
      'write with ifAbsent': (b) =>
          b.write('dir/k1', _bytes('new'), const WriteOptions(ifAbsent: true)),
      'writeStream': (b) =>
          b.writeStream('dir/k1', Stream.value(_bytes('new'))),
      'copy': (b) => b.copy('plain', 'dir/k1'),
      'move': (b) => b.capabilities.mover!.move('plain', 'dir/k1'),
    };
    for (final MapEntry(key: name, value: write) in writes.entries) {
      test('a $name with no metadata never takes the old metadata, at every '
          'power cut', () async {
        Future<(_OpenFileDisk, FileSystemBackend)> arrange() async {
          final (disk, backend) = await refused();
          await backend.write('plain', _bytes('new'));
          disk.settle();
          return (disk, backend);
        }

        Future<void> check(
          VolatileFileSystem state, {
          required bool returned,
        }) async {
          final fresh = fileSystemBackendWithSeams('/store', os: state);
          final info = await fresh.head('dir/k1');
          if (returned) expect(info, isNotNull);
          if (info != null) {
            expect(info.contentType, isNull);
            expect(info.metadata, isEmpty);
            expect(await fresh.read('dir/k1'), _bytes('new'));
          }
          await fresh.dispose();
        }

        final (probe, probed) = await arrange();
        final before = probe.mutations;
        await write(probed);
        final points = probe.mutations - before;
        final now = (await probed.head('dir/k1'))!;
        expect(now.contentType, isNull);
        expect(now.metadata, isEmpty);
        for (final state in probe.oneOffStates()) {
          await check(state, returned: true);
        }
        for (var kill = 1; kill <= points; kill++) {
          final (disk, backend) = await arrange();
          disk.failAt(kill);
          await expectLater(write(backend), throwsA(isA<SimulatedCrash>()));
          for (final state in disk.oneOffStates()) {
            await check(state, returned: false);
          }
        }
      });
    }

    test(
      'a power cut right after it leaves each object whole or gone',
      () async {
        final (disk, _) = await refused();
        var states = 0;
        for (final state in disk.crashStates()) {
          states++;
          final fresh = fileSystemBackendWithSeams('/store', os: state);
          await _wholeKeys(fresh);
          await fresh.dispose();
        }
        expect(states, greaterThan(1), reason: 'the removal is still pending');
      },
    );

    for (final (name, remove)
        in <(String, Future<void> Function(FileSystemBackend))>[
          ('a sweep', (b) => b.capabilities.leftovers!.sweep()),
          ('a delete of the key', (b) => b.delete('dir/k1')),
        ]) {
      test('$name of the same instance removes the metadata file', () async {
        final (disk, backend) = await refused();
        addTearDown(backend.dispose);
        await remove(backend);
        expect(await disk.fileExists(sidecar), isFalse);
        expect((await backend.head('dir/k2'))!.metadata, {'a': 'b'});
      });
    }

    test('the next open removes every one, however many there are', () async {
      final disk = _OpenFileDisk()..open = '/store/dir/z';
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      for (var i = 0; i < 100; i++) {
        await backend.write('dir/k$i', _bytes('$i'), _options);
      }
      await backend.write('dir/z', _bytes('open'), _options);
      await expectLater(
        backend.deletePrefix('dir/'),
        throwsA(isA<WriteError>()),
      );
      await backend.dispose();
      Future<List<String>> files() async => [
        await for (final entry in disk.listFolder(
          '/store/dir',
          recursive: true,
        ))
          if (entry.isFile) entry.path,
      ];
      expect(await files(), hasLength(102));
      final next = fileSystemBackendWithSeams('/store', os: disk);
      addTearDown(next.dispose);
      await next.exists('other');
      expect(
        await files(),
        unorderedEquals(['/store/dir/z', '/store/dir/z.meta.json']),
      );
      expect((await next.head('dir/z'))!.metadata, {'a': 'b'});
    });
  });
}
