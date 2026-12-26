/// What this build does with stores of 1.0.0 whose keys meet cellar's own names
/// (test/harness/reserved_stores_1_0.dart). The tests named "today" state what
/// holds now for keys with a segment that starts with a dot, not what must
/// hold: a rule for such keys changes them.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/reserved_stores_1_0.dart';
import '../../harness/volatile_file_system.dart';

const _root = '/store';

void registerFormat1ReservedNamesTests() {
  group('a 1.0.0 store with keys that meet cellar\'s own names', () {
    late DateTime clock;
    late VolatileFileSystem disk;

    /// Puts the files of the store [name] on a new disk.
    Future<Map<String, String>> put(String name) async {
      clock = DateTime.utc(2026, 3, 1);
      disk = VolatileFileSystem(now: () => clock);
      final files = reservedStores1_0[name]!;
      for (final MapEntry(key: path, value: text) in files.entries) {
        final full = '$_root/$path';
        await disk.createFolder(full.substring(0, full.lastIndexOf('/')));
        await disk.writeFile(full, Uint8List.fromList(utf8.encode(text)));
      }
      return files;
    }

    /// The files of [files] that are on the disk now, with their text.
    Future<Map<String, String>> left(Map<String, String> files) async => {
      for (final path in files.keys)
        if (await disk.fileExists('$_root/$path'))
          path: utf8.decode(await disk.readFile('$_root/$path')),
    };

    /// Opens the store three times, days apart, with the sweep of a run after
    /// each open, and a volume at `k` made and deleted. Answers the keys that
    /// every open listed.
    Future<List<String>> use() async {
      final seen = <List<String>>[];
      for (var i = 0; i < 3; i++) {
        final backend = fileSystemBackendWithSeams(_root, os: disk);
        seen.add([for (final info in await listAll(backend, '')) info.key]);
        final host = backend.capabilities.volumes!;
        expect(await host.keys(''), isEmpty);
        clock = clock.add(const Duration(days: 3));
        await backend.capabilities.leftovers!.sweep(deletionNow: clock);
        await host.create('k');
        await host.delete('k');
        expect(await host.keys(''), isEmpty);
        await backend.dispose();
      }
      expect(seen[1], seen[0]);
      expect(seen[2], seen[0]);
      return seen[0];
    }

    for (final locks in [true, false]) {
      final where = locks ? '' : ', with no file locks';

      test('keys that only resemble them are listed and keep their files'
          '$where', () async {
        final files = await put('resembling');
        disk.lockSupported = locks;
        expect(await use(), [
          'k/data/f',
          'k/made',
          'staging/x',
          'trash/x',
          'volumes/a',
        ]);
        expect(await left(files), files);
      });

      test('an object inside a folder named as a volume survives every open, '
          'every sweep and a delete of the volume, with its metadata'
          '$where', () async {
        final files = await put('insideVolumes');
        disk.lockSupported = locks;
        await use();
        expect(await left(files), files);
      });

      test('today: an object under a folder data in a folder named as a volume '
          'cannot be told from an engine\'s, and goes$where', () async {
        final files = await put('likeAnEngine');
        disk.lockSupported = locks;
        await use();
        expect(await left(files), isEmpty);
      });
    }

    for (final name in ['dotSegment', 'insideVolumes', 'elsewhere']) {
      test('today: $name, a key with a segment that starts with a dot is not '
          'listed, and its files stay', () async {
        final files = await put(name);
        expect(await use(), isEmpty);
        expect(await left(files), files);
      });
    }
  });
}
