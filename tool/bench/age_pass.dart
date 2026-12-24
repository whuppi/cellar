// A timing measurement of a lifecycle pass over 10,000 objects on a real
// folder: not a law, so it is not a test and runs in no test lane.
//
// Run it with `dart run tool/bench/age_pass.dart <folder>`: the folder is
// created (or emptied) and deleted again. It prints one line per arm, a
// median of ten runs after one warm, in milliseconds: a maxAge pass, a
// maxBytes-only pass under its limit, and the walk with and without
// information.
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    as native;
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/foundation/clock.dart';

final class _FixedClock implements Clock {
  _FixedClock(this.wall);
  final DateTime wall;
  @override
  DateTime now() => wall;
  @override
  Duration monotonic() => Duration.zero;
}

Future<double> _medianMs(
  Future<void> Function() body, {
  int warm = 1,
  int runs = 10,
}) async {
  for (var i = 0; i < warm; i++) {
    await body();
  }
  final times = <double>[];
  for (var i = 0; i < runs; i++) {
    final sw = Stopwatch()..start();
    await body();
    sw.stop();
    times.add(sw.elapsedMicroseconds / 1000);
  }
  times.sort();
  return times[runs ~/ 2];
}

String _fmt(double ms) => '${ms.toStringAsFixed(1)} ms';

Future<void> main(List<String> args) async {
  final dir = Directory(args[0]);
  if (dir.existsSync()) await dir.delete(recursive: true);
  dir.createSync(recursive: true);
  final now = DateTime.utc(2026, 12, 16, 12);
  final clock = _FixedClock(now);
  const count = 10000;
  const maxAge = Duration(days: 7);

  final backend = native.FileSystemBackend(dir.path);
  final sw = Stopwatch()..start();
  for (var i = 0; i < count; i++) {
    await backend.write(
      'dir${i % 10}/obj$i',
      Uint8List(10),
      WriteOptions(
        contentType: 'text/plain',
        metadata: {'k': 'v'},
        agedFrom: now,
      ),
    );
  }
  sw.stop();
  print('write $count: ${sw.elapsedMilliseconds} ms');
  final scope = StorageScope(backend);

  Future<void> pass(Lifecycle lifecycle) async {
    final runner = LifecycleRunner(
      clock: clock,
      now: () => clock.wall,
      trustedNow: () async => now,
    );
    runner.register('b', scope, lifecycle);
    await runner.evaluate('b');
    await runner.dispose();
  }

  // A maxAge pass: with the trusted source at now, all 10,000 are fresh and
  // none is evicted or stamped; the work is the walk and its judgments.
  final maxAgeMs = await _medianMs(
    () => pass(const Lifecycle(maxAge: maxAge, runInterval: Duration(days: 1))),
  );
  print('maxAge pass ($count objects): ${_fmt(maxAgeMs)}');

  // A maxBytes-only pass: the limit is far above the bucket (100,000 bytes),
  // so nothing is evicted; the work is the walk and its judgments.
  final maxBytesMs = await _medianMs(
    () => pass(const Lifecycle(maxBytes: 1000000)),
  );
  print('maxBytes-only pass ($count objects): ${_fmt(maxBytesMs)}');

  // The bare walk without information, for reference: through the scope, which
  // leaves the lifecycle's own record out as every pass does.
  Future<void> walkNoInfo() async {
    var n = 0;
    await for (final _ in scope.walk('')) {
      n++;
    }
    if (n != count) throw StateError('walked $n');
  }

  Future<void> walkWithInfo() async {
    var n = 0;
    await for (final _ in scope.walk('', withInfo: true)) {
      n++;
    }
    if (n != count) throw StateError('walked $n');
  }

  print(
    'walk without info ($count objects): ${_fmt(await _medianMs(walkNoInfo))}',
  );
  print(
    'walk with info ($count objects): ${_fmt(await _medianMs(walkWithInfo))}',
  );

  await backend.dispose();
  await dir.delete(recursive: true);
}
