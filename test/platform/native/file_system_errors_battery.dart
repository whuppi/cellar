/// Every failure of the filesystem backend is one of cellar's typed errors:
/// a refused or failed write is a `WriteError` (a `StorageFullError` when the
/// disk is out of room), a failed read is a `ReadError`, and a missing key
/// is a `ObjectNotFoundError`, decided by existence.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/kill_points.dart';
import '../../harness/volatile_file_system.dart';

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

final oldBody = bytes('old body, longer than the new one');
final newBody = bytes('new body');

/// The exception a full disk raises on Linux (`ENOSPC`, 28).
FileSystemException noSpace([String path = '/store']) => FileSystemException(
  'No space left on device',
  path,
  const OSError('No space left on device', 28),
);

/// The exception a user over their disk quota raises on Linux (`EDQUOT`, 122).
FileSystemException overQuota([String path = '/store']) => FileSystemException(
  'Disk quota exceeded',
  path,
  const OSError('Disk quota exceeded', 122),
);

FileSystemException denied([String path = '/store']) => FileSystemException(
  'Permission denied',
  path,
  const OSError('Permission denied', 13),
);

FileSystemException ioError([String path = '/store']) => FileSystemException(
  'flush failed',
  path,
  const OSError('Input/output error', 5),
);

/// What the backend holds, one line per object, with everything a reader can
/// see of it.
Future<List<String>> lines(FileSystemBackend backend) async {
  final out = <String>[];
  for (final info in await backend.list('')) {
    final body = String.fromCharCodes(await backend.read(info.key));
    out.add('${info.key}|$body|${info.contentType}|${info.metadata}');
  }
  out.sort();
  return out;
}

Future<List<String>> leftTemps(VolatileFileSystem disk) async => [
  await for (final entry in disk.listFolder('/', recursive: true))
    if (entry.path.contains(FileSystemBackend.writeTempSuffix)) entry.path,
];

/// One public write path of the backend.
class WritePath {
  const WritePath(
    this.name, {
    required this.arrange,
    required this.act,
    required this.key,
    this.partial = false,
  });

  final String name;
  final Future<void> Function(FileSystemBackend b) arrange;
  final Future<void> Function(FileSystemBackend b) act;

  /// The key the error names.
  final String key;

  /// Whether a failure may leave some of the objects the call would have
  /// removed and not others, each whole.
  final bool partial;
}

const withMeta = WriteOptions(contentType: 'text/plain', metadata: {'a': '1'});

Stream<List<int>> threeChunks() async* {
  yield newBody.sublist(0, 3);
  yield newBody.sublist(3, 6);
  yield newBody.sublist(6);
}

final writePaths = <WritePath>[
  WritePath(
    'write over an older object',
    arrange: (b) => b.write('k', oldBody),
    act: (b) => b.write('k', newBody),
    key: 'k',
  ),
  WritePath(
    'write of a new key with metadata',
    arrange: (b) => b.write('other', oldBody),
    act: (b) => b.write('deep/k', newBody, withMeta),
    key: 'deep/k',
  ),
  WritePath(
    'write that removes a sidecar',
    arrange: (b) => b.write('k', oldBody, withMeta),
    act: (b) => b.write('k', newBody),
    key: 'k',
  ),
  WritePath(
    'writeStream over an older object',
    arrange: (b) => b.write('k', oldBody, withMeta),
    act: (b) => b.writeStream('k', threeChunks(), withMeta),
    key: 'k',
  ),
  WritePath(
    'copy',
    arrange: (b) async {
      await b.write('src', newBody, withMeta);
      await b.write('dst', oldBody);
    },
    act: (b) => b.copy('src', 'dst'),
    key: 'dst',
  ),
  WritePath(
    'replaceMetadata',
    arrange: (b) => b.write('k', oldBody, withMeta),
    act: (b) => b.replaceMetadata('k', metadata: {'a': '2'}),
    key: 'k',
  ),
  WritePath(
    'replaceMetadata that clears the metadata',
    arrange: (b) => b.write('k', oldBody, withMeta),
    act: (b) => b.replaceMetadata('k'),
    key: 'k',
  ),
  WritePath(
    'delete',
    arrange: (b) => b.write('k', oldBody, withMeta),
    act: (b) => b.delete('k'),
    key: 'k',
  ),
  WritePath(
    'deletePrefix of a folder',
    arrange: (b) async {
      await b.write('p/a', oldBody, withMeta);
      await b.write('p/sub/b', oldBody);
      await b.write('keep', oldBody);
    },
    act: (b) => b.deletePrefix('p/'),
    key: 'p/',
    partial: true,
  ),
  WritePath(
    'deletePrefix of a bare prefix',
    arrange: (b) async {
      await b.write('p', oldBody, withMeta);
      await b.write('p2', oldBody);
      await b.write('p_old/x', oldBody);
      await b.write('keep', oldBody);
    },
    act: (b) => b.deletePrefix('p'),
    key: 'p',
    partial: true,
  ),
  WritePath(
    'deletePrefix of everything',
    arrange: (b) async {
      await b.write('a', oldBody, withMeta);
      await b.write('d/b', oldBody);
    },
    act: (b) => b.deletePrefix(''),
    key: '',
    partial: true,
  ),
  WritePath(
    'volume at',
    arrange: (b) => b.write('other', oldBody),
    act: (b) => b.capabilities.volumes!.create('db/deep/a'),
    key: 'db/deep/a',
  ),
  WritePath(
    'volume delete',
    arrange: (b) => b.capabilities.volumes!.create('src'),
    act: (b) => b.capabilities.volumes!.delete('src'),
    key: 'src',
    // The removal of the trash after the rename is left to the sweep at
    // open, and a failure there does not fail the delete.
    partial: true,
  ),
  WritePath(
    'volume copyTo',
    arrange: (b) => b.capabilities.volumes!.create('src'),
    act: (b) =>
        b.capabilities.volumes!.copyTo('src', b.capabilities.volumes!, 'dst'),
    key: 'src',
  ),
  WritePath(
    'volume moveTo',
    arrange: (b) => b.capabilities.volumes!.create('src'),
    act: (b) =>
        b.capabilities.volumes!.moveTo('src', b.capabilities.volumes!, 'dst'),
    key: 'src',
    // The rename is the move: removing the source's empty folders after it
    // may fail, and a failure there does not fail the move.
    partial: true,
  ),
];

void registerFileSystemErrorsTests() {
  group('typed errors of the filesystem backend', () {
    for (final path in writePaths) {
      group('${path.name} when a mutation fails', () {
        Future<void> everyPoint(
          FileSystemException error,
          Matcher thrown,
        ) async {
          final probe = VolatileFileSystem();
          final probed = fileSystemBackendWithSeams('/store', os: probe);
          await path.arrange(probed);
          final before = await lines(probed);
          await path.act(probed);
          final after = await lines(probed);
          await forEveryThrowPoint(
            error: error,
            arrange: path.arrange,
            act: path.act,
            thrown: thrown,
            mayComplete: path.partial,
            check: (fresh, left, at) async {
              final held = await lines(fresh);
              final reason =
                  'failure at mutation $at left ${held.join(' ; ')}, '
                  'not ${before.join(' ; ')} nor ${after.join(' ; ')}';
              if (path.partial) {
                expect(before, containsAll(held), reason: reason);
              } else {
                expect(
                  held.join('\n'),
                  anyOf(before.join('\n'), after.join('\n')),
                  reason: reason,
                );
              }
              expect(await leftTemps(left), isEmpty, reason: 'at $at');
            },
          );
        }

        test('a full disk is a StorageFullError naming the key', () {
          return everyPoint(
            noSpace(),
            isA<StorageFullError>().having((e) => e.key, 'key', path.key),
          );
        });

        test('a quota error is a StorageFullError', () {
          return everyPoint(
            overQuota(),
            isA<StorageFullError>().having((e) => e.key, 'key', path.key),
          );
        });

        test('another failure is a WriteError that is not a full disk', () {
          return everyPoint(
            denied(),
            allOf(
              isA<WriteError>().having((e) => e.key, 'key', path.key),
              isNot(isA<StorageFullError>()),
              isA<WriteError>().having(
                (e) => e.cause,
                'cause',
                isA<FileSystemException>(),
              ),
            ),
          );
        });
      });
    }

    group('a failed flush', () {
      for (final path in writePaths.where(
        (p) => const ['write over an older object', 'delete'].contains(p.name),
      )) {
        test(
          'fails ${path.name} with a WriteError, which is not retried',
          () async {
            final disk = _FailingFlush(ioError());
            final backend = fileSystemBackendWithSeams('/store', os: disk);
            await path.arrange(backend);
            disk.failing = true;
            await expectLater(
              path.act(backend),
              throwsA(
                allOf(
                  isA<WriteError>().having((e) => e.key, 'key', path.key),
                  isNot(isA<StorageFullError>()),
                ),
              ),
            );
            expect(disk.flushCalls, 1);
          },
        );
      }

      test('a flush that runs out of room is a StorageFullError', () async {
        final disk = _FailingFlush(noSpace());
        final backend = fileSystemBackendWithSeams('/store', os: disk);
        disk.failing = true;
        await expectLater(
          backend.write('k', newBody),
          throwsA(isA<StorageFullError>().having((e) => e.key, 'key', 'k')),
        );
      });
    });

    test('the leftover sweep fails with a WriteError', () async {
      // The temp is a day older than the disk's clock: a leftover of a crash.
      final now = DateTime.utc(2026, 12, 16);
      final disk = VolatileFileSystem(now: () => now);
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      await backend.write('k', oldBody);
      const leftover = '/store/k.cellar_write.0000000000000000';
      await disk.writeFile(leftover, oldBody);
      await disk.setModified(leftover, DateTime.utc(2000));
      final before = disk.mutations;
      await backend.capabilities.leftovers!.sweep();
      final points = disk.mutations - before;
      expect(points, greaterThan(0));
      for (var n = 1; n <= points; n++) {
        final fresh = VolatileFileSystem(now: () => now);
        final target = fileSystemBackendWithSeams('/store', os: fresh);
        await target.write('k', oldBody);
        await fresh.writeFile(leftover, oldBody);
        await fresh.setModified(leftover, DateTime.utc(2000));
        fresh.throwAt(n, noSpace());
        await expectLater(
          target.capabilities.leftovers!.sweep(),
          throwsA(isA<StorageFullError>()),
          reason: 'failure at mutation $n of $points',
        );
        expect(await target.read('k'), oldBody);
      }
    });

    group('a read that fails', () {
      late VolatileFileSystem disk;
      late FileSystemBackend backend;

      setUp(() async {
        disk = VolatileFileSystem();
        backend = fileSystemBackendWithSeams('/store', os: disk);
        await backend.write('k', oldBody, withMeta);
      });

      Matcher readError(String key) => allOf(
        isA<ReadError>().having((e) => e.key, 'key', key),
        isA<ReadError>().having(
          (e) => e.cause,
          'cause',
          isA<FileSystemException>(),
        ),
      );

      test('read is a ReadError', () {
        disk.throwOnRead('/store/k', denied('/store/k'));
        return expectLater(backend.read('k'), throwsA(readError('k')));
      });

      test('readRange is a ReadError', () {
        disk.throwOnRead('/store/k', denied('/store/k'));
        return expectLater(
          backend.readRange('k', start: 0, length: 4),
          throwsA(readError('k')),
        );
      });

      test('readStream is a ReadError', () {
        disk.throwOnRead('/store/k', denied('/store/k'));
        return expectLater(
          backend.readStream('k').toList(),
          throwsA(readError('k')),
        );
      });

      test('readStream of a key deleted between its look and its open throws '
          'ObjectNotFoundError', () async {
        final disk = VolatileFileSystem();
        final gone = fileSystemBackendWithSeams('/store', os: disk);
        final other = fileSystemBackendWithSeams('/store', os: disk);
        await gone.write('k', bytes('body'));
        disk.hook = () => other.delete('k');
        await expectLater(
          gone.readStream('k').toList(),
          throwsA(isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'k')),
        );
      });

      test(
        'an error in the middle of readStream arrives as a ReadError',
        () async {
          final chunks = StreamIterator(backend.readStream('k'));
          expect(await chunks.moveNext(), isTrue);
          disk.throwOnRead('/store/k', denied('/store/k'));
          await expectLater(chunks.moveNext(), throwsA(readError('k')));
        },
      );

      test('head is a ReadError when the sidecar cannot be read', () {
        disk.throwOnRead('/store/k.meta.json', denied('/store/k.meta.json'));
        return expectLater(backend.head('k'), throwsA(readError('k')));
      });

      test('head is a ReadError when the disk fails', () {
        disk.throwOnRead('/store/k', denied('/store/k'), existence: true);
        return expectLater(backend.head('k'), throwsA(readError('k')));
      });

      test('exists is a ReadError when the disk fails', () {
        disk.throwOnRead('/store/k', denied('/store/k'), existence: true);
        return expectLater(backend.exists('k'), throwsA(readError('k')));
      });

      test('list is a ReadError naming the prefix', () {
        disk.throwOnRead('/store/', denied('/store/'));
        return expectLater(backend.list(''), throwsA(readError('')));
      });

      test('list leaves an object whose sidecar cannot be read without its '
          'information, and head of it is a ReadError', () async {
        disk.throwOnRead('/store/k.meta.json', denied('/store/k.meta.json'));
        final infos = await backend.list('');
        expect(infos.map((info) => info.key), ['k']);
        expect(infos.single.metadata, isEmpty);
        await expectLater(backend.head('k'), throwsA(readError('k')));
      });

      test('materialize is a ReadError when the disk fails', () {
        disk.throwOnRead('/store/k', denied('/store/k'), existence: true);
        return expectLater(
          backend.capabilities.materializer!.materialize('k'),
          throwsA(readError('k')),
        );
      });

      test('the existence check of privateCopy materialize is a ReadError', () {
        disk.throwOnRead('/store/k', denied('/store/k'), existence: true);
        return expectLater(
          backend.capabilities.materializer!.materialize(
            'k',
            privateCopy: true,
          ),
          throwsA(readError('k')),
        );
      });
    });

    group('the temp copy of privateCopy materialize is a write', () {
      late VolatileFileSystem disk;
      late FileSystemBackend backend;

      setUp(() async {
        disk = VolatileFileSystem();
        backend = fileSystemBackendWithSeams('/store', os: disk);
        await backend.write('k', oldBody);
      });

      test('a full disk at any mutation is a StorageFullError naming the '
          'key', () async {
        // The first handle of an instance makes the shared handles folder,
        // which later handles find in place (plan A8, group 2). The warm-up
        // makes it, so the probe and every run below start from one state.
        await (await backend.capabilities.materializer!.materialize(
          'k',
          privateCopy: true,
        )).dispose();
        final probe = disk.mutations;
        final probed = await backend.capabilities.materializer!.materialize(
          'k',
          privateCopy: true,
        );
        final points = disk.mutations - probe;
        await probed.dispose();
        expect(points, greaterThan(0));
        for (var n = 1; n <= points; n++) {
          disk.throwAt(n, noSpace());
          await expectLater(
            backend.capabilities.materializer!.materialize(
              'k',
              privateCopy: true,
            ),
            throwsA(isA<StorageFullError>().having((e) => e.key, 'key', 'k')),
            reason: 'failure at mutation $n of $points',
          );
        }
      });

      test('another failure is a WriteError that is not a full disk', () async {
        disk.throwAt(2, denied());
        await expectLater(
          backend.capabilities.materializer!.materialize(
            'k',
            privateCopy: true,
          ),
          throwsA(
            allOf(
              isA<WriteError>().having((e) => e.key, 'key', 'k'),
              isNot(isA<StorageFullError>()),
            ),
          ),
        );
      });

      test('a missing key is still a ObjectNotFoundError', () {
        return expectLater(
          backend.capabilities.materializer!.materialize(
            'nope',
            privateCopy: true,
          ),
          throwsA(isA<ObjectNotFoundError>()),
        );
      });
    });

    group('a missing key is decided by existence', () {
      late VolatileFileSystem disk;
      late FileSystemBackend backend;

      setUp(() {
        disk = VolatileFileSystem();
        backend = fileSystemBackendWithSeams('/store', os: disk);
      });

      test('whatever exception the read raised', () async {
        await backend.write('other', oldBody);
        disk.throwOnRead('/store/nope', denied('/store/nope'));
        await expectLater(
          backend.read('nope'),
          throwsA(
            isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'nope'),
          ),
        );
        await expectLater(
          backend.readRange('nope', start: 0, length: 1),
          throwsA(isA<ObjectNotFoundError>()),
        );
        await expectLater(
          backend.readStream('nope').toList(),
          throwsA(isA<ObjectNotFoundError>()),
        );
        await expectLater(
          backend.capabilities.materializer!.materialize('nope'),
          throwsA(isA<ObjectNotFoundError>()),
        );
        expect(await backend.head('nope'), isNull);
        expect(await backend.exists('nope'), isFalse);
      });

      test(
        'copy of a missing source throws ObjectNotFoundError naming the source '
        'and writes nothing',
        () async {
          await backend.write('dst', oldBody);
          final before = disk.mutations;
          await expectLater(
            backend.copy('nope', 'dst'),
            throwsA(
              isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'nope'),
            ),
          );
          expect(disk.mutations, before);
          expect(await backend.read('dst'), oldBody);
        },
      );

      test('replaceMetadata of a missing key', () {
        return expectLater(
          backend.replaceMetadata('nope', metadata: {'a': '1'}),
          throwsA(isA<ObjectNotFoundError>()),
        );
      });
    });

    group('what is not a storage failure is not converted', () {
      test('a use after dispose is a StateError', () async {
        final backend = fileSystemBackendWithSeams(
          '/store',
          os: VolatileFileSystem(),
        );
        await backend.dispose();
        await expectLater(backend.read('k'), throwsStateError);
        await expectLater(backend.write('k', newBody), throwsStateError);
        await expectLater(backend.list(''), throwsStateError);
      });

      test('a StorageError raised inside a call passes through unchanged', () {
        final backend = fileSystemBackendWithSeams(
          '/store',
          os: VolatileFileSystem(),
        );
        return expectLater(
          backend.capabilities.volumes!.copyTo(
            'nope',
            backend.capabilities.volumes!,
            'dst',
          ),
          throwsA(
            isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'nope'),
          ),
        );
      });
    });
  });
}

/// A disk whose flush fails once switched on.
class _FailingFlush extends VolatileFileSystem {
  _FailingFlush(this._error);

  final FileSystemException _error;
  bool failing = false;
  int flushCalls = 0;

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) {
    if (!failing) {
      return super.flush(files: files, folders: folders, level: level);
    }
    flushCalls++;
    throw _error;
  }
}
