/// Cellar removes a leftover only when it can tell the file is its own. A
/// caller's object that version 1.0.0 stored under a key that looks like
/// cellar's own file (a name ending in `.meta.json`, or a name holding
/// `.cellar_write.`) survives the sweep and the clearing of a key's folder,
/// and still reads back.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show WriteError, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/format/sidecar.dart';
import 'package:cellar/src/contract/errors.dart' show InvalidKeyError;
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

const old = Duration(days: 3);
const young = Duration(hours: 1);

/// A disk to run the cases on: the fake, or a real folder.
abstract class Disk {
  FileSystemBackend get backend;

  /// Plants the file at [path] (relative to the root, one folder deep at
  /// most), [age] old.
  Future<void> plant(String path, Uint8List content, Duration age);

  /// Every file under the root, relative, sorted.
  Future<List<String>> files();

  /// The bytes of the file at [path], read from the disk: a key with a reserved
  /// shape is refused by the backend, so the test checks the file itself.
  Future<Uint8List> bytesOf(String path);

  /// Releases the backend's owner lock before its folder is removed.
  Future<void> dispose();
}

class FakeDisk implements Disk {
  FakeDisk() {
    disk = VolatileFileSystem(now: () => clock);
    backend = fileSystemBackendWithSeams('/s', os: disk);
  }

  DateTime clock = DateTime.now();
  late final VolatileFileSystem disk;
  @override
  late final FileSystemBackend backend;

  @override
  Future<void> plant(String path, Uint8List content, Duration age) async {
    final now = DateTime.now();
    clock = now.subtract(age);
    final slash = path.lastIndexOf('/');
    await disk.createFolder(
      slash > 0 ? '/s/${path.substring(0, slash)}' : '/s',
    );
    await disk.writeFile('/s/$path', content);
    clock = now;
  }

  @override
  Future<List<String>> files() async => [
    await for (final entry in disk.listFolder('/s', recursive: true))
      if (entry.isFile && !entry.path.startsWith('/s/.cellar/'))
        entry.path.substring('/s/'.length),
  ]..sort();

  @override
  Future<Uint8List> bytesOf(String path) => disk.readFile('/s/$path');

  @override
  Future<void> dispose() => backend.dispose();
}

class RealDisk implements Disk {
  RealDisk(this.root) : backend = FileSystemBackend(root.path);

  final Directory root;
  @override
  final FileSystemBackend backend;

  @override
  Future<void> plant(String path, Uint8List content, Duration age) async {
    final file = File('${root.path}/$path');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(content);
    await file.setLastModified(DateTime.now().subtract(age));
  }

  @override
  Future<List<String>> files() async => [
    await for (final entity in root.list(recursive: true))
      if (entity is File)
        // In key form: Windows lists with backslashes.
        entity.path.substring(root.path.length + 1).replaceAll(r'\', '/'),
  ].where((path) => !path.startsWith('.cellar/')).toList()..sort();

  @override
  Future<Uint8List> bytesOf(String path) =>
      File('${root.path}/$path').readAsBytes();

  @override
  Future<void> dispose() => backend.dispose();
}

void registerFileSystemForeignFilesTests() {
  group('foreign files on the filesystem', () {
    late Directory tempRoot;
    var counter = 0;
    setUpAll(() async => tempRoot = await makeTempDir('foreign_files_'));
    tearDownAll(() async {
      try {
        await tempRoot.delete(recursive: true);
      } on FileSystemException {
        // A failed delete is ignored: the folder is left in the temp area.
      }
    });

    final disks = <String, Disk Function()>{
      'over the fake disk': FakeDisk.new,
      'over a real folder': () =>
          RealDisk(Directory('${tempRoot.path}/${counter++}')..createSync()),
    };

    // Files a 1.0.0 caller may hold: each is named like a file of cellar's and
    // is not one.
    final foreign = <String, (String, Uint8List)>{
      'a metadata-named file of a caller\'s own JSON': (
        'song.meta.json',
        bytes('{"title":"Song","year":1999}'),
      ),
      'a metadata-named file that is not JSON': (
        'song.meta.json',
        bytes('not json, just bytes'),
      ),
      'a metadata-named file whose cellar keys have the wrong types': (
        'song.meta.json',
        bytes('{"contentType":5,"metadata":"m"}'),
      ),
      'a metadata-named file with a key cellar does not write': (
        'song.meta.json',
        bytes('{"contentType":"c/t","metadata":{},"body":null,"extra":1}'),
      ),
      'a metadata-named file of the unmarked shape only an unreleased 2.0 '
          'dev build wrote': (
        'song.meta.json',
        bytes(
          '{"contentType":"a/b","metadata":{},"body":null,'
          '"previous":{"contentType":null,"metadata":{"k":"v"}}}',
        ),
      ),
      'a metadata-named file holding an empty JSON object': (
        'song.meta.json',
        bytes('{}'),
      ),
      'a metadata-named file with a content type and no metadata': (
        'song.meta.json',
        bytes('{"contentType":null}'),
      ),
      'a metadata-named file whose metadata holds a number': (
        'song.meta.json',
        bytes('{"contentType":null,"metadata":{"k":1}}'),
      ),
      'a metadata-named file holding a JSON list': (
        'song.meta.json',
        bytes('[1,2,3]'),
      ),
      'a metadata-named empty file': ('song.meta.json', Uint8List(0)),
      'a name that holds the temp marker but is not a temp': (
        'x${FileSystemBackend.writeTempSuffix}notes',
        bytes('notes'),
      ),
      'a name with the temp marker and too few hex digits': (
        'x${FileSystemBackend.writeTempSuffix}0123456789abcde',
        bytes('notes'),
      ),
      'a name with the temp marker and capital hex digits': (
        'x${FileSystemBackend.writeTempSuffix}0123456789ABCDEF',
        bytes('notes'),
      ),
      'a name with the temp marker and a suffix after the digits': (
        'x${FileSystemBackend.writeTempSuffix}0123456789abcdef.bak',
        bytes('notes'),
      ),
    };

    for (final MapEntry(key: where, value: create) in disks.entries) {
      group('a caller\'s object named like a file of cellar $where', () {
        late Disk disk;
        setUp(() => disk = create());
        tearDown(() => disk.dispose());

        for (final MapEntry(key: label, value: (name, content))
            in foreign.entries) {
          group(label, () {
            test(
              'is refused by read, head and exists, and its bytes stay',
              () async {
                await disk.plant(name, content, old);

                await expectLater(
                  () async => disk.backend.read(name),
                  throwsA(isA<InvalidKeyError>()),
                );
                await expectLater(
                  () async => disk.backend.head(name),
                  throwsA(isA<InvalidKeyError>()),
                );
                await expectLater(
                  () async => disk.backend.exists(name),
                  throwsA(isA<InvalidKeyError>()),
                );
                expect(await disk.bytesOf(name), content);
              },
            );

            test('survives the sweep', () async {
              await disk.plant(name, content, old);

              expect(await disk.bytesOf(name), content);
              await disk.backend.capabilities.leftovers!.sweep();

              expect(await disk.files(), [name]);
              expect(await disk.bytesOf(name), content);
            });

            test('survives the clearing of its folder by a write of the '
                'folder\'s key, which fails as a write', () async {
              await disk.plant('a/$name', content, old);

              await expectLater(
                disk.backend.write('a', bytes('object')),
                throwsA(isA<WriteError>()),
              );

              expect(await disk.files(), ['a/$name']);
              expect(await disk.bytesOf('a/$name'), content);
            });
          });
        }

        test('a file cellar wrote as a metadata file, whose object is gone, '
            'is removed', () async {
          final sidecar = Sidecar(
            current: const SidecarEntry(
              contentType: 'c/t',
              metadata: {'m': '1'},
              body: BodyIdentity(size: 3, modified: 1000, crc32: 255),
            ),
            previous: const SidecarEntry(
              contentType: null,
              metadata: {},
              body: BodyIdentity(size: 2, modified: 900),
            ),
          ).encode();
          await disk.plant('gone.meta.json', Uint8List.fromList(sidecar), old);
          await disk.plant(
            'young.meta.json',
            Uint8List.fromList(sidecar),
            young,
          );
          await disk.plant(
            'd/gone.meta.json',
            Uint8List.fromList(sidecar),
            old,
          );

          await disk.backend.capabilities.leftovers!.sweep();

          expect(await disk.files(), isEmpty);
        });

        test('a metadata file cellar wrote with no content, whose object is '
            'gone, is removed', () async {
          final empty = Uint8List.fromList(
            const Sidecar(current: SidecarEntry.none).encode(),
          );
          await disk.plant('gone.meta.json', empty, old);

          await disk.backend.capabilities.leftovers!.sweep();

          expect(await disk.files(), isEmpty);
        });

        for (final (label, json) in [
          ('version 1.0.0 wrote', '{"contentType":"a/b","metadata":{"k":"v"}}'),
          (
            'version 1.0.0 wrote with no content type',
            '{"contentType":null,"metadata":{}}',
          ),
        ]) {
          test('a metadata file of the shape $label, whose object is gone, is '
              'removed', () async {
            await disk.plant('gone.meta.json', bytes(json), old);
            await disk.plant('young.meta.json', bytes(json), young);

            await disk.backend.capabilities.leftovers!.sweep();

            expect(await disk.files(), isEmpty);
          });
        }

        test('a temp of a dead write goes by the sweep and by a write of its '
            'folder\'s key', () async {
          const temp = 'x${FileSystemBackend.writeTempSuffix}0123456789abcdef';
          await disk.plant(temp, bytes('half'), old);
          await disk.plant('a/$temp', bytes('half'), old);
          await disk.plant('young$temp', bytes('half'), young);

          await disk.backend.capabilities.leftovers!.sweep();
          expect(await disk.files(), isEmpty);

          await disk.plant('b/$temp', bytes('half'), old);
          await disk.backend.write('b', bytes('object'));
          // The write makes the body and its sidecar, every commit's pair
          // (every object has a sidecar); the dead temp under `b` goes with the
          // folder.
          expect(await disk.files(), ['b', 'b.meta.json']);
        });
      });
    }

    group('over the fake disk', () {
      late FakeDisk disk;
      setUp(() => disk = FakeDisk());

      test(
        'a metadata file cellar wrote, whose object is gone, is removed',
        () async {
          final now = DateTime.now();
          disk.clock = now.subtract(old);
          await disk.backend.write(
            'doomed',
            bytes('object'),
            const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
          );
          disk.clock = now;
          await disk.disk.deleteFile('/s/doomed');
          expect(await disk.files(), ['doomed.meta.json']);

          await disk.backend.capabilities.leftovers!.sweep();

          expect(await disk.files(), isEmpty);
        },
      );

      test(
        'a sweep over objects with metadata reads no metadata file',
        () async {
          for (var i = 0; i < 5; i++) {
            await disk.backend.write(
              'k$i',
              bytes('object $i'),
              const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
            );
          }
          disk.disk.resetCounts();

          await disk.backend.capabilities.leftovers!.sweep();

          expect(
            disk.disk.readPaths.where((p) => p.endsWith('.meta.json')),
            isEmpty,
            reason: 'a sweep read a metadata file of an object',
          );
          expect(
            disk.disk.readPaths.where((p) => p.endsWith('/.cellar/clock')),
            hasLength(1),
            reason: 'a sweep reads the clock once',
          );
        },
      );

      test(
        'a sweep reads a metadata file only when no object is beside it',
        () async {
          final content = Uint8List.fromList(
            const Sidecar(current: SidecarEntry.none).encode(),
          );
          // One commit first, and its object gone again: the clock stays.
          await disk.backend.write('warm', bytes('w'));
          await disk.backend.delete('warm');
          await disk.plant('old.meta.json', content, old);
          await disk.plant('young.meta.json', content, young);
          await disk.plant('kept', bytes('object'), old);
          await disk.plant('kept.meta.json', content, old);
          disk.disk.resetCounts();

          await disk.backend.capabilities.leftovers!.sweep();

          expect(
            disk.disk.readPaths.where((p) => p.endsWith('.meta.json')),
            hasLength(4),
          );
          expect(
            disk.disk.readPaths.where((p) => p.endsWith('/.cellar/clock')),
            hasLength(1),
            reason: 'a sweep reads the clock once',
          );
          expect(await disk.files(), ['kept', 'kept.meta.json']);
        },
      );
    });
  });
}
