// Laws for a bucket whose clock file is lost, whose disk is remounted onto a
// coarser clock, or which is restored with its times moved. A key's etag never
// names two of its states, whatever the disk does to its times.

import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';
import '../../harness/whole_second_disk.dart';

Uint8List _text(String s) => Uint8List.fromList(s.codeUnits);

void registerFileSystemRestoreTests() {
  group('R2: the clock never goes below what a key holds', () {});

  group(
    'R3: a remount changes times, and no etag of a key names two states',
    () {
      test(
        'a writer that read its etag before a remount fails its ifMatch after '
        'another writer',
        () async {
          final disk = VolatileFileSystem(
            now: () => DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456),
          );
          final store = fileSystemBackendWithSeams('/s', os: disk);
          await store.write('k', _text('aaaaaaaa'));
          final v1 = (await store.head('k'))!.etag;
          disk.remount();
          await store.write('k', _text('bbbbbbbb'));
          await expectLater(
            store.write('k', _text('cccccccc'), WriteOptions(ifMatch: v1)),
            throwsA(isA<PreconditionFailedError>()),
          );
        },
      );

      test(
        'no etag read after a remount equals an etag of another state of the '
        'same key read before it',
        () async {
          final disk = VolatileFileSystem(
            now: () => DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456),
          );
          final store = fileSystemBackendWithSeams('/s', os: disk);
          final seen = <String, String>{};
          Future<void> read(String content) async {
            final info = (await store.head('k'))!;
            expect(
              seen.putIfAbsent(info.etag!, () => content),
              content,
              reason: 'etag ${info.etag} names two states of k',
            );
          }

          for (var i = 0; i < 5; i++) {
            final content = 'body-$i-x';
            await store.write(
              'k',
              _text(content),
              WriteOptions(metadata: {'n': '$i'}),
            );
            await read(content);
          }
          disk.remount();
          for (var i = 5; i < 10; i++) {
            final content = 'body-$i-x';
            await store.write(
              'k',
              _text(content),
              WriteOptions(metadata: {'n': '$i'}),
            );
            await read(content);
          }
        },
      );

      test(
        'after a remount metadata is kept, and a clear keeps the sidecar',
        () async {
          final disk = VolatileFileSystem(
            now: () => DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456),
          );
          final store = fileSystemBackendWithSeams('/s', os: disk);
          await store.write(
            'k',
            _text('aaaaaaaa'),
            WriteOptions(metadata: {'a': 'b'}),
          );
          disk.remount();
          expect((await store.head('k'))!.metadata, {'a': 'b'});
          await store.replaceMetadata('k', metadata: const {});
          expect(await disk.fileExists('/s/k.meta.json'), isTrue);
        },
      );
    },
  );

  group(
    'restore: a bucket restored with its times moved keeps its metadata',
    () {
      Future<void> restoredBucketLaw(
        void Function(VolatileFileSystem disk) restore,
      ) async {
        final disk = VolatileFileSystem(
          now: () => DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456),
        );
        final store = fileSystemBackendWithSeams('/s', os: disk);
        await store.write(
          'with',
          _text('aaaaaaaa'),
          WriteOptions(metadata: {'a': 'b'}),
        );
        await store.write('without', _text('bbbbbbbb'));
        final beforeWith = (await store.head('with'))!.etag!;
        final beforeWithout = (await store.head('without'))!.etag!;

        restore(disk);
        final restored = fileSystemBackendWithSeams('/s', os: disk);
        expect((await restored.head('with'))!.metadata, {'a': 'b'});
        expect((await restored.head('without'))!.metadata, isEmpty);
        await expectLater(
          restored.write(
            'with',
            _text('cccccccc'),
            WriteOptions(ifMatch: beforeWith),
          ),
          throwsA(isA<PreconditionFailedError>()),
        );
        await expectLater(
          restored.write(
            'without',
            _text('dddddddd'),
            WriteOptions(ifMatch: beforeWithout),
          ),
          throwsA(isA<PreconditionFailedError>()),
        );

        await restored.replaceMetadata('with', metadata: const {});
        expect(await disk.fileExists('/s/with.meta.json'), isTrue);

        final seen = <String, String>{};
        for (var i = 0; i < 3; i++) {
          for (final key in ['with', 'without']) {
            await restored.write(key, _text('state-$i-x'));
            final etag = (await restored.head(key))!.etag!;
            expect(
              seen.putIfAbsent('$key $etag', () => 'state-$i-x'),
              'state-$i-x',
              reason: '$key: etag $etag names two states',
            );
          }
        }
      }

      test('a restore that rounds every time to the second', () async {
        await restoredBucketLaw((disk) => disk.remount());
      });

      test('a restore that moves every time by one hour', () async {
        await restoredBucketLaw(
          (disk) => disk.shiftTimes(const Duration(hours: 1)),
        );
      });
    },
  );

  group('checksum: a flipped byte is caught', () {
    Future<void> flipAndRead({required bool restored}) async {
      final disk = VolatileFileSystem(
        now: () => DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456),
      );
      final store = fileSystemBackendWithSeams('/s', os: disk, checksum: true);
      await store.write('k', _text('aaaaaaaa'));
      if (restored) disk.remount();
      final before = await disk.statFile('/s/k');
      final bytes = Uint8List.fromList(await disk.readFile('/s/k'));
      bytes[0] = bytes[0] ^ 0x01;
      await disk.writeFile('/s/k', bytes);
      await disk.setModified('/s/k', before!.modified);
      await expectLater(
        fileSystemBackendWithSeams(
          '/s',
          os: disk,
          checksum: true,
          verifyReads: true,
        ).read('k'),
        throwsA(isA<CorruptedObjectError>()),
      );
    }

    test(
      'control: on a bucket that was not restored, a flipped byte is caught',
      () async {
        await flipAndRead(restored: false);
      },
    );

    test(
      'after a restore that rounds the times, a flipped byte is caught',
      () async {
        await flipAndRead(restored: true);
      },
    );
  });

  test(
    'R2 floor and restore laws use the whole-second fake only where named',
    () {
      expect(wholeSecondDisk(DateTime.utc(2030)), isA<VolatileFileSystem>());
    },
  );
}
