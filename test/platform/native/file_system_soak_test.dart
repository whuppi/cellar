/// Two isolates and two processes on one real folder, each with a backend of
/// its own: every key ends whole, and a third reader sees whole objects all
/// along. The clock tests run the same way, to count the times two processes
/// issue.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../harness/soak.dart';
import '../../harness/temp_dir.dart';

const _rounds = 500;
const _timeout = Timeout(Duration(minutes: 5));

Future<List<String>> _processArguments(List<String> arguments) async {
  final config = await Isolate.packageConfig;
  return [
    '--packages=${config!.toFilePath()}',
    '${Directory.current.path}/test/harness/soak_worker.dart',
    ...arguments,
  ];
}

/// A process of the worker program; completes with its output when it exits
/// with 0, and fails with its error output otherwise.
Future<String> _process(List<String> arguments) async {
  final process = await Process.start(
    Platform.resolvedExecutable,
    await _processArguments(arguments),
  );
  final out = process.stdout.transform(utf8.decoder).join();
  final err = process.stderr.transform(utf8.decoder).join();
  final code = await process.exitCode;
  if (code != 0) fail('the worker exited with $code: ${await err}');
  return out;
}

/// Runs [workers], looking at the folder through [reader] all along, and
/// once more at the end.
Future<void> _soak(List<Future<void>> workers, FileSystemBackend reader) async {
  var running = true;
  final all = Future.wait(workers).whenComplete(() => running = false);
  final problems = <String>[];
  var looks = 0;
  while (running) {
    final look = await sampleSoak(reader);
    problems.addAll(look.problems);
    if (look.checked > 0) looks++;
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  await all;
  final last = await sampleSoak(reader);
  problems.addAll(last.problems);
  expect(problems, isEmpty);
  expect(looks, greaterThanOrEqualTo(20), reason: 'looks at a whole object');
}

Future<void> _expectNoTemp(String root) async {
  final left = [
    for (final entity in Directory(root).listSync(recursive: true))
      if (entity.path.contains(FileSystemBackend.writeTempSuffix)) entity.path,
  ];
  expect(left, isEmpty, reason: 'no write temp is left behind');
  expect(File('$root/.cellar/clock').existsSync(), isTrue);
}

void main() {
  late Directory root;

  setUp(() async => root = await makeTempDir('cellar_soak_'));

  tearDown(() async {
    if (root.existsSync()) await root.delete(recursive: true);
  });

  test(
    'two isolates, each with a backend of its own, leave every key whole',
    () async {
      final path = root.path;
      await _soak([
        for (var writer = 0; writer < 2; writer++)
          Isolate.run(
            () => runSoakWriter(
              root: path,
              writer: writer,
              rounds: _rounds,
              seed: 100 + writer,
            ),
          ),
      ], FileSystemBackend(path));
      await _expectNoTemp(path);
    },
    timeout: _timeout,
  );

  test(
    'two processes, each with a backend of its own, leave every key whole',
    () async {
      final path = root.path;
      await _soak([
        for (var writer = 0; writer < 2; writer++)
          _process(['soak', path, '$writer', '$_rounds', '${200 + writer}']),
      ], FileSystemBackend(path));
      await _expectNoTemp(path);
    },
    timeout: _timeout,
  );

  test('ten thousand commits of two processes on one bucket carry ten thousand '
      'different times, rising within each process', () async {
    final path = root.path;
    final outputs = await Future.wait([
      for (var writer = 0; writer < 2; writer++)
        _process(['clock', path, '$writer', '5000']),
    ]);
    final all = <int>{};
    for (final output in outputs) {
      final times = [
        for (final line in const LineSplitter().convert(output))
          int.parse(line),
      ];
      expect(times, hasLength(5000));
      for (var i = 1; i < times.length; i++) {
        expect(times[i], greaterThan(times[i - 1]), reason: 'commit $i rises');
      }
      all.addAll(times);
    }
    expect(all, hasLength(10000));
    expect((await FileSystemBackend(path).readClock()).commits, 10000);
  }, timeout: _timeout);
}
