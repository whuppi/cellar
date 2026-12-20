/// What a crash leaves in a key's folder (a metadata file whose object is gone,
/// a write temp of a dead process) never blocks a key for ever: a lock proves
/// it dead, and then a write of the key and the sweep remove it. A temp of a
/// live writer stops the write, and the error says which file stands in the
/// way.
library;

import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/backend.dart'
    show KeyConflictError, WriteError, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/backends/file_system/sidecar.dart';
import 'package:cellar/src/core/key_hash.dart';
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
      backend = fileSystemBackendWithSeams('/s', os: disk);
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

    const young = Duration(hours: 1);

    for (final (kind, name, content) in [
      ('a metadata file with no object', sidecar, sidecarContent),
      ('a write temp', writeTemp, bytes('left')),
    ]) {
      group('$kind in the folder of a key', () {
        test('goes at a write of the key', () async {
          await plant(name, young, content);
          await backend.write('a', bytes('object'));
          // The write clears the folder with the leftover in it, and makes
          // the key's body and its own sidecar (every object has one).
          expect(await files(), ['/s/a', '/s/a.meta.json']);
          expect(await backend.read('a'), bytes('object'));
        });
      });
    }

    test('a write temp of a live writer stops the write, and the error names '
        'the file', () async {
      const owner = 'aaaaaaaaaaaaaaaa';
      final name =
          'x${FileSystemBackend.writeTempSuffix}'
          '${owner}0123456789abcdef';
      await plant(name, young, bytes('left'));
      final lock = await disk.lockFile('/s/.cellar/owners/$owner');
      addTearDown(lock.release);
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
      test('removes a metadata file with no object whose key\'s stripe lock '
          'is free, and keeps one whose stripe lock is held', () async {
        await disk.createFolder('/s/gone');
        await disk.writeFile('/s/gone.meta.json', sidecarContent);
        await disk.writeFile('/s/busy.meta.json', sidecarContent);
        final stripe = keyHash('busy') & 15;
        final lock = await disk.lockFile(
          '/s/.cellar/locks/${stripe.toRadixString(16)}',
        );
        addTearDown(lock.release);

        await backend.capabilities.leftovers!.sweep();

        expect(await files(), ['/s/busy.meta.json']);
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

        await backend.capabilities.leftovers!.sweep();

        expect(await files(), ['/s/kept', '/s/kept.meta.json']);
        expect((await backend.head('kept'))!.metadata, {'m': '1'});
      });

      test('with locks unsupported, a run sweep removes no temp, and the '
          'opening step removes it', () async {
        final bare = VolatileFileSystem()..lockSupported = false;
        await bare.createFolder('/s');
        const temp = '/s/x.cellar_write.0123456789abcdef';
        await bare.writeFile(temp, bytes('half'));
        final direct = fileSystemBackendWithSeams('/s', os: bare);

        await direct.capabilities.leftovers!.sweep();
        expect(await bare.fileExists(temp), isTrue);

        await direct.exists('nothing');
        expect(await bare.fileExists(temp), isFalse);
      });
    });

    test('a backend used directly removes a dead instance\'s leftover before '
        'its first operation returns', () async {
      final old = DateTime.utc(2026, 12, 16).subtract(const Duration(days: 3));
      var clock = old;
      final disk = VolatileFileSystem(now: () => clock);
      await disk.createFolder('/s');
      const temp = '/s/x.cellar_write.0123456789abcdef';
      await disk.writeFile(temp, bytes('half'));
      clock = DateTime.utc(2026, 12, 16);

      final direct = fileSystemBackendWithSeams('/s', os: disk);
      await direct.exists('nothing');

      expect(await disk.fileExists(temp), isFalse);
    });
  });
}
