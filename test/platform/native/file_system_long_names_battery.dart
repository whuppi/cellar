/// A key whose name is long still fits the disk: its body, its sidecar, its
/// write temps and its Windows tombstone each stay within 255 bytes of one
/// name, since a disk refuses a longer one.
library;

import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';
import '../../harness/host_win32_calls.dart';

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

/// A disk that records the path of every file written, so a temp's name can be
/// read after the write.
final class _RecordingDisk extends VolatileFileSystem {
  final List<String> written = [];

  @override
  Future<void> writeFile(String path, Uint8List bytes) {
    written.add(path);
    return super.writeFile(path, bytes);
  }
}

void registerFileSystemLongNamesTests() {
  group('a key of a long name on a disk that refuses 255 bytes', () {
    const lengths = [199, 200, 235, 245, 300, 482];

    for (final length in lengths) {
      final key = 'a' * length;

      test('write, writeStream, copy, move, replaceMetadata and delete of '
          'a $length-character key', () async {
        final disk = VolatileFileSystem();
        final backend = fileSystemBackendWithSeams('/store', os: disk);

        await backend.write('src', _bytes('short'));
        await backend.write(key, _bytes('body'));
        expect(await backend.read(key), _bytes('body'));

        await backend.writeStream(
          key,
          Stream.value(_bytes('streamed').toList()),
        );
        expect(await backend.read(key), _bytes('streamed'));

        await backend.replaceMetadata(key, contentType: 'text/plain');
        expect((await backend.head(key))!.contentType, 'text/plain');

        await backend.delete(key);
        expect(await backend.exists(key), isFalse);

        await backend.copy('src', key);
        expect(await backend.read(key), _bytes('short'));
        await backend.delete(key);

        await backend.capabilities.mover!.move('src', key);
        expect(await backend.read(key), _bytes('short'));
        await backend.delete(key);
        expect(await backend.exists(key), isFalse);
      });
    }

    test('the write temps of a commit are named by their marker and the '
        'owner alone, in the folder of the object', () async {
      final disk = _RecordingDisk();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      final key = 'a' * 200;

      await backend.write(key, _bytes('x'));

      final temps = disk.written
          .where((path) => path.contains(FileSystemBackend.writeTempSuffix))
          .toList();
      expect(temps, hasLength(greaterThanOrEqualTo(2)));
      final pattern = RegExp(r'^\.cellar_write\.[0-9a-f]{32}$');
      for (final temp in temps) {
        expect(temp.substring(0, temp.lastIndexOf('/')), '/store');
        expect(
          pattern.hasMatch(temp.substring(temp.lastIndexOf('/') + 1)),
          isTrue,
          reason: 'the temp $temp carries the object\'s name',
        );
      }
      expect(temps.toSet(), hasLength(temps.length));
    });

    test('a Windows tombstone of a long name fits 255 bytes and stays in the '
        'folder of the file', () {
      final tombstone = WindowsFileSystemOs(calls: hostWin32Calls())
          .tombstonePath('/store/${'a' * 245}');
      final slash = tombstone.lastIndexOf('/');
      expect(tombstone.substring(0, slash), '/store');
      final name = tombstone.substring(slash + 1);
      expect(name.length, lessThanOrEqualTo(255));
      expect(name, startsWith(FileSystemBackend.tombstoneSuffix));
    });
  });
}
