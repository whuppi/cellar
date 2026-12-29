// vm-only: a program of test/harness, run as a process of its own.
import 'dart:io';
import 'dart:isolate';

import 'package:test/test.dart';

/// Starts `test/harness/<name>.dart` with [arguments]. The end of the test
/// kills it, and waits until it is gone.
///
/// It starts `dartvm`, never `dart`. On Windows `dart` runs the program in a
/// second process, and the system ends that one only after `dart` is gone: on a
/// loaded machine the program still had its files open after the exit code of
/// `dart` in 94 of 150 kills, and in none of 150 when `dartvm` was started.
Future<Process> startDartProgram(String name, List<String> arguments) async {
  final config = await Isolate.packageConfig;
  final bin = File(Platform.resolvedExecutable).parent.path;
  final process = await Process.start(
    '$bin${Platform.pathSeparator}dartvm${Platform.isWindows ? '.exe' : ''}',
    [
      '--packages=${config!.toFilePath()}',
      '${Directory.current.path}/test/harness/$name.dart',
      ...arguments,
    ],
  );
  addTearDown(() async {
    process.kill(ProcessSignal.sigkill);
    await process.exitCode;
  });
  return process;
}
