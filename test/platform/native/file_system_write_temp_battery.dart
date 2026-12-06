/// A write temp that a crash left behind is removed by the sweep at open once
/// it is a day old, and never before.
library;

import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

void registerFileSystemWriteTempTests() {
  group('the write temp sweep', () {
    test('an old write temp goes, a fresh one and a user file stay', () async {
      var clock = DateTime.now().subtract(const Duration(days: 3));
      final disk = VolatileFileSystem(now: () => clock);
      final backend = FileSystemBackend('/store', os: disk);
      const suffix = FileSystemBackend.writeTempSuffix;

      await disk.createFolder('/store/sub');
      await disk.writeFile('/store/sub/a${suffix}0123456789abcdef', bytes('x'));
      await disk.writeFile('/store/b${suffix}fedcba9876543210', bytes('y'));
      await disk.writeFile('/store/user', bytes('z'));
      clock = DateTime.now().subtract(const Duration(hours: 1));
      await disk.writeFile('/store/sub/c${suffix}1111111111111111', bytes('w'));

      await backend.sweepTombstones();

      expect(
        await disk.fileExists('/store/sub/a${suffix}0123456789abcdef'),
        isFalse,
      );
      expect(
        await disk.fileExists('/store/b${suffix}fedcba9876543210'),
        isFalse,
      );
      expect(
        await disk.fileExists('/store/sub/c${suffix}1111111111111111'),
        isTrue,
      );
      expect(await disk.fileExists('/store/user'), isTrue);
    });

    test('sweeping a store that does not exist yet does nothing', () async {
      final disk = VolatileFileSystem();
      await FileSystemBackend('/store', os: disk).sweepTombstones();
      expect(disk.mutations, 0);
    });
  });
}
