/// A copy whose source is committed while its body is copied gives a
/// destination of one version: the bytes and the metadata of one commit.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

const _root = '/s';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// A disk that runs [beforeCopy] once, just before its first file copy.
final class _CommitBeforeCopy extends VolatileFileSystem {
  _CommitBeforeCopy() : super(now: () => DateTime.utc(2026));

  Future<void> Function()? beforeCopy;

  @override
  Future<void> copyFile(String fromPath, String toPath) async {
    final hook = beforeCopy;
    beforeCopy = null;
    if (hook != null) await hook();
    return super.copyFile(fromPath, toPath);
  }
}

void registerFileSystemCopyTests() {
  test(
    'a copy whose source is committed during its body copy gives a destination '
    'of one version',
    () async {
      final disk = _CommitBeforeCopy();
      final backend = fileSystemBackendWithSeams(_root, os: disk);
      final other = fileSystemBackendWithSeams(_root, os: disk);
      addTearDown(backend.dispose);
      addTearDown(other.dispose);

      await backend.write(
        'src',
        _bytes('old'),
        const WriteOptions(contentType: 'v/1', metadata: {'v': '1'}),
      );
      disk.beforeCopy = () => other.write(
        'src',
        _bytes('new'),
        const WriteOptions(contentType: 'v/2', metadata: {'v': '2'}),
      );

      await backend.copy('src', 'dst');

      final head = (await backend.head('dst'))!;
      final bytes = await backend.read('dst');
      final text = utf8.decode(bytes);
      final oldVersion = text == 'old' && head.metadata['v'] == '1';
      final newVersion = text == 'new' && head.metadata['v'] == '2';
      expect(
        oldVersion || newVersion,
        isTrue,
        reason:
            'the destination mixes two commits: bytes $text '
            'with metadata ${head.metadata}',
      );
    },
  );
}
