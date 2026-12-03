/// A move on the filesystem is a rename of the body: what it costs the disk,
/// and what it leaves behind.
library;

import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart' show StorageScope, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

/// A disk that records the calls a move is made of.
class CountingDisk extends VolatileFileSystem {
  int copies = 0;
  final List<String> flushedFiles = [];
  final List<({String from, String to})> renames = [];

  @override
  Future<void> copyFile(String fromPath, String toPath) {
    copies++;
    return super.copyFile(fromPath, toPath);
  }

  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) {
    flushedFiles.addAll(files);
    return super.flush(files: files, folders: folders, level: level);
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) {
    renames.add((from: fromPath, to: toPath));
    return super.renameOver(fromPath, toPath);
  }

  void resetRecords() {
    copies = 0;
    flushedFiles.clear();
    renames.clear();
    resetCounts();
  }
}

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

bool isSidecarPath(String path) => path.contains('.meta.json');

void main() {
  group('the cost of a move', () {
    late CountingDisk disk;
    late StorageScope scope;
    setUp(() {
      disk = CountingDisk();
      scope = StorageScope(FileSystemBackend('/store', os: disk));
    });

    test('an object with metadata reads, copies and flushes no body, and '
        'renames one body once', () async {
      await scope.write(
        'src',
        bytes('payload'),
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      disk.resetRecords();

      await scope.move('src', 'dst');

      expect(disk.calls['openRead'] ?? 0, 0, reason: 'openRead');
      expect(disk.copies, 0, reason: 'copyFile');
      expect(
        disk.flushedFiles.where((p) => !isSidecarPath(p)),
        isEmpty,
        reason: 'flush of a body file',
      );
      expect(
        disk.renames.where((r) => !isSidecarPath(r.from)),
        hasLength(1),
        reason: 'renames of a body',
      );
    });
  });
}
