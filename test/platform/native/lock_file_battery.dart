/// The lock file that stays open between two locks: whatever becomes of its
/// name, a lock it answers is the lock of the file at the path, the one that
/// others wait for.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/lock_file.dart';
import 'package:cellar/src/backends/file_system/os/platform/android/android_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/ios/ios_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/macos/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../../harness/resting_isolate.dart';
import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

const _bound = Duration(seconds: 10);

/// A system that says nothing of an open file.
mixin _SaysNothing on UnixFileSystemOs {
  @override
  Future<String?> pathOfDescriptor(int descriptor) async => null;
}

/// A system that refuses the question.
mixin _Refuses on UnixFileSystemOs {
  @override
  Future<String?> pathOfDescriptor(int descriptor) async =>
      throw const FileSystemException('no');
}

final class _SilentMac extends MacosFileSystemOs with _SaysNothing {}

final class _SilentIos extends IosFileSystemOs with _SaysNothing {}

final class _SilentLinux extends LinuxFileSystemOs with _SaysNothing {}

final class _SilentAndroid extends AndroidFileSystemOs with _SaysNothing {}

final class _RefusingMac extends MacosFileSystemOs with _Refuses {}

final class _RefusingIos extends IosFileSystemOs with _Refuses {}

final class _RefusingLinux extends LinuxFileSystemOs with _Refuses {}

final class _RefusingAndroid extends AndroidFileSystemOs with _Refuses {}

Future<bool> _isFree(FileSystemOs os, String path) async =>
    await os.isLockFree(path) ?? true;

/// Replaces the lock file at the path of [job] by a new one, in another isolate,
/// and holds the lock of the new one until it is told to let go.
Future<void> _replaceAndHold(({SendPort answer, String path}) job) async {
  File(job.path).deleteSync();
  final lock = await currentFileSystemOs().lockFile(job.path);
  final letGo = ReceivePort();
  job.answer.send(letGo.sendPort);
  await letGo.first;
  await lock.release();
  Isolate.exit(job.answer, 'gone');
}

/// The regular files this process has open. Each number is asked for alone: a
/// listing of `/dev/fd` fails when another isolate closes one meanwhile.
int _openFiles() => [
  for (var n = 0; n < 4096; n++)
    if (FileSystemEntity.typeSync('/dev/fd/$n') == FileSystemEntityType.file) n,
].length;

void registerLockFileTests() {
  group('a lock file that is locked many times', () {
    late String root;
    late String path;
    late FileSystemOs os;
    late LockFile file;
    setUp(() async {
      final folder = await makeTempDir('lock_file_');
      addTearDown(() => deleteTempDir(folder));
      root = folder.path.replaceAll(r'\', '/');
      path = '$root/deep/clock';
      os = currentFileSystemOs();
      file = os.openLockFile(path);
      addTearDown(() => file.close());
    });

    test('says which way this system takes', () async {
      await (await file.lock()).release();
      final way = switch (file) {
        StandingLockFile(staysOpen: true) => 'stays open between two locks',
        StandingLockFile() => 'could not be looked at: opened for each lock',
        _ => 'opened for each lock',
      };
      // The run on a device is read for this line.
      print('lock file on ${Platform.operatingSystem}: $way');
      // A real iPhone may refuse the look, which costs time and no lock.
      if (Platform.isMacOS || Platform.isLinux || Platform.isAndroid) {
        expect(way, 'stays open between two locks');
      }
    });

    test(
      'makes the file at its first lock, and excludes every other',
      () async {
        expect(File(path).existsSync(), isFalse);
        final other = os.openLockFile(path);
        addTearDown(other.close);
        for (var i = 0; i < 3; i++) {
          final lock = await file.lock();
          expect(await _isFree(os, path), isFalse);
          await expectLater(
            other.lock(wait: Duration.zero),
            throwsA(isA<LockBusy>()),
          );
          await lock.release();
          await lock.release();
          final next = await other.lock(wait: Duration.zero);
          // A lock given up long ago gives up no other.
          await lock.release();
          expect(await _isFree(os, path), isFalse);
          await next.release();
          expect(await _isFree(os, path), isTrue);
        }
      },
    );

    test('has one lock out at a time, of two that ask at once', () async {
      var out = 0;
      await Future.wait([
        for (var i = 0; i < 20; i++)
          () async {
            final lock = await file.lock();
            expect(++out, 1);
            await eventLoopTurn();
            await eventLoopTurn();
            out--;
            await lock.release();
          }(),
      ]);
      expect(await _isFree(os, path), isTrue);
    });

    test('locks the file at the path after another instance deleted it and '
        'made it again', () async {
      await (await file.lock()).release();
      final answers = ReceivePort();
      final heard = StreamIterator<Object?>(answers);
      await Isolate.spawn(_replaceAndHold, (
        answer: answers.sendPort,
        path: path,
      ));
      await heard.moveNext().boundedStep(
        _bound,
        'the other holds the new file',
      );
      final letGo = heard.current! as SendPort;
      await expectLater(
        file.lock(wait: const Duration(milliseconds: 50)),
        throwsA(isA<LockBusy>()),
        reason: 'the other holds the lock of the file at the path',
      );
      letGo.send(null);
      final lock = await file.lock(wait: _bound);
      expect(await _isFree(os, path), isFalse);
      await lock.release();
      await heard.cancel();
    }, skip: Platform.isWindows ? 'an open lock file cannot be deleted' : null);

    test('locks the file at the path after a delete, a rename, and a rename of '
        'the folder', () async {
      final steps = <String, void Function()>{
        'deleted': () => File(path).deleteSync(),
        'deleted and made again': () => File(path)
          ..deleteSync()
          ..createSync(),
        'renamed': () => File(path).renameSync('$root/away'),
        'renamed, and another made': () {
          File(path).renameSync('$root/away');
          File(path).createSync();
        },
        'its folder renamed': () =>
            Directory('$root/deep').renameSync('$root/gone'),
      };
      for (final MapEntry(key: name, value: step) in steps.entries) {
        await (await file.lock()).release();
        step();
        final lock = await file.lock();
        expect(File(path).existsSync(), isTrue, reason: name);
        expect(await _isFree(os, path), isFalse, reason: name);
        await lock.release();
        expect(await _isFree(os, path), isTrue, reason: name);
      }
    });

    test('opens the file for each lock where the system cannot look', () async {
      for (final silent in [
        if (Platform.isMacOS) ...[_SilentMac(), _RefusingMac()],
        if (Platform.isIOS) ...[_SilentIos(), _RefusingIos()],
        if (Platform.isLinux) ...[_SilentLinux(), _RefusingLinux()],
        if (Platform.isAndroid) ...[_SilentAndroid(), _RefusingAndroid()],
      ]) {
        final blind = silent.openLockFile(path) as StandingLockFile;
        for (var i = 0; i < 3; i++) {
          final lock = await blind.lock();
          expect(await _isFree(os, path), isFalse);
          await lock.release();
          expect(await _isFree(os, path), isTrue);
          expect(blind.staysOpen, isFalse);
          File(path).deleteSync();
        }
        await blind.close();
      }
    }, skip: Platform.isWindows ? 'opened for each lock anyway' : null);

    test(
      'is closed by its close: 1,000 of them leave no descriptor, locked or '
      'not',
      () async {
        await (await os.lockFile(path)).release();
        final before = _openFiles();
        for (var i = 0; i < 1000; i++) {
          final one = os.openLockFile(path);
          final lock = await one.lock();
          if (i.isEven) await lock.release();
          await one.close();
          await lock.release();
        }
        expect(await _isFree(os, path), isTrue);
        expect(_openFiles(), lessThan(before + 20), reason: 'before: $before');
      },
      skip: Platform.isWindows ? 'no list of descriptors' : null,
      timeout: t(20),
    );

    // The kills between any two calls of the lock are in
    // held_locks_battery.dart.
    test('ends with its holder: the lock of an isolate that is killed is '
        'granted to another', () async {
      for (var i = 0; i < 200; i++) {
        final holder = await RestingIsolate.after(
          _takeOpen,
          '$root/$i',
        ).boundedStep(_bound, 'the holder has the lock');
        expect(await _isFree(os, '$root/$i'), isFalse);
        await holder.killAtRest().boundedStep(_bound, 'the holder is gone');
        await (await os.lockFile('$root/$i', wait: _bound)).release();
      }
    }, timeout: t(20));
  });

  group('the clock of a store', () {
    test('counts under the lock of the file at its path, whatever another '
        'instance did to it before any step of a write', () async {
      Future<int> writes(int at) async {
        final disk = VolatileFileSystem();
        final store = fileSystemBackendWithSeams('/s', os: disk);
        await store.write('a', Uint8List(1));
        disk.settle();
        const clock = '/s/.cellar/clock';
        var turns = 0;
        var done = false;
        StoreLock? theirs;
        final write = store.write('b', Uint8List(1)).then((_) => done = true);
        while (!done) {
          if (turns++ == at) {
            // Another instance finds the clock gone and makes it again.
            await disk.deleteFile(clock);
            theirs = await disk.lockFile(clock);
          }
          await eventLoopTurn();
          if (theirs != null) {
            for (var i = 0; i < 30; i++) {
              await eventLoopTurn();
            }
            await theirs.release();
            theirs = null;
          }
        }
        await write;
        // The next count finds the file at the path, and not the old one.
        final held = await disk.lockFile(clock);
        var second = false;
        final next = store.write('c', Uint8List(1)).then((_) => second = true);
        for (var i = 0; i < 200; i++) {
          await eventLoopTurn();
        }
        expect(
          second,
          isFalse,
          reason: 'step $at: the lock was not waited for',
        );
        await held.release();
        await next;
        await store.dispose();
        expect(disk.locksHeld, 0);
        return turns;
      }

      final steps = await writes(-1);
      for (var at = 0; at <= steps; at++) {
        await writes(at);
      }
    }, timeout: t(30));

    test(
      'is opened once: a count opens and closes no lock file of it',
      () async {
        final disk = _CountsClock();
        final store = fileSystemBackendWithSeams('/s', os: disk);
        await store.write('first', Uint8List(1));
        expect(disk.clockLocks, 0, reason: 'lockFile was asked for the clock');
        final (opened, stripes) = (disk.lockFilesOpened, disk.otherLocks);
        await Future.wait([
          for (var i = 0; i < 50; i++) store.write('k$i', Uint8List(10)),
        ]);
        expect(await fileSystemBackendReadClock(store), 51);
        expect(disk.clockLocks, 0);
        expect(
          disk.lockFilesOpened - opened,
          disk.otherLocks - stripes,
          reason: 'only the other locks opened their files',
        );
        await store.dispose();
        expect(disk.lockFilesClosed, disk.lockFilesOpened);
      },
    );

    test('is shared by two stores of one isolate that count in turn', () async {
      final folder = await makeTempDir('two_clocks_');
      addTearDown(() => deleteTempDir(folder));
      final stores = [
        for (var i = 0; i < 2; i++) FileSystemBackend('${folder.path}/s'),
      ];
      await Future.wait([
        for (var i = 0; i < 100; i++) stores[i % 2].write('k$i', Uint8List(10)),
      ]);
      expect(await fileSystemBackendReadClock(stores[0]), 100);
      for (final store in stores) {
        await store.dispose();
      }
    }, timeout: t(20));

    test(
      'is closed by dispose: 1,000 stores leave no descriptor',
      () async {
        final folder = await makeTempDir('many_stores_');
        addTearDown(() => deleteTempDir(folder));
        Future<void> one() async {
          final store = FileSystemBackend('${folder.path}/s');
          await store.write('k', Uint8List(1));
          await store.dispose();
        }

        await one();
        final before = _openFiles();
        for (var i = 0; i < 1000; i++) {
          await one();
        }
        expect(_openFiles(), lessThan(before + 20), reason: 'before: $before');
      },
      skip: Platform.isWindows ? 'no list of descriptors' : null,
      timeout: t(60),
    );
  });
}

/// Takes the lock of a file that stays open, a second time, and keeps it.
Future<StoreLock> _takeOpen(String path) async {
  final file = currentFileSystemOs().openLockFile(path);
  await (await file.lock()).release();
  return file.lock();
}

/// A disk that counts the locks asked for by their file's path.
final class _CountsClock extends VolatileFileSystem {
  int clockLocks = 0;
  int otherLocks = 0;

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) {
    path.endsWith('/clock') ? clockLocks++ : otherLocks++;
    return super.lockFile(path, wait: wait, shared: shared);
  }
}
