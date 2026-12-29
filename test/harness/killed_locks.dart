// vm-only: a program a test compiles and starts as a process of its own.
//
// It kills isolates at random moments while they take and release a lock, each
// time on a file opened anew or on a lock file that stays open, and prints how
// many locks stayed held. It runs compiled and never under JIT:
// before Dart 3.15 a kill inside `NativeFinalizer.attach` crashes a JIT process
// (https://github.com/dart-lang/sdk/issues/64897), and every lock attaches one.
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';

/// How long a lock whose holder is gone may stay held: a hang guard, far above
/// the milliseconds it takes.
const _afterHolder = Duration(seconds: 5);

/// Takes and releases the lock of a path again and again, and says so once.
Future<void> _takeAndRelease((SendPort, String, bool) job) async {
  final (started, path, staysOpen) = job;
  final os = currentFileSystemOs();
  final file = os.openLockFile(path);
  for (var i = 0; ; i++) {
    await (await (staysOpen ? file.lock() : os.lockFile(path))).release();
    if (i == 0) started.send(true);
  }
}

/// `killed_locks <folder> <kills> <each or open>`
Future<void> main(List<String> args) async {
  final [folder, kills, how] = args;
  final count = int.parse(kills);
  final os = currentFileSystemOs();
  final moments = Random(1);
  var left = 0;
  var i = 0;
  // One lock that stays is enough to fail, and each costs the whole wait.
  for (; i < count && left < 3; i++) {
    final path = '$folder/$i';
    final started = ReceivePort();
    final exit = ReceivePort();
    final isolate = await Isolate.spawn(_takeAndRelease, (
      started.sendPort,
      path,
      how == 'open',
    ), onExit: exit.sendPort);
    await started.first;
    final moment = moments.nextInt(300);
    final spent = Stopwatch()..start();
    while (spent.elapsedMicroseconds < moment) {}
    isolate.kill(priority: Isolate.immediate);
    await exit.first;
    try {
      await (await os.lockFile(path, wait: _afterHolder)).release();
    } on FileSystemException {
      left++;
    }
  }
  print('$i kills, $left locks left');
  exit(0);
}
