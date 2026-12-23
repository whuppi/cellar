/// `FileSystemOs.flush` on the real disk: each OS class flushes a file and a
/// folder at both levels, and a path that cannot be flushed throws a
/// `FileSystemException` that names it.
///
/// The Apple classes run on a macOS host only: their `fcntl` commands mean
/// something else elsewhere.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/ios/ios_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/macos/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';
import '../../harness/host_win32_calls.dart';

void registerFileSystemFlushTests() {
  group('FileSystemOs.flush on the real disk', () {
    late Directory dir;
    setUp(() async => dir = await makeTempDir('flush_'));
    tearDown(() => dir.delete(recursive: true));

    final apple = Platform.isMacOS;
    final classes =
        <String, ({FileSystemOs os, bool runs, bool flushesFolders})>{
          'currentFileSystemOs()': (
            os: currentFileSystemOs(),
            runs: true,
            flushesFolders: !Platform.isWindows,
          ),
          'LinuxFileSystemOs': (
            os: LinuxFileSystemOs(),
            runs: !Platform.isWindows,
            flushesFolders: true,
          ),
          'MacosFileSystemOs': (
            os: MacosFileSystemOs(),
            runs: apple,
            flushesFolders: true,
          ),
          'IosFileSystemOs': (
            os: IosFileSystemOs(),
            runs: apple,
            flushesFolders: true,
          ),
          'WindowsFileSystemOs': (
            os: WindowsFileSystemOs(calls: hostWin32Calls()),
            runs: true,
            flushesFolders: false,
          ),
        };

    for (final MapEntry(key: name, value: kind) in classes.entries) {
      group(name, () {
        for (final level in Durability.values) {
          test('flushes a file and a folder at $level', () async {
            final file = '${dir.path}/data';
            await File(file).writeAsBytes(Uint8List.fromList([1, 2, 3]));
            await kind.os.flush(
              files: [file],
              folders: [dir.path],
              level: level,
            );
            expect(await File(file).readAsBytes(), [1, 2, 3]);
          }, skip: kind.runs ? false : 'needs another host OS');

          test('flushes nothing when given nothing at $level', () async {
            await kind.os.flush(files: [], folders: [], level: level);
          }, skip: kind.runs ? false : 'needs another host OS');

          test('a folder flush is a no-op at $level where the OS has none: a '
              'folder that is not there is not an error', () async {
            final missing = '${dir.path}/missing';
            await kind.os.flush(files: [], folders: [missing], level: level);
          }, skip: kind.flushesFolders ? 'this OS flushes folders' : false);
        }

        test('throws for a file that is not there, and names it', () async {
          final missing = '${dir.path}/missing';
          await expectLater(
            kind.os.flush(
              files: [missing],
              folders: [],
              level: Durability.relaxed,
            ),
            throwsA(
              isA<FileSystemException>().having((e) => e.path, 'path', missing),
            ),
          );
        }, skip: kind.runs ? false : 'needs another host OS');

        test('throws for a folder that is not there, and names it', () async {
          final missing = '${dir.path}/missing';
          await expectLater(
            kind.os.flush(
              files: [],
              folders: [missing],
              level: Durability.strict,
            ),
            throwsA(
              isA<FileSystemException>().having((e) => e.path, 'path', missing),
            ),
          );
        }, skip: kind.runs && kind.flushesFolders ? false : 'no folder flush');
      });
    }

    test('a POSIX failure names the call and the path', () async {
      final missing = '${dir.path}/missing';
      await expectLater(
        LinuxFileSystemOs().flush(
          files: [missing],
          folders: [],
          level: Durability.relaxed,
        ),
        throwsA(
          isA<FileSystemException>()
              .having((e) => e.message, 'message', 'open failed')
              .having((e) => e.path, 'path', missing),
        ),
      );
    }, skip: Platform.isWindows ? 'POSIX only' : false);

    test(
      'createFolder reports the folders it created, outermost first',
      () async {
        final os = LinuxFileSystemOs();
        final deep = '${dir.path}/a/b/c';
        expect(await os.createFolder(deep), [
          '${dir.path}/a',
          '${dir.path}/a/b',
          deep,
        ]);
        expect(await os.createFolder(deep), isEmpty);
        expect(await os.createFolder('${dir.path}/a/b/d'), [
          '${dir.path}/a/b/d',
        ]);
      },
      skip: Platform.isWindows ? 'POSIX separators' : false,
    );
  });
}
