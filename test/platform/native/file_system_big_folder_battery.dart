/// What listing one folder of 20,000 objects costs a real folder: a page reads
/// the folder once, and a whole walk reads it once. It runs on the real folder
/// stack only. The volatile file system copies its tree on every mutation, so
/// 20,000 writes there are quadratic and take minutes.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/posix_file_system_os.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/windows_file_system_os.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:test/test.dart';

import '../../harness/timeouts.dart';

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

/// The port of this system, counting each folder it lists. The counts are the
/// same on every operating system: the listing is the port's own call.
abstract interface class _CountingOs implements FileSystemOs {
  factory _CountingOs() =>
      Platform.isWindows ? _WindowsCountingOs() : _PosixCountingOs();

  List<String> get listed;
}

mixin _CountsFolders on FileSystemOs {
  final List<String> listed = [];

  @override
  Stream<FolderEntry> listFolder(String path, {required bool recursive}) {
    listed.add(path);
    return super.listFolder(path, recursive: recursive);
  }
}

final class _PosixCountingOs extends PosixFileSystemOs
    with _CountsFolders
    implements _CountingOs {}

final class _WindowsCountingOs extends WindowsFileSystemOs
    with _CountsFolders
    implements _CountingOs {}

void registerFileSystemBigFolderTests() {
  group('one folder of 20,000 objects on a real folder', () {
    test(
      'listPage reads it once per page, and a whole walk of it reads it once',
      () async {
        final root = await Directory.systemTemp.createTemp('cellar_big_');
        addTearDown(() => root.delete(recursive: true));
        final os = _CountingOs();
        final backend = fileSystemBackendWithSeams(root.path, os: os);
        addTearDown(backend.dispose);
        // The writes are setup, not what this test measures: 32 at a time
        // keeps their flushes from taking most of the bound.
        for (var start = 0; start < 20000; start += 32) {
          await Future.wait([
            for (var i = start; i < start + 32; i++)
              backend.write('big/${i.toString().padLeft(5, '0')}', _bytes('x')),
          ]);
        }
        // The port names a folder with its trailing separator.
        bool isBig(String path) => path.replaceAll(r'\', '/').endsWith('/big/');

        os.listed.clear();
        var pages = 0;
        String? cursor;
        do {
          final page = await backend.listPage(
            'big/',
            cursor: cursor,
            limit: 256,
          );
          cursor = page.cursor;
          pages++;
        } while (cursor != null);
        // 20,000 = 78 * 256 + 32: 79 pages. A page is one read of the folder.
        expect(pages, 79);
        expect(
          os.listed.where(isBig),
          hasLength(pages),
          reason: 'listPage reads the folder once per page',
        );

        os.listed.clear();
        final infos = await StorageScope(backend).list('big/');
        expect(infos, hasLength(20000));
        expect(
          os.listed.where(isBig),
          hasLength(1),
          reason: 'a whole walk reads the folder once',
        );
      },
      timeout: t(60),
    );
  });
}
