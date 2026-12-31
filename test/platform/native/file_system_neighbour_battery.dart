/// Two instances on one folder where one of them meets a passing failure or
/// stands between two of its steps: what the other one wrote stays as it is.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, FileSystemException, OSError, Platform;
import 'dart:typed_data';

import 'package:cellar/backend.dart' show WriteError;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/macos/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_errno.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_flock.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../../harness/handle_path.dart';
import '../../harness/hold.dart';
import '../../harness/holding_disk.dart';
import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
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

/// The system's port with points a test reaches into: the creation of a lock
/// file, held after the file exists and before it is locked, the creation of a
/// folder, held before its caller hears of it, and the answer to a lock call.
mixin _Reached on UnixFileSystemOs {
  Hold? _create;
  bool Function(String path)? _createMatches;

  Hold holdAfterCreating(bool Function(String path) matches) {
    _createMatches = matches;
    return _create = Hold();
  }

  @override
  Future<void> createLockFile(String path) async {
    await super.createLockFile(path);
    final hold = _create;
    if (hold != null && _createMatches!(path)) {
      _create = null;
      await hold.arrive();
    }
  }

  Hold? _folder;
  String? _folderName;

  /// Holds the call that creates the folder that ends in [name], after it made
  /// the folder and before its caller hears of it.
  Hold holdAfterFolder(String name) {
    _folderName = name;
    return _folder = Hold();
  }

  /// How many of the next lock calls find no lock record (`ENOLCK`).
  int noLockRecords = 0;

  @override
  StoreLock? askLock(String path, {required bool shared}) {
    if (noLockRecords > 0) {
      noLockRecords--;
      throw NoLockRecord(
        posixFailure('flock failed', path, numbers.noLockRecord),
      );
    }
    return super.askLock(path, shared: shared);
  }

  @override
  Future<List<String>> createFolder(String path) async {
    final created = await super.createFolder(path);
    final hold = _folder;
    if (hold != null && path.endsWith(_folderName!)) {
      _folder = null;
      await hold.arrive();
    }
    return created;
  }
}

final class _Mac extends MacosFileSystemOs with _Reached {}

final class _Linux extends LinuxFileSystemOs with _Reached {}

_Reached _reachedOs() => Platform.isMacOS ? _Mac() : _Linux();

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
    final move = a.capabilities.mover!.move('k', 'to');
    await held.reached.boundedStep(_bound, 'the move writes the mark');
    expect(disk.heldLockPaths, contains('$_root/.cellar/locks/10'));
    final clear = a.capabilities.clearer!.clear();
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
    // One stripe for each write; the commit counter's file stays open.
    expect(disk.asked, hasLength(100));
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

  group('on this system', () {
    late Directory folder;
    late String root;

    setUp(() async {
      folder = await makeTempDir('cellar_faults_');
      root = '${folder.path}/bucket';
    });
    tearDown(() async => folder.delete(recursive: true));

    test('an owner file that is made and not locked yet survives a sweep of '
        'another instance', () async {
      final os = _reachedOs();
      final held = os.holdAfterCreating((p) => p.endsWith('/owners/$_ownerA'));
      final a = fileSystemBackendWithSeams(root, os: os, ownerId: _ownerA);
      final write = a.write('k', _bytes('one'));
      await held.reached.boundedStep(_bound, 'the owner file is made');
      final b = fileSystemBackendWithSeams(root, os: _reachedOs());
      await b.capabilities.leftovers!.sweep(deletionNow: DateTime.now());
      held.release();
      await write;
      expect(File('$root/.cellar/owners/$_ownerA').existsSync(), isTrue);
    });

    test('an owner file made again in a bucket made again survives a sweep of '
        'another instance', () async {
      final os = _reachedOs();
      final a = fileSystemBackendWithSeams(root, os: os, ownerId: _ownerA);
      await a.write('k', _bytes('one'));
      // The application removes the bucket's folder under the instance.
      await Directory(root).delete(recursive: true);

      final held = os.holdAfterCreating((p) => p.endsWith('/owners/$_ownerA'));
      final made = os.holdAfterFolder('/x');
      final deep = a.write('x/a', _bytes('one'));
      await made.reached.boundedStep(_bound, 'the bucket is made again');
      final source = StreamController<List<int>>();
      final fills = Completer<void>();
      source.onListen = fills.complete;
      final filling = a.writeStream('b', source.stream);
      unawaited(filling.catchError((Object _) {}));
      await fills.future.boundedStep(_bound, 'the other write fills');
      made.release();
      await held.reached.boundedStep(_bound, 'the owner file is made again');
      final temps = [
        for (final entry in Directory(root).listSync())
          if (entry.path.contains('.cellar_write.')) entry.path,
      ];
      expect(temps, hasLength(1), reason: 'a temp of A stands in the gap');
      final b = fileSystemBackendWithSeams(root, os: _reachedOs());
      await b.capabilities.leftovers!.sweep(deletionNow: DateTime.now());
      held.release();
      await deep;
      expect(File('$root/.cellar/owners/$_ownerA').existsSync(), isTrue);
      // The lock it holds is the lock of the file that has the name.
      expect(
        await fileSystemBackendOwnerIsGone(b, _ownerA),
        isFalse,
        reason: 'another instance is granted the lock of a live owner',
      );
      // The temp stood under an owner file that nobody had locked yet, so the
      // sweep may take it: the write then fails and stores nothing.
      source.add(_bytes('two'));
      await source.close();
      var stored = true;
      try {
        await filling;
      } on WriteError {
        stored = false;
      }
      expect(await a.exists('b'), stored);

      // From here on the owner lives, however long a leftover of it stands.
      final handle = await a.capabilities.materializer!.materialize('x/a');
      await b.capabilities.leftovers!.sweep(
        deletionNow: DateTime.now().add(const Duration(days: 2)),
      );
      expect(File(handle.path).existsSync(), isTrue);
      await handle.dispose();
    });

    test('a lock call that finds no lock record after one was granted fails by '
        'itself, and the locks stay on', () async {
      final os = _reachedOs();
      await (await os.lockFile('$root/lock')).release();
      os.noLockRecords = 1;
      await expectLater(
        os.lockFile('$root/lock'),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.osError?.errorCode,
            'errno',
            os.numbers.noLockRecord,
          ),
        ),
      );
      expect(os.lockSupported, isTrue);

      final held = await os.lockFile('$root/lock');
      expect(await _reachedOs().isLockFree('$root/lock'), isFalse);
      await held.release();
    });

    test('a write whose lock finds no lock record fails with a WriteError, and '
        'the next one is stored', () async {
      final os = _reachedOs();
      final notices = <String>[];
      final a = fileSystemBackendWithSeams(
        root,
        os: os,
        onNotice: (notice) => notices.add(notice.message),
      );
      await a.write('k', _bytes('one'));
      os.noLockRecords = 1;
      await expectLater(
        a.write('k', _bytes('two')),
        throwsA(isA<WriteError>()),
      );
      expect(await a.read('k'), _bytes('one'));
      await a.write('k', _bytes('three'));
      expect(await a.read('k'), _bytes('three'));
      expect(notices, isEmpty);
    });

    test('a first lock that finds no lock record is asked for again, also by a '
        'caller that does not wait', () async {
      final os = _reachedOs()..noLockRecords = 3;
      await (await os.lockFile('$root/lock', wait: Duration.zero)).release();
      expect(os.noLockRecords, 0);
      expect(os.lockSupported, isTrue);
    });

    /// An instance A with a write that fills and a handle in use, and what an
    /// instance B that opens the same folder through [os] leaves of them.
    Future<void> besideLiveInstance(
      _Reached os, {
      required bool kept,
      required void Function(List<String> notices) check,
    }) async {
      final a = fileSystemBackendWithSeams(
        root,
        os: _reachedOs(),
        ownerId: _ownerA,
      );
      await a.write('k', _bytes('one'));
      final handle = await a.capabilities.materializer!.materialize('k');
      final source = StreamController<List<int>>();
      final filling = Completer<void>();
      source.onListen = filling.complete;
      final write = a.writeStream('s', source.stream);
      unawaited(write.catchError((Object _) {}));
      await filling.future.boundedStep(_bound, 'the write of A fills');

      final notices = <String>[];
      final b = fileSystemBackendWithSeams(
        root,
        os: os,
        ownerId: _ownerB,
        onNotice: (notice) => notices.add(notice.message),
      );
      expect(await b.read('k'), _bytes('one'));
      expect(File(handle.path).existsSync(), kept);
      await b.write('other', _bytes('two'));
      check(notices);
      source.add(_bytes('two'));
      await source.close();
      if (kept) {
        await write;
      } else {
        await expectLater(write, throwsA(isA<WriteError>()));
      }
      await handle.dispose();
    }

    test('an instance whose first lock finds no lock record once removes '
        'nothing of a live one', () async {
      final os = _reachedOs()..noLockRecords = 1;
      await besideLiveInstance(
        os,
        kept: true,
        check: (notices) => expect(notices, isEmpty),
      );
      expect(os.noLockRecords, 0);
    });

    test('an instance whose later lock finds no lock record removes nothing '
        'of a live one', () async {
      final os = _reachedOs();
      await (await os.lockFile('${folder.path}/lock')).release();
      os.noLockRecords = 1;
      await besideLiveInstance(
        os,
        kept: true,
        check: (notices) => expect(notices, isEmpty),
      );
      expect(os.noLockRecords, 0);
    });

    test('a filesystem that never has a lock record counts as one without '
        'locks: its opening removes what others left, as documented, and the '
        'notice comes once', () async {
      final os = _reachedOs()..noLockRecords = 1 << 30;
      await besideLiveInstance(
        os,
        kept: false,
        check: (notices) => expect(notices, [contains('has no file locks')]),
      );
      expect(os.lockSupported, isFalse);
    });

    test('a sweep during a run that finds out there are no locks removes '
        'nothing', () async {
      final os = _reachedOs();
      final b = fileSystemBackendWithSeams(root, os: os, ownerId: _ownerB);
      expect(await b.exists('nothing'), isFalse);
      final a = fileSystemBackendWithSeams(
        root,
        os: _reachedOs(),
        ownerId: _ownerA,
      );
      await a.write('k', _bytes('one'));
      final handle = await a.capabilities.materializer!.materialize('k');
      os.noLockRecords = 1 << 30;
      await b.capabilities.leftovers!.sweep(deletionNow: DateTime.now());
      expect(os.lockSupported, isFalse);
      expect(File(handle.path).existsSync(), isTrue);
      await handle.dispose();
    });
  }, testOn: 'linux || mac-os');
}
