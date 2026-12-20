/// A write temp that a crash left behind goes by the sweep when its owner's
/// lock is free, and stays while its owner lives.
library;

import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

void registerFileSystemWriteTempTests() {
  group('the write temp sweep', () {
    test('a write temp of a dead owner goes, one of a live owner and a user '
        'file stay', () async {
      final disk = VolatileFileSystem();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      const suffix = FileSystemBackend.writeTempSuffix;
      const dead = '0123456789abcdef';
      const live = 'fedcba9876543210';

      await disk.createFolder('/store/sub');
      await disk.writeFile(
        '/store/sub/a$suffix${dead}1111111111111111',
        bytes('x'),
      );
      await disk.writeFile(
        '/store/b$suffix${dead}2222222222222222',
        bytes('y'),
      );
      await disk.writeFile('/store/user', bytes('z'));
      await disk.writeFile(
        '/store/sub/c$suffix${live}3333333333333333',
        bytes('w'),
      );
      final lock = await disk.lockFile('/store/.cellar/owners/$live');
      addTearDown(lock.release);

      await backend.capabilities.leftovers!.sweep();

      expect(
        await disk.fileExists('/store/sub/a$suffix${dead}1111111111111111'),
        isFalse,
      );
      expect(
        await disk.fileExists('/store/b$suffix${dead}2222222222222222'),
        isFalse,
      );
      expect(
        await disk.fileExists('/store/sub/c$suffix${live}3333333333333333'),
        isTrue,
      );
      expect(await disk.fileExists('/store/user'), isTrue);
    });

    test('sweeping a store that does not exist yet does nothing', () async {
      final disk = VolatileFileSystem();
      await fileSystemBackendWithSeams(
        '/store',
        os: disk,
      ).capabilities.leftovers!.sweep();
      expect(disk.mutations, 0);
    });
  });
}
