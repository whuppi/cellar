// vm-only: the lock of the Windows port against dart:io's own, which every
// earlier release takes on the same byte: each excludes the other between two
// processes, and each failure has the type and the code that dart:io gives it.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:cellar/src/backends/file_system/os/platform/windows/win32_ffi_calls.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_nt_status.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_numbers.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart';
import 'package:test/test.dart';

import '../../harness/step_log.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import 'win32_ffi/windows_hold.dart';

const _bound = Duration(seconds: 10);

/// The byte every release of cellar locks on Windows.
const _byte = 1 << 40;

/// Starts `soak_worker.dart` with [args], and completes with it and its first
/// line.
Future<(Process, String)> _worker(List<String> args) async {
  final config = await Isolate.packageConfig;
  final process = await Process.start(Platform.resolvedExecutable, [
    '--packages=${config!.toFilePath()}',
    '${Directory.current.path}/test/harness/soak_worker.dart',
    ...args,
  ]);
  addTearDown(() async {
    process.kill(ProcessSignal.sigkill);
    await process.exitCode;
  });
  final line = await process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .first
      .boundedStep(_bound, 'the first line of ${args.first} arrives');
  return (process, line);
}

/// What an error is: its type and its code.
(Type, int?) _kindOf(FileSystemException error) =>
    (error.runtimeType, error.osError?.errorCode);

/// The failure of `dart:io`'s open of [path] to append.
Future<(Type, int?)> _ioFailure(String path) async {
  try {
    await (await File(path).open(mode: FileMode.append)).close();
  } on FileSystemException catch (error) {
    return _kindOf(error);
  }
  return fail('dart:io opens $path');
}

/// The failure of the port's open of the lock file [path].
Future<(Type, int?)> _lockFailure(String path) async {
  try {
    await (await Win32FfiCalls().tryLock(
      path,
      byte: _byte,
      shared: false,
    ))?.release();
  } on LockOpenFailed catch (failed) {
    expect(failed.error.path, path);
    return _kindOf(failed.error);
  }
  return fail('the lock opens $path');
}

void registerWindowsLockTests() {
  group('the answer of NtLockFile', () {
    int dos(int status) => switch (status) {
      ntStatusLockNotGranted || ntStatusFileLockConflict => lockViolation,
      0x103 => 997,
      _ => 5,
    };

    test('is a lock, a lock another holds, or a failure', () {
      expect(ntLockGranted('f', 0, toDos: dos), isTrue);
      expect(ntLockGranted('f', ntStatusLockNotGranted, toDos: dos), isFalse);
      expect(ntLockGranted('f', ntStatusFileLockConflict, toDos: dos), isFalse);
      expect(
        () => ntLockGranted('f', ntStatusAccessDenied, toDos: dos),
        throwsA(isA<PathAccessException>()),
      );
    });

    test('is a failure while it is pending, never a lock', () {
      expect(
        () => ntLockGranted('f', 0x103, toDos: dos),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.osError?.errorCode,
            'code',
            997,
          ),
        ),
      );
    });
  });

  group('the lock of Windows', () {
    late Directory folder;
    late WindowsFileSystemOs os;
    late String path;

    setUp(() async {
      folder = await makeTempDir('windows_lock_');
      os = WindowsFileSystemOs(calls: Win32FfiCalls());
      path = '${folder.path}/lock';
    });
    tearDown(() => deleteTempDir(folder));

    test('is refused while another process holds it through dart:io, and '
        'granted after it', () async {
      for (final held in ['exclusive', 'shared']) {
        final (process, line) = await _worker(['io-lock', path, held]);
        expect(line, 'held');
        await expectLater(
          os.lockFile(path, wait: Duration.zero),
          throwsA(isA<LockBusy>()),
        );
        if (held == 'shared') {
          final shared = await os.lockFile(
            path,
            wait: Duration.zero,
            shared: true,
          );
          await shared.release();
        } else {
          await expectLater(
            os.lockFile(path, wait: Duration.zero, shared: true),
            throwsA(isA<LockBusy>()),
          );
        }
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
        await (await os.lockFile(path, wait: _bound)).release();
      }
    }, timeout: t(40));

    test('refuses dart:io in another process, and lets it in after the '
        'release', () async {
      final held = await os.lockFile(path);
      expect((await _worker(['io-lock', path, 'exclusive'])).$2, 'refused 33');
      expect((await _worker(['io-lock', path, 'shared'])).$2, 'refused 33');
      await held.release();
      final shared = await os.lockFile(path, shared: true);
      expect((await _worker(['io-lock', path, 'exclusive'])).$2, 'refused 33');
      final (process, line) = await _worker(['io-lock', path, 'shared']);
      expect(line, 'held');
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
      await shared.release();
    }, timeout: t(40));

    test('keeps its file from a delete until it is released, and no child '
        'process inherits it', () async {
      final held = await os.lockFile(path);
      expect(
        () => File(path).deleteSync(),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.osError?.errorCode,
            'code',
            windowsSharingViolation,
          ),
        ),
      );
      await _worker(['io-lock', '$path-of-a-child', 'exclusive']);
      await held.release();
      // The child is still there: a handle of its own would refuse this.
      File(path).deleteSync();
      expect(File(path).existsSync(), isFalse);
    }, timeout: t(20));

    test('fails to open with the type and the code of dart:io', () async {
      final readOnly = File('${folder.path}/read-only')..createSync();
      await Process.run('attrib', ['+R', readOnly.path]);
      addTearDown(() => Process.run('attrib', ['-R', readOnly.path]));
      final shut = File('${folder.path}/shut')..createSync();
      final hold = holdSharingNothing(shut.path);
      addTearDown(hold.release);
      final asFile = File('${folder.path}/file')..createSync();
      final cases = {
        '${folder.path}/none/lock': (PathNotFoundException, 3),
        folder.path: (PathAccessException, 5),
        readOnly.path: (PathAccessException, 5),
        shut.path: (PathAccessException, 32),
        '${folder.path}/a<b': (PathNotFoundException, 123),
        '${asFile.path}/below': (PathNotFoundException, 3),
      };
      for (final MapEntry(key: path, value: kind) in cases.entries) {
        expect(await _ioFailure(path), kind, reason: 'dart:io: $path');
        expect(await _lockFailure(path), kind, reason: 'the lock: $path');
      }
    }, timeout: t(20));

    test('names the file dart:io names: a long path, and a name that ends in '
        'dots', () async {
      final long = '${folder.path}/${'d' * 100}/${'e' * 100}/${'f' * 100}';
      await Directory(long).create(recursive: true);
      for (final path in ['$long/lock', '${folder.path}/dots..']) {
        final held = await os.lockFile(path);
        final io = await File(path).open(mode: FileMode.append);
        await expectLater(
          io.lock(FileLock.exclusive, _byte, _byte + 1),
          throwsA(isA<FileSystemException>()),
          reason: 'the same file: $path',
        );
        await io.close();
        await held.release();
      }
    }, timeout: t(20));
  }, skip: windowsHoldsAvailable() ? false : 'the lock of Windows');
}
