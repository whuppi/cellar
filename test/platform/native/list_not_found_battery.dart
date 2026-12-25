/// Holds the default listing to what the system says: a "not found" error from
/// a folder that is there is passed on, and only a folder that is gone is
/// passed over.
library;

import 'dart:io';

import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:test/test.dart';

import '../../harness/host_win32_calls.dart';
import '../../harness/temp_dir.dart';

/// Registers the listing tests: a seam makes the system answer "not found" for
/// a folder that is there, and for one that is gone.
void registerListNotFoundTests() {
  group('a tombstone a store left, on this system', () {
    test('is swept by the sweep of the shared port', () async {
      final root = await makeTempDir('cellar_tombstone_');
      try {
        final folder = '${root.path}/store/sub';
        Directory(folder).createSync(recursive: true);
        final leftover = File('$folder/a.cellar_tombstone.0123456789abcdef');
        leftover.writeAsBytesSync(const [1]);
        final keeper = File('$folder/a');
        keeper.writeAsBytesSync(const [2]);
        final store = '${root.path}/store';
        final os = SpecCheckedFileSystemOs(LinuxFileSystemOs(), base: store);
        await os.sweepTombstones(store, isTombstone: os.isTombstone);
        expect(leftover.existsSync(), isFalse, reason: 'swept');
        expect(keeper.existsSync(), isTrue, reason: 'a key is kept');
      } finally {
        root.deleteSync(recursive: true);
      }
    });
  });

  group('a listing the system answers "not found" for', () {
    late Directory root;
    setUp(() async {
      root = await makeTempDir('cellar_list_missing_');
    });
    tearDown(() async {
      if (root.existsSync()) await root.delete(recursive: true);
    });

    test('a folder that is there is an error, not an empty listing', () async {
      final folder = '${root.path}/there';
      Directory(folder).createSync();
      final os = LinuxFileSystemOs()
        ..listSourceForTesting = (path, {required recursive}) =>
            Stream<FileSystemEntity>.error(
              PathNotFoundException(path, const OSError('not found')),
            );
      await expectLater(
        os.listFolder(folder, recursive: false).toList(),
        throwsA(isA<PathNotFoundException>()),
      );
    });

    test(
      'a Windows error that names the folder with a trailing \\* is still an '
      'error for a folder that is there',
      () async {
        final folder = '${root.path}/there';
        Directory(folder).createSync();
        final os = WindowsFileSystemOs(calls: hostWin32Calls())
          ..listSourceForTesting = (path, {required recursive}) =>
              Stream<FileSystemEntity>.error(
                PathNotFoundException('$folder\\*', const OSError('not found')),
              );
        await expectLater(
          os.listFolder(folder, recursive: false).toList(),
          throwsA(isA<PathNotFoundException>()),
        );
      },
    );

    test('a folder that is gone is an empty listing', () async {
      final folder = '${root.path}/gone';
      final os = LinuxFileSystemOs()
        ..listSourceForTesting = (path, {required recursive}) =>
            Stream<FileSystemEntity>.error(
              PathNotFoundException(path, const OSError('not found')),
            );
      expect(await os.listFolder(folder, recursive: false).toList(), isEmpty);
    });
  });
}
