/// Two instances on one folder where one of them meets a passing failure or
/// stands between two of its steps: what the other one wrote stays as it is.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show FileSystemException, OSError;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../../harness/holding_disk.dart';
import '../../harness/step_log.dart';
import '../../harness/volatile_file_system.dart';

const _bound = Duration(seconds: 4);
const _root = '/store';
const _ownerA = 'aaaaaaaaaaaaaaaa';
const _ownerB = 'bbbbbbbbbbbbbbbb';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

Future<void> _someTurns() async {
  for (var i = 0; i < 50; i++) {
    await eventLoopTurn();
  }
}

/// A disk that refuses to delete one path.
final class _KeepsOne extends VolatileFileSystem {
  String? kept;
  int refusals = 0;

  @override
  Future<void> deleteFile(String path) {
    if (path == kept) {
      refusals++;
      throw FileSystemException(
        'Cannot delete file',
        path,
        const OSError('Permission denied', 13),
      );
    }
    return super.deleteFile(path);
  }
}

/// A disk that lists every lock asked for.
final class _CountsLocks extends VolatileFileSystem {
  final List<String> asked = [];

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) {
    asked.add(path);
    return super.lockFile(path, wait: wait, shared: shared);
  }
}

void registerFileSystemNeighbourTests() {
  test('a mark a newer build writes while the first write of this one is about '
      'to rename its own stands', () async {
    final disk = HoldingDisk();
    final a = fileSystemBackendWithSeams(_root, os: disk, ownerId: _ownerA);
    final held = disk.holdNextRename((_, to) => to == '$_root/.cellar/format');
    final write = a.write('k', _bytes('one'));
    await held.reached.boundedStep(_bound, 'the mark reaches its rename');

    // A newer build writes its mark under the volume lock, after a look at the
    // mark that is there.
    const newer = '{"v":2,"born":2,"minor":5,"future":"keep"}';
    final planted = () async {
      final lock = await disk.lockFile('$_root/.cellar/locks/10');
      await disk.writeFile('$_root/.cellar/format', _bytes(newer));
      await lock.release();
    }();
    await _someTurns();
    held.release();
    await write.boundedStep(_bound, 'the write ends');
    await planted.boundedStep(_bound, 'the newer mark is written');

    expect(utf8.decode(await disk.readFile('$_root/.cellar/format')), newer);
  });

  test('a move in a store that lost its mark, with a clear asked for behind '
      'it, ends and marks the store', () async {
    final disk = HoldingDisk();
    final seed = fileSystemBackendWithSeams(_root, os: disk);
    await seed.write('k', _bytes('one'));
    await seed.dispose();
    await disk.deleteFile('$_root/.cellar/format');

    final a = fileSystemBackendWithSeams(_root, os: disk, ownerId: _ownerA);
    await a.head('k');
    // The move stands in its locks at the flush of the mark's temp.
    final held = disk.holdNextFlush(
      (files) => files.any((f) => f.contains('/.cellar/format.')),
    );
    final move = a.move('k', 'to');
    await held.reached.boundedStep(_bound, 'the move writes the mark');
    expect(disk.heldLockPaths, contains('$_root/.cellar/locks/10'));
    final clear = a.clear();
    await _someTurns();
    held.release();
    await move.boundedStep(_bound, 'the move ends');
    await clear.boundedStep(_bound, 'the clear ends');
    expect(await disk.fileExists('$_root/.cellar/format'), isTrue);
    expect(await a.exists('to'), isFalse);
  });

  test('a write to a marked store asks for no lock of the mark', () async {
    final disk = _CountsLocks();
    final a = fileSystemBackendWithSeams(_root, os: disk);
    await a.write('k', _bytes('one'));
    disk.asked.clear();
    for (var i = 0; i < 100; i++) {
      await a.write('k', _bytes('one'));
    }
    // One stripe and the commit counter for each write.
    expect(disk.asked, hasLength(200));
    expect(disk.asked, isNot(contains('$_root/.cellar/locks/10')));
  });

  test('a temp that cannot be deleted does not stop the opening, and a later '
      'open asks for it again', () async {
    final disk = _KeepsOne();
    final seed = fileSystemBackendWithSeams(_root, os: disk, ownerId: _ownerB);
    await seed.write('k', _bytes('one'));
    await seed.dispose();
    const temp = '$_root/.cellar_write.${_ownerA}0000000000000001';
    await disk.createFolder('$_root/.cellar/owners');
    await disk.writeFile('$_root/.cellar/owners/$_ownerA', Uint8List(0));
    await disk.writeFile(temp, _bytes('half'));
    disk.kept = temp;

    final first = fileSystemBackendWithSeams(_root, os: disk);
    expect((await first.head('k'))!.size, 3);
    expect(disk.refusals, 1);
    expect(await disk.fileExists('$_root/.cellar/owners/$_ownerA'), isTrue);

    final second = fileSystemBackendWithSeams(_root, os: disk);
    expect(await second.read('k'), _bytes('one'));
    expect(disk.refusals, 2);

    disk.kept = null;
    final third = fileSystemBackendWithSeams(_root, os: disk);
    expect(await third.read('k'), _bytes('one'));
    expect(await disk.fileExists(temp), isFalse);
    expect(await disk.fileExists('$_root/.cellar/owners/$_ownerA'), isFalse);
  });

  test('metadata without an object that cannot be read or deleted does not '
      'stop the opening', () async {
    final disk = _KeepsOne();
    final seed = fileSystemBackendWithSeams(_root, os: disk);
    await seed.write('k', _bytes('one'));
    await seed.write('gone', _bytes('two'));
    await seed.dispose();
    await disk.deleteFile('$_root/gone');
    const orphan = '$_root/gone.meta.json';
    disk.kept = orphan;
    final refused = fileSystemBackendWithSeams(_root, os: disk);
    expect((await refused.head('k'))!.size, 3);
    expect(disk.refusals, 1);
    await refused.dispose();

    disk
      ..kept = null
      ..throwOnRead(
        orphan,
        const FileSystemException(
          'Cannot open file',
          orphan,
          OSError('Permission denied', 13),
        ),
      );
    final unread = fileSystemBackendWithSeams(_root, os: disk);
    expect((await unread.head('k'))!.size, 3);
    expect(await disk.fileExists(orphan), isTrue);
  });
}
