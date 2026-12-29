// vm-only: a program a test starts as a process of its own.
import 'dart:io';
import 'dart:isolate';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/macos/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/contract/durability.dart';

import 'host_win32_calls.dart';
import 'soak.dart';

/// The system's port with the flush left out: the clock test counts the revs
/// of commits and what the clock file holds, not what a power cut keeps, and
/// each flush is an isolate of its own.
mixin _SkipsFlush on FileSystemOs {
  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {}
}

final class _NoFlushMacOs extends MacosFileSystemOs with _SkipsFlush {}

final class _NoFlushPosixOs extends LinuxFileSystemOs with _SkipsFlush {}

final class _NoFlushWindowsOs extends WindowsFileSystemOs with _SkipsFlush {
  _NoFlushWindowsOs() : super(calls: hostWin32Calls());
}

FileSystemBackend _noFlushBackend(String root) => fileSystemBackendWithSeams(
  root,
  os: Platform.isWindows
      ? _NoFlushWindowsOs()
      : Platform.isMacOS
      ? _NoFlushMacOs()
      : _NoFlushPosixOs(),
);

Future<void> _hold((SendPort, String, bool) job) async {
  final (held, path, stays) = job;
  final lock = await currentFileSystemOs().lockFile(path);
  held.send(true);
  if (!stays) return;
  await ReceivePort().first;
  await lock.release();
}

/// Takes the lock of [path] in an isolate, and completes when it is gone.
Future<void> _loseHolder(String path, {required bool killed}) async {
  final held = ReceivePort();
  final gone = ReceivePort();
  final holder = await Isolate.spawn(_hold, (
    held.sendPort,
    path,
    killed,
  ), onExit: gone.sendPort);
  await held.first;
  if (killed) holder.kill(priority: Isolate.immediate);
  await gone.first;
}

/// The byte every release of cellar locks on Windows.
const int _windowsByte = 1 << 40;

/// The files [_lockThroughIo] holds, for as long as the process lives.
final List<RandomAccessFile> _ioLocks = [];

Future<String> _lockThroughIo(String path, {required bool shared}) async {
  final file = await File(path).open(mode: FileMode.append);
  _ioLocks.add(file);
  try {
    await file.lock(
      shared ? FileLock.shared : FileLock.exclusive,
      _windowsByte,
      _windowsByte + 1,
    );
    return 'held';
  } on FileSystemException catch (error) {
    return 'refused ${error.osError?.errorCode}';
  }
}

/// `soak <root> <writer> <rounds> <seed>` runs one writer of the soak;
/// `clock <root> <writer> <count>` runs one clock writer and prints the rev
/// of each commit, one per line; `counter <root> <rounds> <attempts> <mode>`
/// runs one counter writer (mode `conditional` or `plain`) and prints how many
/// of its conditions failed; `lock <path>` takes the lock on a file,
/// prints `held` and keeps it until the process is killed;
/// `gone <path> <killed or ended>` takes it in an isolate that is then killed
/// or ends by itself, prints `gone` and does nothing more;
/// `io-lock <path> <exclusive or shared>` takes the lock of the Windows port
/// through `dart:io`, as earlier releases do, prints `held` or the code of the
/// refusal, and stays.
Future<void> main(List<String> args) async {
  switch (args.first) {
    case 'soak':
      await runSoakWriter(
        root: args[1],
        writer: int.parse(args[2]),
        rounds: int.parse(args[3]),
        seed: int.parse(args[4]),
      );
    case 'clock':
      final revs = await runClockWriter(
        root: args[1],
        writer: int.parse(args[2]),
        count: int.parse(args[3]),
        open: _noFlushBackend,
      );
      stdout.writeln(revs.join('\n'));
    case 'counter':
      stdout.writeln(
        await runCounterWriter(
          root: args[1],
          rounds: int.parse(args[2]),
          maxAttempts: int.parse(args[3]),
          conditional: args[4] == 'conditional',
        ),
      );
    case 'lock':
      await currentFileSystemOs().lockFile(args[1]);
      stdout.writeln('held');
      await stdout.flush();
      // Holds the lock until the process is killed: an open port keeps the
      // process alive.
      await ReceivePort().first;
    case 'gone':
      await _loseHolder(args[1], killed: args[2] == 'killed');
      stdout.writeln('gone');
      await stdout.flush();
      // Nothing runs here from now on, so nothing is collected.
      await ReceivePort().first;
    case 'io-lock':
      stdout.writeln(
        await _lockThroughIo(args[1], shared: args[2] == 'shared'),
      );
      await stdout.flush();
      await ReceivePort().first;
    default:
      stderr.writeln('unknown mode ${args.first}');
      exitCode = 2;
  }
}
