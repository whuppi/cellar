// A timing measurement of each layer of a listing with information, on a real
// folder: not a law, so it is not a test and runs in no test lane.
//
// Run it with `dart run tool/bench/layers.dart`. It prints one `LAYER` line per
// arm, with the median, the minimum and the maximum of ten runs in milliseconds.
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart'
    as native;

Future<double> _time(Future<Object?> Function() body) async {
  final clock = Stopwatch()..start();
  await body();
  clock.stop();
  return clock.elapsedMicroseconds / 1000;
}

String _stats(List<double> times) {
  final sorted = [...times]..sort();
  final median = (sorted[4] + sorted[5]) / 2;
  return 'median ${median.toStringAsFixed(1)} min ${sorted.first.toStringAsFixed(1)} max ${sorted.last.toStringAsFixed(1)}';
}

void _expectCount(int got, int want) {
  if (got != want) throw StateError('listed $got, want $want');
}

Future<void> main() async {
  final root = await Directory.systemTemp.createTemp('cellar_layers_');
  final backend = native.FileSystemBackend(root.path);
  final cellar = Cellar.withBackends({'b': backend}, defaultBucket: 'b');
  await cellar.open();
  for (var i = 0; i < 3000; i++) {
    await backend.write(
      'dir${i % 10}/obj$i',
      Uint8List(100),
      const WriteOptions(contentType: 'text/plain', metadata: {'k': 'v'}),
    );
  }
  final scope = StorageScope(backend);

  Future<Object?> pagesWithInfo() async {
    var n = 0;
    String? cursor;
    do {
      final page = await backend.listPage(
        '',
        cursor: cursor,
        limit: 1000,
        withInfo: true,
      );
      n += page.entries.length;
      cursor = page.cursor;
    } while (cursor != null);
    _expectCount(n, 3000);
    return n;
  }

  Future<Object?> walkWithInfo() async {
    var n = 0;
    await for (final _ in backend.walk('', withInfo: true)) {
      n++;
    }
    _expectCount(n, 3000);
    return n;
  }

  Future<Object?> walkNoInfo() async {
    var n = 0;
    await for (final _ in backend.walk('')) {
      n++;
    }
    _expectCount(n, 3000);
    return n;
  }

  Future<Object?> scopeListWalk() async {
    final infos = await scope.list('');
    _expectCount(infos.length, 3000);
    return infos;
  }

  Future<Object?> cellarList() async {
    final infos = await cellar.list('');
    _expectCount(infos.length, 3000);
    return infos;
  }

  final arms = <String, Future<Object?> Function()>{
    'A pages of 1000 with info (old shape)': pagesWithInfo,
    'B backend walk with info': walkWithInfo,
    'C backend walk without info': walkNoInfo,
    'D scope.list (walk, collected)': scopeListWalk,
    'E Cellar.list (D plus sort)': cellarList,
  };
  for (final arm in arms.entries) {
    await arm.value(); // warm
  }
  for (final arm in arms.entries) {
    final times = <double>[];
    for (var run = 0; run < 10; run++) {
      times.add(await _time(arm.value));
    }
    print('LAYER ${arm.key}: ${_stats(times)}');
  }
  await cellar.dispose();
  await root.delete(recursive: true);
}
