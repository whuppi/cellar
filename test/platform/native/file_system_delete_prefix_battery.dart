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
import 'package:cellar/src/contract/volume.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/kill_points.dart';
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

const _trash = '/store/.cellar/trash';

const _folderKeys = ['dir/k1', 'dir/k2', 'dir/k3'];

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
  const cases = <String, (String, List<String>)>{
    'a prefix that ends with a slash': ('dir/', ['dir/k1', 'dir/k2', 'dir/k3']),
    'a bare prefix that names the keys': (
      'dir/k',
      ['dir/k1', 'dir/k2', 'dir/k3'],
    ),
    'a bare prefix at the root': ('k', ['k1', 'k2', 'k3']),
    'the empty prefix': ('', ['k1', 'k2', 'k3', 'dir/k1', 'dir/k2']),
  };
  for (final MapEntry(key: name, value: (prefix, keys)) in cases.entries) {
    test(name, () async {
      await forEveryCrashState(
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
            expect(returned, isFalse, reason: '$key is back after the call');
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
    });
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
            // The folder is flushed in full, but only `strict` promises that a
            // returned delete stays deleted.
            expect(
              await _wholeKeys(fresh),
              returned && level == Durability.strict
                  ? isEmpty
                  : anyOf(isEmpty, unorderedEquals(_folderKeys)),
            );
          },
        );
      });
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
      // of the six files, where the rename path makes one for the folder.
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
          await fresh.sweep();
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
