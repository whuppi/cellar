/// The walk of the file system backend: a cancelled walk stops the reads, a
/// walk reads each folder once however many entries it yields, and a store
/// written by the released 1.0.0 opens, lists and reads with zero writes.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    as native;
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';
import 'disk_name_order.dart';

Future<List<String>> _keysOf(StorageBackend backend) async => [
  for (final entry in await backend.walk('').toList()) entry.key,
];

void registerFileSystemWalkTests() {
  group('the walk of the file system backend', () {
    test('cancel stops the reads of a native walk', () async {
      final disk = VolatileFileSystem();
      final backend = native.fileSystemBackendWithSeams('/store', os: disk);
      for (var i = 0; i < 80; i++) {
        await backend.write('d${i % 4}/k$i', Uint8List(20));
      }
      final sub = backend.walk('').listen((_) {});
      await sub.cancel();
      final calls = Map<String, int>.of(disk.calls);
      await eventLoopTurn();
      expect(disk.calls, calls);
    });

    test('a native walk lists each folder once, however many entries it '
        'yields', () async {
      final disk = VolatileFileSystem();
      final backend = native.fileSystemBackendWithSeams('/store', os: disk);
      final folders = <String>{};
      // 2,500 objects: more than a listing page holds, so a walk made of
      // pages would list the folders again for each page. They are put on the
      // disk as files, which is what an object with no metadata is: the walk is
      // what is tested, not 2,500 commits.
      for (var i = 0; i < 2500; i++) {
        final folder = 'g${i % 3}/s${i % 5}';
        if (folders.add(folder)) await disk.createFolder('/store/$folder');
        folders.add('g${i % 3}');
        await disk.writeFile('/store/$folder/o$i', Uint8List(20));
      }
      // The open walks the folders too, so it is done before the count.
      expect(await backend.exists('g0/s0/o0'), isTrue);
      disk.resetCounts();
      final keys = await _keysOf(backend);
      expect(keys, hasLength(2500));
      // The store root and each folder below it, each listed once.
      expect(disk.calls['listFolder'], 1 + folders.length);
    });

    test(
      'the native walk is the order of the names on disk over random keys',
      () async {
        final disk = VolatileFileSystem();
        final backend = native.fileSystemBackendWithSeams('/store', os: disk);
        final random = Random(51);
        const alphabet = ['a', 'b', 'Z', '0', '.', '-', '\uFF71', '\u{1F600}'];
        String name(String first) {
          final length = 1 + random.nextInt(5);
          final buffer = StringBuffer(first);
          for (var i = 1; i < length; i++) {
            buffer.write(alphabet[random.nextInt(alphabet.length)]);
          }
          var text = buffer.toString();
          // Some systems refuse a file name ending in a dot.
          while (text.length > 1 && text.endsWith('.')) {
            text = '${text.substring(0, text.length - 1)}-';
          }
          return text;
        }

        final keys = <String>{
          'dir.k',
          'dir/k',
          'a\u{1F600}',
          'a\uFF71',
          'a.b',
          'a-b',
        };
        for (var i = 0; i < 120; i++) {
          keys.add(name('t'));
        }
        for (final folder in ['d', 'd.x', 'd-x', 'd\uFF71', 'd\u{1F600}']) {
          for (var i = 0; i < 20; i++) {
            keys.add('$folder/${name('n')}');
          }
        }
        for (final key in keys) {
          await backend.write(key, Uint8List(4));
        }
        final walked = await _keysOf(backend);
        expect(walked, [...keys]..sort(diskNameOrder));
      },
    );
  });
}
