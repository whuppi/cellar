/// The file-system door refuses a changing call whose path the file-system spec
/// does not list, or whose path lies outside the base folder, before the call
/// reaches the disk. Driven directly, since a backend never names a foreign path.
library;

import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/format/record_check.dart' show FormatSpecViolation;
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

void registerFileSystemDoorTests() {
  group('the file-system door', () {
    test('writing .cellar/stray through the door throws before the disk', () {
      final disk = VolatileFileSystem();
      final door = SpecCheckedFileSystemOs(disk, base: '/store');
      expect(
        () => door.writeFile('/store/.cellar/stray', Uint8List(1)),
        throwsA(
          isA<FormatSpecViolation>().having(
            (e) => e.problems.join(),
            'problems',
            contains('writeFile changes .cellar/stray'),
          ),
        ),
      );
    });

    test('deleting a foreign name through the door throws', () {
      final disk = VolatileFileSystem();
      final door = SpecCheckedFileSystemOs(disk, base: '/store');
      expect(
        () => door.deleteFile('/store/.cellar/stray'),
        throwsA(isA<FormatSpecViolation>()),
      );
    });

    test('a path outside the base folder throws', () {
      final disk = VolatileFileSystem();
      final door = SpecCheckedFileSystemOs(disk, base: '/store');
      expect(
        () => door.writeFile('/elsewhere/a', Uint8List(1)),
        throwsA(isA<FormatSpecViolation>()),
      );
    });
  });
}
