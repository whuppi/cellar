/// What a crash leaves in a key's folder (a metadata file whose object is gone,
/// a write temp of a dead process) never blocks a key for ever: a lock proves
/// it dead, and then a write of the key and the sweep remove it. A temp of a
/// live writer stops the write, and the error says which file stands in the
/// way.
library;

import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/backend.dart'
    show KeyConflictError, WriteError, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/format/sidecar.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart'
    show FolderEntry;
import 'package:cellar/src/foundation/key_hash.dart';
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

/// A disk that pauses one folder listing after yielding its entries, so a
/// test can land another operation between the listing and what follows.
final class _ListingPauseDisk extends VolatileFileSystem {
  _ListingPauseDisk({required this.pausePath, required this.pauseRecursive});

  final String pausePath;
  final bool pauseRecursive;
  bool _paused = false;
  final listed = Completer<void>();
  final release = Completer<void>();

  @override
  Stream<FolderEntry> listFolder(
    String path, {
    required bool recursive,
  }) async* {
    if (!_paused && path == pausePath && recursive == pauseRecursive) {
      _paused = true;
      final entries = await super
          .listFolder(path, recursive: recursive)
          .toList();
      for (final entry in entries) {
        yield entry;
      }
      listed.complete();
      await release.future;
      return;
    }
    yield* super.listFolder(path, recursive: recursive);
  }
}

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

      test('a commit landing after the sweep listed a lone sidecar keeps its '
          'metadata', () async {
        final pausing = _ListingPauseDisk(
          pausePath: '/s/soak',
          pauseRecursive: true,
        );
        final writer = fileSystemBackendWithSeams('/s', os: pausing);
        addTearDown(writer.dispose);
        await writer.exists('warm');
        final body = Uint8List.fromList(List.filled(91, 8));
        const options = WriteOptions(
          contentType: 'type/8',
          metadata: {'sig': '8', 'len': '91'},
        );
        await writer.write('soak/k1', body, options);
        // Leave the sidecar alone, as a crash between the two files can.
        await pausing.deleteFile('/s/soak/k1');

        final sweeper = fileSystemBackendWithSeams('/s', os: pausing);
        addTearDown(sweeper.dispose);
        final sweep = sweeper.capabilities.leftovers!.sweep();
        await pausing.listed.future;
        await writer.write('soak/k1', body, options);
        pausing.release.complete();
        await sweep;

        expect(await pausing.fileExists('/s/soak/k1.meta.json'), isTrue);
        final head = await writer.head('soak/k1');
        expect(head!.contentType, 'type/8');
        expect(head.metadata, {'sig': '8', 'len': '91'});
        expect(await writer.read('soak/k1'), body);
      });

      test('with locks unsupported, a run sweep removes no temp, and the '
          'opening step removes it', () async {
        final bare = VolatileFileSystem()..lockSupported = false;
        await bare.createFolder('/s');
        const temp = '/s/x.cellar_write.0123456789abcdef';
        final direct = fileSystemBackendWithSeams('/s', os: bare);
        // The backend opens first, so the opening's own sweep has run before the
        // temp exists: the run sweep below is the only one that can see it.
        await direct.exists('nothing');
        await bare.writeFile(temp, bytes('half'));

        await direct.capabilities.leftovers!.sweep();
        expect(await bare.fileExists(temp), isTrue);

        // A new open runs the opening step again, which removes the temp.
        final reopened = fileSystemBackendWithSeams('/s', os: bare);
        await reopened.exists('nothing');
        expect(await bare.fileExists(temp), isFalse);
      });

      test('on a fresh backend whose first call is sweep(), the opening has '
          'completed when sweep() returns', () async {
        final bare = VolatileFileSystem()..lockSupported = false;
        await bare.createFolder('/s');
        const temp = '/s/x.cellar_write.0123456789abcdef';
        await bare.writeFile(temp, bytes('half'));

        // Only the opening step removes this temp, where locks are unsupported.
        final fresh = fileSystemBackendWithSeams('/s', os: bare);
        await fresh.capabilities.leftovers!.sweep();
        expect(
          await bare.fileExists(temp),
          isFalse,
          reason: 'sweep() returned before the opening step had run',
        );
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
