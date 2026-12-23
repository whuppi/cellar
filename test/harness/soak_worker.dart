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

import 'soak.dart';
import 'host_win32_calls.dart';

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

/// `soak <root> <writer> <rounds> <seed>` runs one writer of the soak;
/// `clock <root> <writer> <count>` runs one clock writer and prints the rev
/// of each commit, one per line; `counter <root> <rounds> <attempts> <mode>`
/// runs one counter writer (mode `conditional` or `plain`) and prints how many
/// of its conditions failed; `lock <path>` takes the lock on a file,
/// prints `held` and keeps it until the process is killed.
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
    default:
      stderr.writeln('unknown mode ${args.first}');
      exitCode = 2;
  }
}
