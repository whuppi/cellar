// Laws for a bucket whose disk is remounted onto a coarser clock, or which is
// restored with its times moved. A key's etag never
// names two of its states, whatever the disk does to its times.

import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';
import '../../harness/whole_second_disk.dart';

Uint8List _text(String s) => Uint8List.fromList(s.codeUnits);

/// The base as the backend is given it, the cellar form of it for the paths
/// the battery expects, and the style of the run; set by each group's setUp.
String _storeArg = '/s';
String _store = '/s';
bool _windows = false;

/// Registers the restore battery in the style given.
void registerFileSystemRestoreTests({bool windowsStyle = false}) {
  final style = windowsStyle ? 'Windows style' : 'POSIX style';
  group('restore, $style', () {
    setUp(() {
      _storeArg = windowsStyle ? r'C:\Users\x\s' : '/s';
      _store = windowsStyle ? 'C:/Users/x/s' : '/s';
      _windows = windowsStyle;
    });
    _restoreTests();
  });
}

void _restoreTests() {
  group('a remount changes times, and no etag of a key names two states', () {
    test(
      'a limit: a volume that stores a coarser time than it answers can leave '
      'the old object with the new metadata after a power cut during a '
      'replace, and never without the remount',
      () async {
        for (final coarse in [false, true]) {
          final mixed = <String>{};
          final whole = <String>{};
          for (var cut = 1; ; cut++) {
            final disk = VolatileFileSystem(
              windowsStyle: _windows,
              now: () => DateTime.utc(2030, 1, 1, 0, 0, 1, 345, 678),
            );
            final store = fileSystemBackendWithSeams(_storeArg, os: disk);
            await store.write(
              'k',
              _text('old'),
              const WriteOptions(contentType: 'old/t'),
            );
            disk.settle();
            disk.failAt(cut);
            var done = false;
            try {
              await store.write(
                'k',
                _text('newer'),
                const WriteOptions(contentType: 'new/t'),
              );
              done = true;
            } on Object {
              // The cut.
            }
            for (final state in disk.crashStates()) {
              if (coarse) state.remount();
              final after = fileSystemBackendWithSeams(_storeArg, os: state);
              final body = String.fromCharCodes(await after.read('k'));
              final type = (await after.head('k'))!.contentType;
              final pair = '$body under $type';
              (pair == 'old under old/t' || pair == 'newer under new/t'
                      ? whole
                      : mixed)
                  .add(pair);
            }
            if (done) break;
          }
          expect(whole, {'old under old/t', 'newer under new/t'});
          expect(mixed, coarse ? {'old under new/t'} : isEmpty);
        }
      },
    );

    test('a writer that read its etag before a remount fails its ifMatch after '
        'another writer', () async {
      final disk = VolatileFileSystem(
        windowsStyle: _windows,
        now: () => DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456),
      );
      final store = fileSystemBackendWithSeams(_storeArg, os: disk);
      await store.write('k', _text('aaaaaaaa'));
      final v1 = (await store.head('k'))!.etag;
      disk.remount();
      await store.write('k', _text('bbbbbbbb'));
      await expectLater(
        store.write('k', _text('cccccccc'), WriteOptions(ifMatch: v1)),
        throwsA(isA<PreconditionFailedError>()),
      );
    });

    test('no etag read after a remount equals an etag of another state of the '
        'same key read before it', () async {
      final disk = VolatileFileSystem(
        windowsStyle: _windows,
        now: () => DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456),
      );
      final store = fileSystemBackendWithSeams(_storeArg, os: disk);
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
    });

    test(
      'after a remount metadata is kept, and a clear keeps the sidecar',
      () async {
        final disk = VolatileFileSystem(
          windowsStyle: _windows,
          now: () => DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456),
        );
        final store = fileSystemBackendWithSeams(_storeArg, os: disk);
        await store.write(
          'k',
          _text('aaaaaaaa'),
          WriteOptions(metadata: {'a': 'b'}),
        );
        disk.remount();
        expect((await store.head('k'))!.metadata, {'a': 'b'});
        await store.replaceMetadata('k', metadata: const {});
        expect(await disk.fileExists('$_store/k.meta.json'), isTrue);
      },
    );
  });

  group(
    'restore: a bucket restored with its times moved keeps its metadata',
    () {
      Future<void> restoredBucketLaw(
        void Function(VolatileFileSystem disk) restore,
      ) async {
        final disk = VolatileFileSystem(
          windowsStyle: _windows,
          now: () => DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456),
        );
        final store = fileSystemBackendWithSeams(_storeArg, os: disk);
        await store.write(
          'with',
          _text('aaaaaaaa'),
          WriteOptions(metadata: {'a': 'b'}),
        );
        await store.write('without', _text('bbbbbbbb'));
        final beforeWith = (await store.head('with'))!.etag!;
        final beforeWithout = (await store.head('without'))!.etag!;

        restore(disk);
        final restored = fileSystemBackendWithSeams(_storeArg, os: disk);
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
        expect(await disk.fileExists('$_store/with.meta.json'), isTrue);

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
        windowsStyle: _windows,
        now: () => DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456),
      );
      final store = fileSystemBackendWithSeams(
        _storeArg,
        os: disk,
        checksum: true,
      );
      await store.write('k', _text('aaaaaaaa'));
      if (restored) disk.remount();
      final before = await disk.statFile('$_store/k');
      final bytes = Uint8List.fromList(await disk.readFile('$_store/k'));
      bytes[0] = bytes[0] ^ 0x01;
      await disk.writeFile('$_store/k', bytes);
      await disk.setModified('$_store/k', before!.modified);
      await expectLater(
        fileSystemBackendWithSeams(
          _storeArg,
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

  test('the whole-second disk keeps a time to the second, and the ordinary one '
      'keeps its microseconds', () async {
    final time = DateTime.utc(2030, 1, 1, 0, 0, 7, 123, 456);
    Future<DateTime> kept(VolatileFileSystem disk) async {
      await disk.createFolder('/d');
      await disk.writeFile('/d/f', _text('a'));
      return (await disk.statFile('/d/f'))!.modified;
    }

    expect(
      await kept(wholeSecondDisk(time)),
      DateTime.utc(2030, 1, 1, 0, 0, 7),
    );
    expect(await kept(VolatileFileSystem(now: () => time)), time);
  });
}
