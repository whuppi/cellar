/// The bucket's own clock: every commit of a bucket carries a time no other
/// commit of it carries, and is counted.
library;

import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/testing/list_all.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

const _clock = '/store/.cellar/clock';

Uint8List _bytes(int length, int value) =>
    Uint8List.fromList(List.filled(length, value));

/// A disk that records the files each flush was asked for.
final class _RecordingDisk extends VolatileFileSystem {
  final List<List<String>> flushedFiles = [];

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) {
    flushedFiles.add(List.of(files));
    return super.flush(files: files, folders: folders, level: level);
  }
}

void registerFileSystemClockTests() {
  group('an object rewritten in place', () {
    test('keep the lifecycle runner from deleting an object that was rewritten '
        'with the same size since its walk', () async {
      final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      var rewritten = false;
      final cellar = Cellar.withBackends(
        {'cache': backend},
        defaultBucket: 'cache',
        lifecycles: {
          'cache': Lifecycle(
            maxBytes: 25,
            runInterval: const Duration(days: 30),
            canEvict: (entry) async {
              if (entry.key == 'a' && !rewritten) {
                rewritten = true;
                await backend.write('a', _bytes(10, 9));
              }
              return true;
            },
          ),
        },
      );
      await cellar.open();
      await backend.write('a', _bytes(10, 1));
      await backend.write('b', _bytes(10, 1));
      await backend.write('c', _bytes(10, 1));

      await cellar.runLifecycle();

      expect(rewritten, isTrue);
      expect(
        await backend.read('a'),
        _bytes(10, 9),
        reason: 'the rewritten object is not the one the walk chose',
      );
      await cellar.dispose();
    });
  });

  group('the commits a bucket counts', () {
    late VolatileFileSystem disk;
    late FileSystemBackend backend;

    setUp(() {
      disk = VolatileFileSystem();
      backend = fileSystemBackendWithSeams('/store', os: disk);
    });

    Future<int> commits() => fileSystemBackendReadClock(backend);

    Future<void> expectDelta(
      String what,
      int expected,
      Future<void> Function() act,
    ) async {
      final before = await commits();
      try {
        await act();
      } on Object {
        // A failed call is counted for what it changed: nothing.
      }
      expect(await commits() - before, expected, reason: what);
    }

    test('a bucket that was never written has none', () async {
      expect(await fileSystemBackendReadClock(backend), 0);
      expect(await disk.folderExists('/store'), isFalse);
    });

    test('one for each change and none for what only reads', () async {
      await expectDelta('a write', 1, () => backend.write('a', _bytes(5, 1)));
      await expectDelta(
        'an overwrite',
        1,
        () => backend.write('a', _bytes(5, 2)),
      );
      await expectDelta('a copy', 1, () => backend.copy('a', 'copy'));
      await expectDelta(
        'a metadata change',
        1,
        () => backend.replaceMetadata(
          'a',
          contentType: 'type/x',
          metadata: const {'k': 'v'},
        ),
      );
      await expectDelta('a move', 1, () => backend.move('a', 'moved'));
      await expectDelta(
        'a delete of an object',
        1,
        () => backend.delete('moved'),
      );
      await expectDelta(
        'a prefix delete',
        1,
        () => backend.deletePrefix('copy'),
      );

      await backend.write('r', _bytes(5, 1));
      await expectDelta('a read', 0, () => backend.read('r'));
      await expectDelta('a head', 0, () => backend.head('r'));
      await expectDelta('a listing', 0, () => backend.list(''));
      await expectDelta(
        'a page of a listing',
        0,
        () => backend.listPage('', limit: 5),
      );
      await expectDelta('an exists', 0, () => backend.exists('r'));
      await expectDelta(
        'a delete of a missing key',
        0,
        () => backend.delete('nothing'),
      );
      await expectDelta(
        'a write whose stream fails',
        0,
        () => backend.writeStream(
          'broken',
          Stream<List<int>>.error(StateError('no')),
        ),
      );
      expect(await backend.exists('broken'), isFalse);
    });

    test('start again from zero when the commit counter is deleted', () async {
      await backend.write('a', _bytes(5, 1));
      await backend.write('b', _bytes(5, 1));
      await disk.deleteFile(_clock);
      disk.settle();

      await backend.write('c', _bytes(5, 1));

      expect(await fileSystemBackendReadClock(backend), 1);
      expect(await backend.read('c'), _bytes(5, 1));
    });

    test(
      'start again from zero when the commit counter is cut short',
      () async {
        await backend.write('a', _bytes(5, 1));
        await disk.writeFile(_clock, _bytes(9, 255));

        await backend.write('b', _bytes(5, 1));

        expect(await fileSystemBackendReadClock(backend), 1);
        await backend.write('c', _bytes(5, 1));
        expect(await fileSystemBackendReadClock(backend), 2);
      },
    );
  });

  group('the temp of a body at each durability', () {
    Future<int> bodyFlushes(Durability level) async {
      final disk = _RecordingDisk();
      final backend = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        durability: level,
      );
      await backend.write('k', _bytes(10, 1));
      return disk.flushedFiles
          .where(
            (files) =>
                files.length == 1 &&
                files.single.contains(FileSystemBackend.writeTempSuffix) &&
                !files.single.contains('.meta.json'),
          )
          .length;
    }

    // Derived: the body's temp is flushed once, by its write, at every level.
    // The second flush at the strict level existed only to carry the time the
    // commit set, and no commit sets a time now.
    test('is flushed once, before the commit, at the strict level', () async {
      expect(await bodyFlushes(Durability.strict), 1);
    });

    test('is flushed once, before the commit, at the relaxed level', () async {
      expect(await bodyFlushes(Durability.relaxed), 1);
    });
  });

  group('the port', () {
    test('the fake disk sets a time and tells the time', () async {
      final disk = VolatileFileSystem(now: () => DateTime.utc(2030));
      await disk.createFolder('/d');
      await disk.writeFile('/d/f', _bytes(3, 1));
      await disk.setModified('/d/f', DateTime.utc(2001, 2, 3));
      expect((await disk.statFile('/d/f'))!.modified, DateTime.utc(2001, 2, 3));
      expect(disk.now(), DateTime.utc(2030));
      await expectLater(
        disk.setModified('/d/missing', DateTime.utc(2001)),
        throwsA(isA<FileSystemException>()),
      );
    });
  });
}
