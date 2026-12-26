/// The bulk operations of `Cellar` carry volumes with their objects, and a
/// volume that refuses does not stop the rest: everything else is done, and
/// one `VolumeInUseError` names those that stayed.
library;

import 'dart:io' show FileSystemException, OSError;
import 'dart:typed_data';

import 'package:cellar/backend.dart' show StorageBackend;
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

/// A disk whose rename of a volume's folder fails, as a Windows rename of a
/// folder with an open file does, for the keys in [refused].
final class _RefusingDisk extends VolatileFileSystem {
  /// Parts of a path, such as `/volumes/p/b/`: a rename from a path that has
  /// one fails.
  final Set<String> refused = {};

  @override
  Future<void> renameFolder(String fromPath, String toPath) async {
    if (refused.any(fromPath.contains)) {
      throw FileSystemException(
        'in use',
        fromPath,
        const OSError('in use', 32),
      );
    }
    await super.renameFolder(fromPath, toPath);
  }
}

Uint8List _bytes(int n) => Uint8List.fromList(List.filled(n, 5));

const _volumeKeys = ['p/a', 'p/b', 'p/c', 'q/v'];

void registerFileSystemVolumeBulkTests() {
  group('bulk operations over volumes', () {
    late _RefusingDisk disk;
    late Map<String, StorageBackend> backends;

    setUp(() {
      disk = _RefusingDisk();
      backends = {
        'one': fileSystemBackendWithSeams('/one', os: disk),
        'two': fileSystemBackendWithSeams('/two', os: disk),
      };
    });

    Future<Cellar> open({
      String? keyPrefix,
      Map<String, Lifecycle>? lifecycles,
      bool fill = true,
    }) async {
      final cellar = Cellar.withBackends(
        backends,
        defaultBucket: 'one',
        keyPrefix: keyPrefix,
        lifecycles: lifecycles,
      );
      await cellar.open();
      addTearDown(cellar.dispose);
      if (!fill) return cellar;
      await cellar.write('p/o1', _bytes(4));
      await cellar.write('q/o2', _bytes(4));
      for (final key in _volumeKeys) {
        final volume = await cellar.volumes.create(key) as VolumeDirectory;
        await disk.writeFile('${volume.path}/f', _bytes(3));
      }
      return cellar;
    }

    Future<VolumeInUseError> refusal(Future<void> call) async {
      try {
        await call;
      } on VolumeInUseError catch (error) {
        return error;
      }
      fail('no VolumeInUseError');
    }

    for (final prefix in [null, 'user']) {
      group('with ${prefix == null ? 'no key prefix' : 'a key prefix'}', () {
        final scoped = prefix == null ? '' : '$prefix/';

        test('deletePrefix deletes the objects under the prefix and leaves '
            'the volumes alone', () async {
          final cellar = await open(keyPrefix: prefix);

          await cellar.deletePrefix('p/');

          expect(await cellar.listKeys(''), ['q/o2']);
          expect(await cellar.volumes.listKeys(''), _volumeKeys);
        });

        test('deletePrefix(\'\') deletes every object and leaves every volume '
            'alone', () async {
          final cellar = await open(keyPrefix: prefix);

          await cellar.deletePrefix('');

          expect(await cellar.listKeys(''), isEmpty);
          expect(await cellar.volumes.listKeys(''), _volumeKeys);
          final volume = await cellar.volumes.create('p/a') as VolumeDirectory;
          expect(await disk.readFile('${volume.path}/f'), _bytes(3));
        });

        test(
          'clearBucket removes every volume of the bucket, and names the one '
          'that refused',
          () async {
            final cellar = await open(keyPrefix: prefix);
            disk.refused.add('/volumes/${scoped}p/b/');

            final error = await refusal(cellar.clearBucket('one'));

            expect(error.keys, ['${scoped}p/b']);
            expect(await cellar.listKeys(''), isEmpty);
            expect(await cellar.volumes.listKeys(''), ['p/b']);
          },
        );

        if (prefix != null) {
          test('clearOnOpen removes the objects and the volumes under the '
              'prefix, and no other one, nor the reserved space', () async {
            final other = await open(keyPrefix: 'other');
            final whole = await open(fill: false);
            await whole.write('top', _bytes(4));
            await whole.volumes.create('users');
            await disk.writeFile('/one/.cellar/stranger', _bytes(1));
            final first = await open(keyPrefix: prefix);
            await first.dispose();

            final reopened = await open(
              keyPrefix: prefix,
              lifecycles: {'one': const Lifecycle.scratch()},
              fill: false,
            );

            expect(await reopened.listKeys(''), isEmpty);
            expect(await reopened.volumes.listKeys(''), isEmpty);
            expect(await other.listKeys(''), ['p/o1', 'q/o2']);
            expect(await other.volumes.listKeys(''), _volumeKeys);
            expect(await other.read('p/o1'), _bytes(4));
            expect(await whole.read('top'), _bytes(4));
            expect(await whole.volumes.listKeys(''), contains('users'));
            expect(await disk.fileExists('/one/.cellar/stranger'), isTrue);
          });
        }

        test('clearOnOpen removes the volumes of the bucket, and the open '
            'throws one error naming the one that refused', () async {
          final first = await open(keyPrefix: prefix);
          await first.dispose();
          disk.refused.add('/volumes/${scoped}p/b/');

          final reopened = Cellar.withBackends(
            backends,
            defaultBucket: 'one',
            keyPrefix: prefix,
            lifecycles: {'one': const Lifecycle.scratch()},
          );
          final error = await refusal(reopened.open());

          expect(error.keys, ['p/b']);
          expect(await backends['one']!.capabilities.volumes!.keys(''), [
            '${scoped}p/b',
          ]);
          expect(await backends['one']!.list(''), isEmpty);
        });

        test('moveBucket moves the volumes the filter lets through, and names '
            'the one that refused', () async {
          final cellar = await open(keyPrefix: prefix);
          disk.refused.add('/volumes/${scoped}p/b/');
          final seen = <String>[];

          final error = await refusal(
            cellar.moveBucket(
              fromBucket: 'one',
              toBucket: 'two',
              filter: (key) {
                seen.add(key);
                return key.startsWith('p/');
              },
            ),
          );

          expect(error.keys, ['p/b']);
          expect(seen, containsAll(['p/o1', 'q/o2', ..._volumeKeys]));
          expect(await cellar.listKeys('', bucket: 'one'), ['q/o2']);
          expect(await cellar.listKeys('', bucket: 'two'), ['p/o1']);
          expect(await cellar.volumes.listKeys('', bucket: 'one'), [
            'p/b',
            'q/v',
          ]);
          expect(await cellar.volumes.listKeys('', bucket: 'two'), [
            'p/a',
            'p/c',
          ]);
          final moved = await cellar.volumes.create('p/a', bucket: 'two');
          expect(
            await disk.readFile('${(moved as VolumeDirectory).path}/f'),
            _bytes(3),
          );
        });

        test('copyPrefix copies the volumes under the prefix, and '
            'names the one that changed while it was copied', () async {
          final cellar = await open(keyPrefix: prefix);
          final changing =
              await cellar.volumes.create('p/b') as VolumeDirectory;
          disk.onCopyFile = (from, to) async {
            if (from.startsWith(changing.path)) {
              await disk.writeFile(from, _bytes(9));
            }
          };

          final error = await refusal(
            cellar.copyPrefix('p/', 'copy/', bucket: 'one', toBucket: 'two'),
          );

          expect(error.keys, ['p/b']);
          expect(await cellar.listKeys('', bucket: 'two'), ['copy/o1']);
          expect(await cellar.volumes.listKeys('', bucket: 'two'), [
            'copy/a',
            'copy/c',
          ]);
          expect(
            await cellar.volumes.listKeys('', bucket: 'one'),
            _volumeKeys,
            reason: 'the source keeps every volume',
          );
        });
      });
    }
  });
}
