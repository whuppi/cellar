/// An encrypted streamed write is one commit, over a real folder.
library;

import 'dart:io';

import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../batteries/encrypted_one_commit_battery.dart';
import '../../harness/temp_dir.dart';

void registerFileSystemEncryptedOneCommitTests() {
  group('an encrypted write is one commit on the filesystem', () {
    late Directory tempRoot;
    var counter = 0;
    setUpAll(() async => tempRoot = await makeTempDir('one_commit_fs_'));
    tearDownAll(() async {
      try {
        await tempRoot.delete(recursive: true);
      } on FileSystemException {
        // A failed delete is ignored: the folder is left in the temp area.
      }
    });

    runEncryptedOneCommitBattery('FileSystemBackend over a folder', () {
      final files = FileSystemBackend('${tempRoot.path}/${counter++}');
      return (store: files, close: files.dispose);
    });
  });
}
