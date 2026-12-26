// Laws of plan A8, group 2: liveness is a held lock, never an age. An instance
// holds a lock on its own file for its life; a sweep removes what an owner
// left only when the owner's lock is free, whatever the clock says.

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/handle_path.dart';
import '../../harness/step_log.dart';
import '../../harness/volatile_file_system.dart';

Uint8List _text(String s) => Uint8List.fromList(s.codeUnits);

void registerFileSystemLivenessTests() {
  group('A8 group 2: liveness is a held lock, never an age', () {
    test('a stream paused while another instance sweeps a year ahead keeps its '
        'temp, and its write commits', () async {
      var clock = DateTime.utc(2026, 12, 16);
      final d = VolatileFileSystem(now: () => clock);
      final writer = fileSystemBackendWithSeams('/s', os: d);
      final tempSeen = Completer<void>();
      d.onOpenWrite = (path) {
        if (path.contains(FileSystemBackend.writeTempSuffix) &&
            !tempSeen.isCompleted) {
          tempSeen.complete();
        }
      };
      final pausedStream = StreamController<List<int>>();
      final write = writer.writeStream('k', pausedStream.stream);
      pausedStream.add(_text('aaaa'));
      await tempSeen.future.boundedStep(
        const Duration(seconds: 5),
        'the paused write opens its temp',
      );
      expect(
        await _temps(d),
        hasLength(1),
        reason: 'the paused write has its temp',
      );

      clock = DateTime.utc(2027, 12, 16);
      await fileSystemBackendWithSeams(
        '/s',
        os: d,
      ).capabilities.leftovers!.sweep();
      expect(await _temps(d), hasLength(1), reason: 'the owner is alive');

      await pausedStream.close();
      await write;
      expect(String.fromCharCodes(await writer.read('k')), 'aaaa');
    });

    test('a materialized handle held while another instance sweeps a year '
        'ahead still names a file', () async {
      var clock = DateTime.utc(2026, 12, 16);
      final d = VolatileFileSystem(now: () => clock);
      final holder = fileSystemBackendWithSeams('/s', os: d);
      await holder.write('k', _text('held'));
      final handle = await holder.capabilities.materializer!.materialize('k');

      clock = DateTime.utc(2027, 12, 16);
      await fileSystemBackendWithSeams(
        '/s',
        os: d,
      ).capabilities.leftovers!.sweep();

      expect(
        await d.fileExists(handle.path),
        isTrue,
        reason: 'the handle of a live instance is not swept',
      );
      await handle.dispose();
    });

    test(
      'a dead owner\'s leftovers go at the next sweep with the clock frozen',
      () async {
        final now = DateTime.utc(2026, 12, 16);
        final d = VolatileFileSystem(now: () => now);
        await d.createFolder('/s');
        await d.createFolder('/s/.cellar');
        await d.createFolder('/s/.cellar/owners');
        // A temp of an instance that is gone: its owner file is there and its
        // lock is free. The clock says it was written this instant, so no age
        // can remove it.
        await d.writeFile('/s/.cellar/owners/0123456789abcdef', Uint8List(0));
        await d.writeFile(
          '/s/k.cellar_write.0123456789abcdef0123456789abcdef',
          _text('half'),
        );
        await fileSystemBackendWithSeams(
          '/s',
          os: d,
        ).capabilities.leftovers!.sweep();
        expect(
          await _temps(d),
          isEmpty,
          reason: 'the owner is dead, so its leftover goes whatever its age',
        );
      },
    );

    test('with locks unsupported, a clock set forward sweeps no live instance '
        'during a run, and the next open removes its folder', () async {
      var clock = DateTime.utc(2026, 12, 16);
      final d = VolatileFileSystem(now: () => clock)..lockSupported = false;
      // The sweeping backend opens first: the opening removes other instances'
      // folders where locks are unsupported, so the folder is planted after it.
      final sweeper = fileSystemBackendWithSeams('/s', os: d);
      await sweeper.exists('nothing');
      final holder = fileSystemBackendWithSeams('/s', os: d);
      await holder.write('k', _text('held'));
      final handle = await holder.capabilities.materializer!.materialize('k');
      final folder = handle.path.substring(0, handle.path.lastIndexOf('/0/'));

      clock = DateTime.utc(2027, 12, 16);
      await sweeper.capabilities.leftovers!.sweep();
      expect(
        await d.folderExists(folder),
        isTrue,
        reason: 'no lock proves the instance gone, so the sweep leaves it',
      );

      final next = fileSystemBackendWithSeams('/s', os: d);
      await next.exists('k');
      expect(
        await d.folderExists(folder),
        isFalse,
        reason: 'the opening step removes every other instance\'s leftovers',
      );
      await handle.dispose();
    });
  });
}

/// The temps of the folder `/s`; none while the folder does not exist yet.
Future<List<String>> _temps(VolatileFileSystem d) async {
  if (!await d.folderExists('/s')) return [];
  return [
    await for (final entry in d.listFolder('/s', recursive: false))
      if (entry.isFile && entry.path.contains('.cellar_write.')) entry.path,
  ];
}
