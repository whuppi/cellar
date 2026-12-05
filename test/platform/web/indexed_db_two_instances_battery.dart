/// Two `IndexedDbBackend`s on one database, coordinated through Web Locks, in a
/// real browser: the cases of two tabs on one store, and a writer in a worker
/// whose death releases its generation. Invoked ONLY by the web runner.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/backends/indexed_db/web_locks_coordination.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../batteries/chunk_coordination_battery.dart';

var _databases = 0;

const Duration _bound = Duration(seconds: 20);

TwoInstanceStack _twoTabsStack([String? database]) {
  final name = database ?? 'cellar_two_tabs_${_databases++}';
  final a = IndexedDbBackend(dbName: name, chunkSize: 64);
  final b = IndexedDbBackend(dbName: name, chunkSize: 64);
  final raw = a.backing;
  return (
    a: a,
    b: b,
    records: () async =>
        (await raw.capabilities.chunkStore!.listKeys('')).toSet(),
    plant: (recordKey) => raw.write(recordKey, Uint8List(8)),
    close: () async {
      await a.dispose();
      await b.dispose();
    },
  );
}

/// A worker made from a Blob URL that takes the exclusive Web Lock [name]
/// and tells the page it holds it, then never lets go.
Future<web.Worker> _workerHolding(String name) async {
  const script = '''
self.onmessage = (event) => {
  navigator.locks.request(event.data, { mode: 'exclusive' }, () => {
    self.postMessage('held');
    return new Promise(() => {});
  });
};
''';
  final blob = web.Blob(
    [script.toJS].toJS,
    web.BlobPropertyBag(type: 'text/javascript'),
  );
  final url = web.URL.createObjectURL(blob);
  final worker = web.Worker(url.toJS);
  final held = Completer<void>();
  worker.onmessage = ((web.MessageEvent event) {
    if (!held.isCompleted) held.complete();
  }).toJS;
  worker.onerror = ((web.Event event) {
    if (!held.isCompleted) held.completeError(StateError('the worker failed'));
  }).toJS;
  worker.postMessage(name.toJS);
  await held.future.timeout(_bound);
  web.URL.revokeObjectURL(url);
  return worker;
}

/// Two instances of `IndexedDbBackend` on one database, and a worker.
void runIndexedDbTwoInstancesBattery() {
  runTwoInstanceStreamCases({'over IndexedDbBackend': _twoTabsStack});

  group('a writer in a worker', () {
    test('holds its generation while it lives, and a commit and a sweep leave '
        'its chunks; after it ends they remove them', () async {
      final dbName = 'cellar_worker_${_databases++}';
      final stack = _twoTabsStack(dbName);
      addTearDown(stack.close);
      const generation = 999999999999999;
      final planted = [
        stack.a.chunkKeyFor('k', generation, 0),
        stack.a.chunkKeyFor('k', generation, 1),
      ];
      for (final record in planted) {
        await stack.plant(record);
      }
      final worker = await _workerHolding(
        fillLockName(dbName, 'k', generation),
      );
      addTearDown(() => worker.terminate());

      await stack.b.write('k', Uint8List(100));
      await stack.a.sweep();
      expect(await stack.records(), containsAll(planted));

      worker.terminate();
      final stop = DateTime.now().add(_bound);
      while ((await stack.records()).any(planted.contains)) {
        if (DateTime.now().isAfter(stop)) {
          fail('the chunks of the ended worker were never removed');
        }
        await stack.a.sweep();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(await stack.b.read('k'), Uint8List(100));
    });
  });
}
