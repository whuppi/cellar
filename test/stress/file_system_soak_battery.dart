/// Two isolates and two processes on one real folder, each with a backend of
/// its own: every key ends whole, and a third reader sees whole objects all
/// along. The clock tests run the same way, to count the times two processes
/// issue.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../harness/real_time.dart';
import '../harness/soak.dart';
import '../harness/temp_dir.dart';
import '../harness/timeouts.dart';

const _rounds = 500;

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
  Process? child;
  addTearDown(() => child?.kill(ProcessSignal.sigkill));
  final process = child = await Process.start(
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
  final problems = <String>[];
  var looks = 0;
  var sampling = false;
  Future<void> pending = Future<void>.value();
  final sampler = sampleEvery(const Duration(milliseconds: 2), () {
    if (sampling) return;
    sampling = true;
    pending = sampleSoak(reader)
        .then((look) {
          problems.addAll(look.problems);
          if (look.checked > 0) looks++;
        })
        .whenComplete(() => sampling = false);
  });
  try {
    await Future.wait(workers);
    sampler.cancel();
    await pending;
    final last = await sampleSoak(reader);
    problems.addAll(last.problems);
    expect(problems, isEmpty);
    expect(looks, greaterThanOrEqualTo(20), reason: 'looks at a whole object');
  } finally {
    sampler.cancel();
    await reader.dispose();
  }
}

Future<void> _expectNoTemp(String root) async {
  final left = [
    for (final entity in Directory(root).listSync(recursive: true))
      if (entity.path.contains(FileSystemBackend.writeTempSuffix)) entity.path,
  ];
  expect(left, isEmpty, reason: 'no write temp is left behind');
  expect(File('$root/.cellar/clock').existsSync(), isTrue);
}

void registerFileSystemSoakTests() {
  group('stress: two writers on one folder', tags: 'stress', () {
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
      timeout: t(10),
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
      timeout: t(10),
    );

    const counterRounds = 500;
    const counterAttempts = 100000;

    Future<int> counterValue(String path) async {
      final backend = FileSystemBackend(path);
      try {
        return int.parse(String.fromCharCodes(await backend.read(counterKey)));
      } finally {
        await backend.dispose();
      }
    }

    test(
      'two processes adding one to a counter with ifMatch lose no increment, '
      'and some conditions fail',
      () async {
        final path = root.path;
        final failed = await Future.wait([
          for (var i = 0; i < 2; i++)
            _process([
              'counter',
              path,
              '$counterRounds',
              '$counterAttempts',
              'conditional',
            ]).then((out) => int.parse(out.trim())),
        ]);

        expect(await counterValue(path), 2 * counterRounds);
        expect(failed.fold(0, (a, b) => a + b), greaterThan(0));
        stdout.writeln('counter, two processes: failed conditions $failed');
        await _expectNoTemp(path);
      },
      timeout: t(60),
    );

    test('two isolates adding one to a counter with ifMatch lose no increment, '
        'and some conditions fail', () async {
      final path = root.path;
      final failed = await Future.wait([
        for (var i = 0; i < 2; i++)
          Isolate.run(
            () => runCounterWriter(
              root: path,
              rounds: counterRounds,
              maxAttempts: counterAttempts,
            ),
          ),
      ]);

      expect(await counterValue(path), 2 * counterRounds);
      expect(failed.fold(0, (a, b) => a + b), greaterThan(0));
      stdout.writeln('counter, two isolates: failed conditions $failed');
      await _expectNoTemp(path);
    }, timeout: t(20));

    test('without the condition two processes lose increments', () async {
      final path = root.path;
      await Future.wait([
        for (var i = 0; i < 2; i++)
          _process([
            'counter',
            path,
            '$counterRounds',
            '$counterAttempts',
            'plain',
          ]),
      ]);

      final value = await counterValue(path);
      stdout.writeln('counter, no condition: $value of ${2 * counterRounds}');
      expect(value, lessThan(2 * counterRounds));
    }, timeout: t(15));

    // Two processes that commit at once must often meet at the counter's lock.
    // That is all the count is for: the counter is one number of eight bytes, a
    // rev is random, and nothing in the backend changes at a number of commits.
    const commitsOfEach = 2500;

    /// The revs of [commitsOfEach] commits of each of two processes.
    Future<List<String>> commits() async {
      final outputs = await Future.wait([
        for (var writer = 0; writer < 2; writer++)
          _process(['clock', root.path, '$writer', '$commitsOfEach']),
      ]);
      return [
        for (final output in outputs) ...const LineSplitter().convert(output),
      ];
    }

    test('the counter loses none of five thousand commits of two '
        'processes', () async {
      expect(await commits(), hasLength(2 * commitsOfEach));
      final backend = FileSystemBackend(root.path);
      try {
        expect(await fileSystemBackendReadClock(backend), 2 * commitsOfEach);
      } finally {
        await backend.dispose();
      }
    }, timeout: t(25));

    test('five thousand commits of two processes on one bucket carry five '
        'thousand different revs, whatever their times', () async {
      final revs = await commits();
      expect(revs, hasLength(2 * commitsOfEach));
      expect(revs.toSet(), hasLength(2 * commitsOfEach));
    }, timeout: t(25));
  });
}
