/// The port's lock, set-time and clock calls: on the operating system this runs
/// on, and on the fake disk.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_calls.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart';
import 'package:test/test.dart';

import '../../harness/dart_io_win32_calls.dart';
import '../../harness/host_win32_calls.dart';
import '../../harness/real_time.dart';
import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

const _bound = Duration(seconds: 10);

final bool _onPhone = Platform.isAndroid || Platform.isIOS;
const _noProgram = 'a phone starts no program of the test';

/// How long the lock of an isolate that is gone may stay held: a hang guard,
/// far above the milliseconds it takes.
const _afterHolder = Duration(seconds: 5);

/// Whether a lock on [path] is refused within [wait]: run in an isolate of its
/// own, which Dart's own file lock could not tell apart from this one.
Future<bool> _refusedElsewhere(String path, Duration wait) =>
    Isolate.run(() async {
      try {
        final lock = await currentFileSystemOs().lockFile(path, wait: wait);
        await lock.release();
        return false;
      } on FileSystemException {
        return true;
      }
    });

/// Takes the lock of a path, says so, and keeps it: until this isolate is
/// killed, or, when the job says so, until it ends by itself.
Future<void> _holdLock(
  ({SendPort held, String path, bool endsByItself}) job,
) async {
  final lock = await currentFileSystemOs().lockFile(job.path);
  job.held.send(true);
  if (job.endsByItself) return;
  await ReceivePort().first;
  await lock.release();
}

/// Takes and releases the lock of a path again and again, and says so once.
Future<void> _takeAndRelease((SendPort, String) job) async {
  final (started, path) = job;
  final os = currentFileSystemOs();
  for (var i = 0; ; i++) {
    await (await os.lockFile(path)).release();
    if (i == 0) started.send(true);
  }
}

/// Starts [_holdLock] on [path], and completes with the isolate once it holds
/// the lock and a future of its end.
Future<({Isolate isolate, Future<void> ended})> _holderOf(
  String path, {
  required bool endsByItself,
}) async {
  final held = ReceivePort();
  final exit = ReceivePort();
  final isolate = await Isolate.spawn(
    _holdLock,
    (held: held.sendPort, path: path, endsByItself: endsByItself),
    onExit: exit.sendPort,
    errorsAreFatal: true,
  );
  await held.first.boundedStep(_bound, 'the holder has the lock');
  return (isolate: isolate, ended: exit.first);
}

List<int> _sixteen(int value) => List.filled(16, value);

/// The Windows calls of this host, with a file that another instance deletes
/// before each of the first [deletes] tries that find one.
final class _DeletedBeforeOpen implements Win32Calls {
  _DeletedBeforeOpen(this.deletes);

  final Win32Calls _real = hostWin32Calls();
  int deletes;
  int tries = 0;

  @override
  Future<StoreLock?> tryLock(
    String path, {
    required int byte,
    required bool shared,
  }) async {
    tries++;
    if (deletes > 0 && File(path).existsSync()) {
      deletes--;
      File(path).deleteSync();
    }
    return _real.tryLock(path, byte: byte, shared: shared);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName} is not forwarded');
}

/// Says it is ready with a port, waits for a word on it, then takes the lock of
/// each path, and answers how many it was granted.
Future<void> _takeAll((SendPort, List<String>) job) async {
  final (main, paths) = job;
  final word = ReceivePort();
  main.send(word.sendPort);
  await word.first;
  final os = currentFileSystemOs();
  for (final path in paths) {
    await (await os.lockFile(path, wait: _bound)).release();
  }
  main.send(paths.length);
}

/// The operating system's port, counting the files its lock creates.
final class _CountingOs extends LinuxFileSystemOs {
  final List<String> created = [];

  @override
  Future<void> createLockFile(String path) {
    created.add(path);
    return super.createLockFile(path);
  }
}

void registerFileSystemLockTests() {
  group('the lock of ${Platform.operatingSystem}', () {
    late Directory folder;
    late FileSystemOs os;
    late String lock;

    setUp(() async {
      folder = await makeTempDir('cellar_lock_');
      os = currentFileSystemOs();
      lock = '${folder.path}/a/b/lock';
    });

    tearDown(() async {
      await folder.delete(recursive: true);
    });

    test('creates the file and the folders above it, and keeps the file after '
        'it is released', () async {
      final held = await os.lockFile(lock);
      expect(File(lock).existsSync(), isTrue);
      await held.release();
      await held.release();
      expect(File(lock).existsSync(), isTrue);
      expect(os.lockSupported, isTrue);
    });

    test('says whether a lock is free without making a file, and deletes a '
        'lock file only while nobody holds it', () async {
      expect(await os.isLockFree(lock), isFalse);
      expect(await os.deleteFreeLock(lock), isFalse);
      expect(File(lock).existsSync(), isFalse);

      final held = await os.lockFile(lock);
      final other = currentFileSystemOs();
      expect(await other.isLockFree(lock), isFalse);
      expect(await other.deleteFreeLock(lock), isFalse);
      expect(File(lock).existsSync(), isTrue);

      await held.release();
      expect(await other.isLockFree(lock), isTrue);
      expect(await other.deleteFreeLock(lock), isTrue);
      expect(File(lock).existsSync(), isFalse);
    });

    test('leaves the file readable and writable while it is held', () async {
      final held = await os.lockFile(lock);
      await File(lock).writeAsBytes([1, 2, 3]);
      expect(await File(lock).readAsBytes(), [1, 2, 3]);
      await held.release();
    });

    test('is refused to a second instance of this isolate until it is '
        'released', () async {
      final other = currentFileSystemOs();
      final held = await os.lockFile(lock);
      await expectLater(
        other.lockFile(lock, wait: const Duration(milliseconds: 200)),
        throwsA(isA<FileSystemException>()),
      );
      var granted = false;
      final waiting = other.lockFile(lock, wait: _bound).then((l) {
        granted = true;
        return l;
      });
      await givenTime(
        const Duration(milliseconds: 100),
        stays: 'the waiting lock is not granted while the file lock is held',
      );
      expect(granted, isFalse, reason: 'it waits while the lock is held');
      await held.release();
      await (await waiting.boundedStep(
        _bound,
        'the lock request is granted',
      )).release();
    });

    test('is refused to another isolate until it is released', () async {
      final held = await os.lockFile(lock);
      expect(
        await _refusedElsewhere(lock, const Duration(milliseconds: 200)),
        isTrue,
      );
      await held.release();
      expect(await _refusedElsewhere(lock, _bound), isFalse);
    });

    test('is refused to another process, and dropped when its holder is '
        'killed', () async {
      final config = await Isolate.packageConfig;
      Process? child;
      addTearDown(() => child?.kill(ProcessSignal.sigkill));
      final process = child = await Process.start(Platform.resolvedExecutable, [
        '--packages=${config!.toFilePath()}',
        '${Directory.current.path}/test/harness/soak_worker.dart',
        'lock',
        lock,
      ]);
      final lines = process.stdout
          .transform(const SystemEncoding().decoder)
          .transform(const LineSplitter());
      expect(
        await lines.first.boundedStep(_bound, 'the first line arrives'),
        'held',
      );

      await expectLater(
        os.lockFile(lock, wait: const Duration(milliseconds: 200)),
        throwsA(isA<FileSystemException>()),
      );
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
      await (await os.lockFile(lock, wait: _bound)).release();
    }, skip: _onPhone ? _noProgram : false);

    test('ends with its holder: the lock of an isolate that is killed is '
        'granted to another', () async {
      for (var i = 0; i < 20; i++) {
        final holder = await _holderOf('$lock$i', endsByItself: false);
        await expectLater(
          os.lockFile('$lock$i', wait: Duration.zero),
          throwsA(isA<FileSystemException>()),
          reason: 'the holder is alive',
        );
        holder.isolate.kill(priority: Isolate.immediate);
        await (await os.lockFile('$lock$i', wait: _afterHolder)).release();
      }
    }, timeout: t(20));

    test('ends with its holder: the lock of an isolate that ends by itself is '
        'granted to another', () async {
      for (var i = 0; i < 20; i++) {
        final holder = await _holderOf('$lock$i', endsByItself: true);
        await holder.ended.boundedStep(_bound, 'the holder ends');
        await (await os.lockFile('$lock$i', wait: _afterHolder)).release();
      }
    }, timeout: t(20));

    for (final how in ['killed', 'ended']) {
      test(
        'ends with its holder in a process that does nothing more: the '
        'holder was $how',
        () async {
          // Another process asks. To ask from the holder's own makes garbage
          // there, and its collection hides a lock that nothing else closes.
          final config = await Isolate.packageConfig;
          final process = await Process.start(Platform.resolvedExecutable, [
            '--packages=${config!.toFilePath()}',
            '${Directory.current.path}/test/harness/soak_worker.dart',
            'gone',
            lock,
            how,
          ]);
          addTearDown(() async {
            process.kill(ProcessSignal.sigkill);
            await process.exitCode;
          });
          final lines = process.stdout
              .transform(const SystemEncoding().decoder)
              .transform(const LineSplitter());
          expect(
            await lines.first.boundedStep(_bound, 'the holder is gone'),
            'gone',
          );
          await (await os.lockFile(lock, wait: _afterHolder)).release();
        },
        timeout: t(20),
        skip: _onPhone ? _noProgram : false,
      );
    }

    test('is left by no isolate that is killed while it takes and releases '
        'it', () async {
      // The kill lands between any two calls of the lock. A lock whose
      // finalizer came after it, or went before it, is left in about one kill
      // of ten.
      //
      // A kill in the middle of the open leaves the open file, whose lock nobody
      // has. Windows deletes no such file while this process runs, so the files
      // are in a folder of their own, which may stay.
      final left = await makeTempDir('cellar_lock_left_');
      addTearDown(() async {
        try {
          await left.delete(recursive: true);
        } on FileSystemException catch (error, stack) {
          if (!Platform.isWindows) Error.throwWithStackTrace(error, stack);
        }
      });
      final moments = Random(1);
      for (var i = 0; i < 200; i++) {
        final started = ReceivePort();
        final exit = ReceivePort();
        final isolate = await Isolate.spawn(_takeAndRelease, (
          started.sendPort,
          '${left.path}/$i',
        ), onExit: exit.sendPort);
        await started.first;
        final moment = moments.nextInt(300);
        final spent = Stopwatch()..start();
        while (spent.elapsedMicroseconds < moment) {}
        isolate.kill(priority: Isolate.immediate);
        await exit.first.boundedStep(_bound, 'the isolate is gone');
        await (await os.lockFile(
          '${left.path}/$i',
          wait: _afterHolder,
        )).release();
      }
    }, timeout: t(20));

    test('does not block the isolate while it waits', () async {
      final held = await os.lockFile(lock);
      var ticks = 0;
      final timer = sampleEvery(
        const Duration(milliseconds: 10),
        () => ticks++,
      );
      await expectLater(
        currentFileSystemOs().lockFile(
          lock,
          wait: const Duration(milliseconds: 300),
        ),
        throwsA(isA<FileSystemException>()),
      );
      timer.cancel();
      expect(ticks, greaterThan(10), reason: 'the event loop ran meanwhile');
      await held.release();
    });

    test('opens a file that is there, and creates one that is missing only '
        'when the open fails', () async {
      final counting = _CountingOs();
      final first = await counting.lockFile(lock);
      expect(counting.created, [lock], reason: 'a missing file is created');
      await first.release();
      for (var i = 0; i < 3; i++) {
        await (await counting.lockFile(lock)).release();
      }
      expect(counting.created, [lock], reason: 'a file that is there is not');
      // The order of open and create is the POSIX lock's; Windows has its own.
    }, skip: Platform.isWindows ? 'the POSIX lock' : false);

    test('makes one file for instances that ask for a missing one at '
        'once', () async {
      final paths = [for (var i = 0; i < 100; i++) '$lock-new$i'];
      final from = ReceivePort();
      addTearDown(from.close);
      final said = StreamIterator<Object?>(from);
      const instances = 4;
      for (var i = 0; i < instances; i++) {
        await Isolate.spawn(_takeAll, (from.sendPort, paths));
      }
      Future<List<Object?>> next(String step) async => [
        for (var i = 0; i < instances; i++)
          if (await said.moveNext().boundedStep(_bound, step)) said.current,
      ];
      for (final word in await next('an instance is ready')) {
        (word! as SendPort).send(true);
      }
      expect(await next('an instance has them all'), [100, 100, 100, 100]);
      expect(paths.every((path) => File(path).existsSync()), isTrue);
    }, timeout: t(30));

    test('of the Windows port is granted when another instance deletes the '
        'file between its making and the open', () async {
      for (final deletes in [1, 3]) {
        final path = '$lock-deleted$deletes';
        final calls = _DeletedBeforeOpen(deletes);
        final held = await WindowsFileSystemOs(calls: calls)
            .lockFile(path, wait: Duration.zero);
        expect(calls.deletes, 0, reason: 'each delete met the file');
        expect(File(path).existsSync(), isTrue);
        await held.release();
      }
      // One that is deleted every time is an error in the end, and no hang.
      final always = _DeletedBeforeOpen(1 << 30);
      await expectLater(
        WindowsFileSystemOs(calls: always).lockFile('$lock-always'),
        throwsA(isA<PathNotFoundException>()),
      );
      expect(always.tries, lessThan(40));
    });

    test('is asked of a missing file with the same answer by the Windows calls '
        'and their imitation, and neither makes the file', () async {
      await os.createFolder(folder.path);
      for (final calls in [hostWin32Calls(), const DartIoWin32Calls()]) {
        for (final (path, code) in [
          ('${folder.path}/none', 2),
          ('${folder.path}/no/folder', 3),
        ]) {
          await expectLater(
            calls.tryLock(path, byte: 1 << 40, shared: false),
            throwsA(
              isA<LockOpenFailed>().having(
                (e) => (e.error.runtimeType, e.error.osError?.errorCode),
                'the failure of $path',
                (PathNotFoundException, code),
              ),
            ),
          );
          expect(File(path).existsSync(), isFalse);
        }
      }
    });

    test('overwrites the start of a file in place, never at its end and never '
        'after a truncate', () async {
      final file = File('${folder.path}/clock')..writeAsBytesSync([]);
      await os.overwriteFile(file.path, Uint8List.fromList(_sixteen(1)));
      expect(file.readAsBytesSync(), _sixteen(1));
      await os.overwriteFile(file.path, Uint8List.fromList(_sixteen(2)));
      expect(file.readAsBytesSync(), _sixteen(2));
      expect(file.lengthSync(), 16);
      await os.overwriteFile(file.path, Uint8List.fromList([9, 9]));
      expect(file.readAsBytesSync().sublist(0, 4), [9, 9, 2, 2]);
      expect(file.lengthSync(), 16, reason: 'the tail is kept');
    });

    test(
      'sets a modification time to the microsecond and tells the time',
      () async {
        final file = File('${folder.path}/f')..writeAsBytesSync([1]);
        final time = DateTime.utc(2024, 5, 6, 7, 8, 9, 123, 456);
        await os.setModified(file.path, time);
        expect((await os.statFile(file.path))!.modified.toUtc(), time);
        final before = DateTime.now();
        expect(os.now().difference(before).abs(), lessThan(_bound));
      },
    );
  });

  group('the lock of the fake disk', () {
    test('excludes every backend on the disk until it is released, and a '
        'state after a kill holds none', () async {
      final disk = VolatileFileSystem();
      final held = await disk.lockFile('/s/.cellar/locks/0');
      expect(disk.locksHeld, 1);
      await expectLater(
        disk.lockFile(
          '/s/.cellar/locks/0',
          wait: const Duration(milliseconds: 100),
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(disk.afterKill().locksHeld, 0);
      await held.release();
      await held.release();
      expect(disk.locksHeld, 0);
      await (await disk.lockFile('/s/.cellar/locks/0')).release();
    });

    test('creates the file in one mutation and its folders in another, and '
        'no more once they are there', () async {
      final disk = VolatileFileSystem();
      await (await disk.lockFile('/s/.cellar/locks/0')).release();
      expect(disk.mutations, 2);
      await (await disk.lockFile('/s/.cellar/locks/1')).release();
      expect(disk.mutations, 3);
      await (await disk.lockFile('/s/.cellar/locks/1')).release();
      expect(disk.mutations, 3);
    });

    test('overwrites the start of a file in one mutation, and fails for a '
        'file that is missing', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/s');
      await disk.writeFile('/s/f', Uint8List.fromList([1, 2, 3, 4]));
      final before = disk.mutations;
      await disk.overwriteFile('/s/f', Uint8List.fromList([9, 9]));
      expect(disk.mutations - before, 1);
      expect(await disk.readFile('/s/f'), [9, 9, 3, 4]);
      await expectLater(
        disk.overwriteFile('/s/none', Uint8List(1)),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('holds nothing where locks are unsupported', () async {
      final disk = VolatileFileSystem()..lockSupported = false;
      final first = await disk.lockFile('/s/lock');
      final second = await disk.lockFile('/s/lock');
      expect(disk.locksHeld, 0);
      await first.release();
      await second.release();
      expect(await disk.readFile('/s/lock'), Uint8List(0));
    });
  });
}
