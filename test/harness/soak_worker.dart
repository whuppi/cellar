// vm-only: a program a test starts as a process of its own.
import 'dart:io';
import 'dart:isolate';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';

import 'soak.dart';

/// `soak <root> <writer> <rounds> <seed>` runs one writer of the soak;
/// `clock <root> <writer> <count>` runs one clock writer and prints the time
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
      final times = await runClockWriter(
        root: args[1],
        writer: int.parse(args[2]),
        count: int.parse(args[3]),
      );
      stdout.writeln(times.join('\n'));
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
      await FileSystemOs.current().lockFile(args[1]);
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
