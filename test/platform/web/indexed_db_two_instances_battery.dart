/// Two `IndexedDbBackend`s on one database, coordinated through Web Locks, in a
/// real browser: the cases of two tabs on one store, and a writer in a worker
/// whose death releases its generation. Invoked ONLY by the web runner.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/cellar.dart' show Cellar;
import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/backends/indexed_db/web_locks_coordination.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../batteries/chunk_coordination_battery.dart';

var _databases = 0;

const Duration _bound = Duration(seconds: 20);

TwoInstanceStack _twoTabsStack([String? database]) {
  final name = database ?? 'cellar_two_tabs_${_databases++}';
  final a = IndexedDbBackend(databaseName: name, chunkSize: 64);
  final b = IndexedDbBackend(databaseName: name, chunkSize: 64);
  final raw = a.inner;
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
      final databaseName = 'cellar_worker_${_databases++}';
      final stack = _twoTabsStack(databaseName);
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
        fillLockName(databaseName, 'k', generation),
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

  group('a page with no Web Locks', () {
    const orphan = 'orphan__g999999999999999__c0';

    /// A database that holds one chunk record no object names.
    Future<String> databaseWithGarbage(String prefix) async {
      final name = '${prefix}_${_databases++}';
      final planter = IndexedDbBackend(databaseName: name, chunkSize: 64);
      await planter.inner.write(orphan, Uint8List(8));
      await planter.dispose();
      return name;
    }

    Future<Set<String>> recordsOf(StorageBackend backend) async =>
        (await (backend as IndexedDbBackend).inner.capabilities.chunkStore!
                .listKeys(''))
            .toSet();

    tearDown(() {
      _restoreLocks();
      expect(
        globalLockManager(),
        isNotNull,
        reason: 'the shadow over navigator.locks is removed',
      );
    });

    test('a backend with no locks tells onNotice once, coordinates nothing '
        'across instances, and still reads and writes', () async {
      _shadowLocks();
      expect(globalLockManager(), isNull);
      final notices = <String>[];

      final backend = IndexedDbBackend(
        databaseName: 'cellar_no_locks_${_databases++}',
        chunkSize: 64,
        onNotice: notices.add,
      );
      addTearDown(backend.dispose);
      await backend.write('k', Uint8List(100));
      expect(await backend.read('k'), Uint8List(100));
      await backend.delete('k');

      expect(notices, hasLength(1));
      expect(backend.coordination.acrossInstances, isFalse);
    });

    test('Cellar(onNotice:) hears once for the bucket, and a callback that '
        'throws fails no open and no write', () async {
      _shadowLocks();
      expect(globalLockManager(), isNull);
      final notices = <String>[];
      final cellar = Cellar(
        name: 'cellar_notice_${_databases++}',
        onNotice: notices.add,
      );
      await cellar.open();
      await cellar.write('k', Uint8List(10));
      await cellar.write('k', Uint8List(20));
      await cellar.dispose();
      final locksNotices = notices.where((m) => m.contains('Web Locks'));
      expect(locksNotices, hasLength(1));
      expect(
        notices,
        everyElement(
          anyOf(contains('Web Locks'), contains('requestPersistence')),
        ),
      );
      expect(
        notices.where((m) => m.contains('requestPersistence')).length,
        lessThanOrEqualTo(1),
      );

      final throwing = Cellar(
        name: 'cellar_notice_${_databases++}',
        onNotice: (_) => throw StateError('the callback failed'),
      );
      await throwing.open();
      await throwing.write('k', Uint8List(10));
      expect(await throwing.read('k'), Uint8List(10));
      await throwing.dispose();
    });

    test(
      'initDefaultBackend starts a sweep with locks, and none without',
      () async {
        final swept = await databaseWithGarbage('cellar_swept');
        final backend = await initDefaultBackend(name: swept);
        addTearDown(backend.dispose);
        final stop = DateTime.now().add(_bound);
        while ((await recordsOf(backend)).contains(orphan)) {
          if (DateTime.now().isAfter(stop)) {
            fail('the sweep with locks never removed the garbage');
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        final kept = await databaseWithGarbage('cellar_unswept');
        _shadowLocks();
        expect(globalLockManager(), isNull);
        final bare = await initDefaultBackend(name: kept);
        addTearDown(bare.dispose);
        // Opening the database is what a sweep would have started with; the
        // wait is longer than the sweep above took to finish.
        expect(await bare.exists('anything'), isFalse);
        await Future<void>.delayed(const Duration(milliseconds: 500));

        expect(await recordsOf(bare), contains(orphan));
      },
    );
  });
}

/// Makes `navigator.locks` undefined with an own property, as a page that is
/// not a secure context has it.
void _shadowLocks() {
  final descriptor = JSObject()
    ..setProperty('value'.toJS, globalContext.getProperty('undefined'.toJS))
    ..setProperty('configurable'.toJS, true.toJS);
  globalContext.getProperty<JSObject>('Object'.toJS).callMethodVarArgs(
    'defineProperty'.toJS,
    [_navigator, 'locks'.toJS, descriptor],
  );
}

/// Removes the shadow over `navigator.locks`: `delete navigator.locks`.
void _restoreLocks() {
  globalContext.getProperty<JSObject>('Reflect'.toJS).callMethodVarArgs(
    'deleteProperty'.toJS,
    [_navigator, 'locks'.toJS],
  );
}

JSObject get _navigator =>
    globalContext.getProperty<JSObject>('navigator'.toJS);
