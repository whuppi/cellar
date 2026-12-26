/// The bucket's own clock: every commit of a bucket carries a time no other
/// commit of it carries, and is counted.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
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
            canEvict: (eviction) async {
              if (eviction.entry.key == 'a' && !rewritten) {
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
      await expectDelta(
        'a move',
        1,
        () => backend.capabilities.mover!.move('a', 'moved'),
      );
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

    test('a volume created, copied, moved or deleted counts one each, and a '
        'stamp counts none', () async {
      await backend.write('r', _bytes(5, 1));
      final volumes = backend.capabilities.volumes!;
      await expectDelta('a volume created', 1, () => volumes.create('db/a'));
      await expectDelta(
        'a volume copied',
        1,
        () => volumes.copyTo('db/a', volumes, 'db/b'),
      );
      await expectDelta(
        'a volume moved',
        1,
        () => volumes.moveTo('db/b', volumes, 'db/c'),
      );
      await expectDelta('a volume deleted', 1, () => volumes.delete('db/c'));
      await expectDelta(
        'a stamp',
        0,
        () async => backend.capabilities.ageStamps!.stamp(
          'r',
          agedFrom: DateTime.utc(2025),
          ifMatch: (await backend.head('r'))!.etag!,
        ),
      );
    });

    test(
      'a volume moved to another bucket is one change of each bucket: a live '
      'instance of either sees its commit token change',
      () async {
        final source = fileSystemBackendWithSeams('/src', os: disk);
        final target = fileSystemBackendWithSeams('/dst', os: disk);
        await source.write('r', _bytes(5, 1));
        await source.capabilities.volumes!.create('db/a');
        final liveSource = fileSystemBackendWithSeams('/src', os: disk);
        final liveTarget = fileSystemBackendWithSeams('/dst', os: disk);
        final sourceBefore = await liveSource.capabilities.otherWriters!
            .commitToken();
        final targetBefore = await liveTarget.capabilities.otherWriters!
            .commitToken();

        await source.capabilities.volumes!.moveTo(
          'db/a',
          target.capabilities.volumes!,
          'db/a',
        );

        expect(
          await liveSource.capabilities.otherWriters!.commitToken() -
              sourceBefore,
          1,
          reason: 'the source lost a volume and its count did not move',
        );
        expect(
          await liveTarget.capabilities.otherWriters!.commitToken() -
              targetBefore,
          1,
          reason: 'the target gained a volume and its count did not move',
        );
      },
    );

    test(
      'a clear keeps the minor a later build wrote into the format mark',
      () async {
        await backend.write('a', _bytes(5, 1));
        await disk.writeFile(
          '/store/.cellar/format',
          Uint8List.fromList(
            utf8.encode(jsonEncode({'v': 2, 'born': 2, 'minor': 1})),
          ),
        );

        await backend.capabilities.clearer!.clear();

        final mark = jsonDecode(
          utf8.decode(await disk.readFile('/store/.cellar/format')),
        ) as Map<String, Object?>;
        expect(mark['minor'], 1, reason: 'the clear lowered the minor');
      },
    );

    test('a clear by another instance raises the count and keeps it: the mark '
        'of a live instance never goes back to an older value', () async {
      final other = fileSystemBackendWithSeams('/store', os: disk);
      await backend.write('a', _bytes(5, 1));
      await backend.write('b', _bytes(5, 2));
      await backend.write('c', _bytes(5, 3));
      final before = await backend.capabilities.otherWriters!.commitToken();

      await other.capabilities.clearer!.clear();
      expect(
        await backend.capabilities.otherWriters!.commitToken(),
        greaterThanOrEqualTo(before),
        reason: 'the clear took the count back',
      );

      for (var i = 0; i < 3; i++) {
        await other.write('n$i', _bytes(5, 4));
      }
      expect(
        await backend.capabilities.otherWriters!.commitToken(),
        greaterThan(before),
        reason: 'the commits after the clear did not pass the older count',
      );
    });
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
            (files) => files.any(
              (file) =>
                  file.contains(FileSystemBackend.writeTempSuffix) &&
                  !file.contains('.meta.json'),
            ),
          )
          .length;
    }

    // Derived: the body's temp is flushed once, in the commit's one file
    // flush with its sidecar's temp, at every level.
    test('is flushed once, in the commit\'s one file flush, at the strict '
        'level', () async {
      expect(await bodyFlushes(Durability.strict), 1);
    });

    test('is flushed once, in the commit\'s one file flush, at the relaxed '
        'level', () async {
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
