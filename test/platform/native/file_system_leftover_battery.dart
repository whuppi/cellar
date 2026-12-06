/// What a crash leaves in a key's folder (a metadata file whose object is gone,
/// a write temp of a dead process) never blocks a key for ever: once it is a
/// day old, a write of the key and the sweep remove it, and until then the
/// error says which file stands in the way.
library;

import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart'
    show KeyConflictError, WriteError, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/backends/file_system/sidecar.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

const sidecar = 'x.meta.json';

/// A sidecar as cellar writes one.
final sidecarContent = Uint8List.fromList(
  const Sidecar(
    current: SidecarEntry(contentType: 'c/t', metadata: {'m': '1'}),
  ).encode(),
);
const writeTemp = 'x${FileSystemBackend.writeTempSuffix}0123456789abcdef';

void registerFileSystemLeftoverTests() {
  group('leftovers of a crash on the filesystem', () {
    late DateTime clock;
    late VolatileFileSystem disk;
    late FileSystemBackend backend;

    setUp(() {
      clock = DateTime.now();
      disk = VolatileFileSystem(now: () => clock);
      backend = FileSystemBackend('/s', os: disk);
    });

    /// Plants [name] under the folder `/s/a`, [age] old, holding [content].
    Future<void> plant(String name, Duration age, Uint8List content) async {
      final now = DateTime.now();
      clock = now.subtract(age);
      await disk.createFolder('/s/a');
      await disk.writeFile('/s/a/$name', content);
      clock = now;
    }

    Future<List<String>> files() async => [
      await for (final entry in disk.listFolder('/s', recursive: true))
        if (entry.isFile && !entry.path.startsWith('/s/.cellar/')) entry.path,
    ]..sort();

    const old = Duration(days: 3);
    const young = Duration(hours: 1);

    for (final (kind, name, content) in [
      ('a metadata file with no object', sidecar, sidecarContent),
      ('a write temp', writeTemp, bytes('left')),
    ]) {
      group('$kind in the folder of a key', () {
        test(
          'that is over a day old is removed by a write of the key',
          () async {
            await plant(name, old, content);
            await backend.write('a', bytes('object'));
            expect(await files(), ['/s/a']);
            expect(await backend.read('a'), bytes('object'));
          },
        );

        test('that is under a day old stops the write, and the error names '
            'the file', () async {
          await plant(name, young, content);
          Object? error;
          try {
            await backend.write('a', bytes('object'));
          } on WriteError catch (e) {
            error = e;
          }
          expect(error, isA<WriteError>());
          final cause = (error! as WriteError).cause;
          expect(cause, isA<FileSystemException>());
          expect(cause.toString(), contains('/s/a/$name'));
          expect(await files(), ['/s/a/$name']);
        });
      });
    }

    test('a metadata file beside an object is no leftover, and the folder of '
        'an object is still a key conflict', () async {
      await backend.write(
        'a/x',
        bytes('x'),
        const WriteOptions(contentType: 'c'),
      );
      clock = DateTime.now().add(const Duration(days: 30));
      await expectLater(
        backend.write('a', bytes('object')),
        throwsA(isA<KeyConflictError>()),
      );
      expect(await files(), ['/s/a/x', '/s/a/x.meta.json']);
    });

    group('the sweep', () {
      test('removes a metadata file with no object once it is a day old, and '
          'no sooner', () async {
        await disk.createFolder('/s/old');
        clock = DateTime.now().subtract(old);
        await disk.writeFile('/s/old/gone.meta.json', sidecarContent);
        clock = DateTime.now().subtract(young);
        await disk.writeFile('/s/young.meta.json', sidecarContent);
        clock = DateTime.now();

        await backend.sweepTombstones();

        expect(await files(), ['/s/young.meta.json']);
      });

      test('never touches a metadata file whose object is there, whatever its '
          'age', () async {
        clock = DateTime.now().subtract(const Duration(days: 400));
        await backend.write(
          'kept',
          bytes('object'),
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        clock = DateTime.now();

        await backend.sweepTombstones();

        expect(await files(), ['/s/kept', '/s/kept.meta.json']);
        expect((await backend.head('kept'))!.metadata, {'m': '1'});
      });
    });
  });
}
