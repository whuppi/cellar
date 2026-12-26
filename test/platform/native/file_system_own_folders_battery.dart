/// What cellar does with a name in its own folders that it did not make: a
/// file manager's `.DS_Store`, a caller's file, a folder of another program. No
/// open and no sweep fails for one, deletes it or renames it, with file locks
/// and without them. The folders come from the format, so a new folder is
/// planted in here without a change.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/format/spec_types.dart';
import 'package:cellar/src/format/specs/file_system/format_2_0.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

const _root = '/store';
const _day = Duration(days: 1);

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// The folders cellar keeps names in, below the bucket: the reserved folder,
/// every folder whose name the format fixes, and one of each kind that is named
/// by a key.
final List<String> _ownFolders = [
  for (final rule in fileSystemFormat2_0.names)
    if (rule.nameClass == NameClass.reserved && rule.id.endsWith('Folder'))
      if (rule.id == 'volumeKeyFolder')
        '.cellar/volumes/k'
      else
        rule.pattern.replaceAll(RegExp(r'[\^$\\]'), ''),
];

/// Names that no rule of the format lists, each a file by its path below a
/// folder. The last ones hold a part that cellar's own names have.
const _strangers = [
  '.DS_Store',
  'f/g',
  'My Folder/x y.txt',
  'My Folder/.v0123456789abcdef/data/f',
  'backup-0123456789abcdef0123456789abcdef/f',
  'notes.cellar_tombstone.draft',
  'notes.cellar_write.draft',
];

void registerFileSystemOwnFoldersTests() {
  group('a name cellar did not make in its own folders', () {
    test('the folders are the ones the format keeps', () {
      expect(
        _ownFolders,
        unorderedEquals([
          '.cellar',
          '.cellar/handles',
          '.cellar/locks',
          '.cellar/owners',
          '.cellar/staging',
          '.cellar/trash',
          '.cellar/volumes',
          '.cellar/volumes/k',
        ]),
      );
    });

    for (final locks in [true, false]) {
      for (final folder in _ownFolders) {
        for (final stranger in _strangers) {
          // `locks/f` is the lock of a stripe: a folder in its place is no
          // stranger, and refuses the writes that need the lock.
          if (folder == '.cellar/locks' && stranger == 'f/g') continue;
          test('$folder/$stranger stays through opens, sweeps and volume '
              'calls, ${locks ? 'with' : 'without'} file locks', () async {
            var clock = DateTime.utc(2026, 3, 1);
            final disk = VolatileFileSystem(now: () => clock)
              ..lockSupported = locks;
            final path = '$_root/$folder/$stranger';
            await disk.createFolder(path.substring(0, path.lastIndexOf('/')));
            await disk.writeFile(path, _bytes('mine'));
            final notices = <String>[];
            for (var i = 0; i < 3; i++) {
              final backend = fileSystemBackendWithSeams(
                _root,
                os: disk,
                onNotice: (notice) => notices.add(notice.message),
              );
              await backend.write('a/b', _bytes('object'));
              clock = clock.add(_day * 3);
              await backend.capabilities.leftovers!.sweep(deletionNow: clock);
              final host = backend.capabilities.volumes!;
              await host.create('v');
              await host.copyTo('v', host, 'w');
              await host.moveTo('w', host, 'x');
              await host.delete('v');
              await host.delete('x');
              await backend.deletePrefix('a/');
              await backend.dispose();
            }
            expect(await disk.fileExists(path), isTrue);
            expect(await disk.readFile(path), _bytes('mine'));
            expect(notices.where((n) => !n.contains('no file locks')), isEmpty);
          }, timeout: t(20));
        }
      }
    }
  });

  _registerOddThings();

  group('a name like a tombstone\'s, on the real disk', () {
    late Directory root;
    setUp(() async => root = await makeTempDir('own_folders_'));
    tearDown(() => root.delete(recursive: true));

    Future<void> openTwice() async {
      for (var i = 0; i < 2; i++) {
        final backend = FileSystemBackend(root.path);
        await backend.exists('x');
        await backend.capabilities.leftovers!.sweep(
          deletionNow: DateTime.now().add(_day * 3),
        );
        await backend.dispose();
      }
    }

    for (final name in [
      'notes.cellar_tombstone.draft',
      'photos/notes.cellar_tombstone.txt',
      'photos/a.cellar_tombstone.0123.bak',
    ]) {
      test('$name is not a tombstone, and stays', () async {
        final file = File('${root.path}/$name');
        await file.create(recursive: true);
        await file.writeAsString('mine');
        await openTwice();
        expect(file.existsSync(), isTrue);
      }, timeout: t(20));
    }

    test(
      'what an engine keeps in its volume stays, whatever its name',
      () async {
        final backend = FileSystemBackend(root.path);
        final volume =
            await backend.capabilities.volumes!.create('db') as VolumeDirectory;
        await backend.dispose();
        final files = [
          for (final name in [
            'a.cellar_tombstone.0123456789abcdef',
            '.cellar_tombstone.0123456789abcdef',
          ])
            File('${volume.path}/$name')..writeAsStringSync('page'),
        ];
        await openTwice();
        for (final file in files) {
          expect(file.existsSync(), isTrue, reason: file.path);
        }
      },
      timeout: t(20),
    );

    test('the tombstones of this build and of 1.0.0 go', () async {
      final files = [
        for (final name in [
          'photos/.cellar_tombstone.0123456789abcdef',
          'photos/a.cellar_tombstone.0123456789abc',
          '.cellar/trash/.cellar_tombstone.0123456789abcdef',
          '.cellar/handles/.cellar_tombstone.0123456789abcdef',
        ])
          File('${root.path}/$name')..createSync(recursive: true),
      ];
      await openTwice();
      for (final file in files) {
        expect(file.existsSync(), isFalse, reason: file.path);
      }
    }, timeout: t(20));
  });
}

/// Something of the wrong kind at a name of cellar's: every failure of an open,
/// a call, a sweep or a lifecycle pass is a [StorageError], never an error of
/// the system or of a check inside cellar.
void _registerOddThings() {
  const names = [
    '.cellar',
    '.cellar/format',
    '.cellar/clock',
    '.cellar/locks',
    '.cellar/locks/0',
    '.cellar/locks/10',
    '.cellar/owners',
    '.cellar/handles',
    '.cellar/handles/0123456789abcdef',
    '.cellar/trash',
    '.cellar/trash/0123456789abcdef',
    '.cellar/staging',
    '.cellar/staging/0123456789abcdef0123456789abcdef',
    '.cellar/volumes',
    '.cellar/volumes/k',
    '.cellar/volumes/k/.v0123456789abcdef',
    '.cellar/volumes/k/.v0123456789abcdef/made',
    '.cellar/volumes/k/.v0123456789abcdef/data',
    'a',
    'a/b',
    'a/b.meta.json',
    'a/!',
    'a/\u{fffd}',
  ];
  final kinds = <String, void Function(String path)>{
    'a file': (path) => File(path)
      ..createSync(recursive: true)
      ..writeAsStringSync('mine'),
    'a folder': (path) => Directory(path).createSync(recursive: true),
    if (!Platform.isWindows)
      'a link to itself': (path) =>
          Link(path).createSync(path, recursive: true),
  };
  group('on the real disk, no call throws an error that is not a StorageError '
      'for', () {
    for (final name in names) {
      for (final MapEntry(key: kind, value: plant) in kinds.entries) {
        test('$kind at $name', () async {
          final root = await makeTempDir('odd_things_');
          addTearDown(() => root.delete(recursive: true));
          final bucket = '${root.path}/app/main';
          plant('$bucket/$name');
          final cellar = Cellar(
            name: 'app',
            roots: StorageRoots(
              persistent: root.path,
              purgeable: '${root.path}/cache',
            ),
            buckets: const {
              'main': BucketConfig(
                lifecycle: Lifecycle(
                  maxBytes: 4,
                  runInterval: Duration(days: 9),
                ),
              ),
            },
            defaultBucket: 'main',
            onLifecycleError: (failure) =>
                expect(failure.error, isA<StorageError>(), reason: 'a pass'),
          );
          Future<void> call(String what, Future<Object?> Function() act) async {
            try {
              await act();
            } on StorageError {
              // Typed: the caller can catch it.
            } catch (error) {
              fail('$what threw ${error.runtimeType}: $error');
            }
          }

          await call('open', cellar.open);
          await call('listKeys', () => cellar.listKeys(''));
          await call('read', () => cellar.read('a/b'));
          await call('write', () => cellar.write('a/b', Uint8List(3)));
          await call('a second write', () => cellar.write('c', Uint8List(3)));
          await call('create', () => cellar.volumes.create('k'));
          await call('list', () => cellar.volumes.listKeys(''));
          await call('delete', () => cellar.volumes.delete('k'));
          await call('runLifecycle', cellar.runLifecycle);
          await call('deletePrefix', () => cellar.deletePrefix('a/'));
          await call('dispose', cellar.dispose);
          final backend = FileSystemBackend(bucket);
          await call(
            'sweep',
            () => backend.capabilities.leftovers!.sweep(
              deletionNow: DateTime.now().add(_day * 3),
            ),
          );
          await call('the backend\'s dispose', backend.dispose);
        }, timeout: t(20));
      }
    }
  });
}
