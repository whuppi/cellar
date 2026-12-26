/// Two `IndexedDbBackend`s on one database, coordinated through Web Locks, in a
/// real browser: a writer in a worker whose death releases its generation, and
/// a page with no Web Locks. Invoked ONLY by the web suite.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart' show Cellar;
import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show indexedDbBackendOpening, indexedDbBackendSettled;
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/step_log.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

const Duration _bound = Duration(seconds: 20);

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
  await held.future.boundedStep(_bound, 'the held call completes');
  web.URL.revokeObjectURL(url);
  return worker;
}

/// Every part row of [databaseName] as `key/generation/index`.
Future<Set<String>> _partIds(String databaseName) async => {
  for (final row in await rawPartRows(databaseName))
    '${row[0]}/${row[1]}/${row[2]}',
};

/// Two instances of `IndexedDbBackend` on one database, and a worker.
void runIndexedDbTwoInstancesBattery() {
  group('a writer in a worker', () {
    test('holds its generation while it lives, and a commit and a sweep leave '
        'its parts; after it ends they remove them', () async {
      final databaseName = 'cellar_worker_${_databases++}';
      await ensureStoreSchema(databaseName);
      const generation = '0123456789abcdef';
      final worker = await _workerHolding(
        generationLockName(databaseName, generation),
      );
      addTearDown(() => worker.terminate());
      final a = IndexedDbBackend(databaseName: databaseName);
      final b = IndexedDbBackend(databaseName: databaseName);
      addTearDown(() async {
        await a.dispose();
        await b.dispose();
      });
      final planted = ['k/$generation/0', 'k/$generation/1'];
      await rawPutPart(databaseName, 'k', generation, 0, Uint8List(8));
      await rawPutPart(databaseName, 'k', generation, 1, Uint8List(8));

      await b.write('k', Uint8List(100));
      await a.capabilities.leftovers!.sweep();
      expect(await _partIds(databaseName), containsAll(planted));

      worker.terminate();
      final release = await holdLock(
        globalLockManager()!,
        generationLockName(databaseName, generation),
      ).boundedStep(_bound, 'the ended worker\'s lock is free');
      await release!().boundedStep(_bound, 'the lock request ends');
      await a.capabilities.leftovers!.sweep().boundedStep(
        _bound,
        'the sweep removes the ended worker\'s parts',
      );
      expect((await _partIds(databaseName)).any(planted.contains), isFalse);
      expect(await b.read('k'), Uint8List(100));
    });
  });

  group('the sweep rechecks the record under the generation lock', () {
    tearDown(_restorePatches);

    test('a sweep never removes a part of a generation an object\'s record '
        'names, whatever moment its snapshot was taken', () async {
      final databaseName = 'cellar_sweep_${_databases++}';
      await ensureStoreSchema(databaseName);
      final writer = IndexedDbBackend(databaseName: databaseName);
      final sweeper = IndexedDbBackend(databaseName: databaseName);
      addTearDown(() async {
        await writer.dispose();
        await sweeper.dispose();
      });
      await indexedDbBackendOpening(writer);
      await indexedDbBackendOpening(sweeper);

      final partCommitted = Completer<void>();
      _patchPartPutCompletions(() {
        if (!partCommitted.isCompleted) partCommitted.complete();
      });
      final probeReached = Completer<void>();
      JSFunction? pendingProceed;
      _gateIfAvailableLockRequests((proceed) {
        pendingProceed = proceed;
        if (!probeReached.isCompleted) probeReached.complete();
      });

      final controller = StreamController<Uint8List>();
      final writeFuture = writer.writeStream('k', controller.stream);
      const total = 4 * 1024 * 1024;
      controller.add(Uint8List(total));
      await partCommitted.future.boundedStep(_bound, 'the part commits');

      final sweepFuture = sweeper.capabilities.leftovers!.sweep();
      await probeReached.future.boundedStep(
        _bound,
        'the sweep reaches its generation lock',
      );

      await controller.close();
      await writeFuture.boundedStep(_bound, 'the write commits');
      pendingProceed!.callAsFunction(null);
      await sweepFuture.boundedStep(_bound, 'the sweep finishes');

      final record = await rawObjectRecord(databaseName, 'k');
      expect(record, isNotNull);
      final rows = await rawPartRows(databaseName);
      expect(
        rows.where((row) => row[1] == record!['generation']),
        isNotEmpty,
        reason: 'the sweep removed the parts the record names',
      );
      expect(await writer.read('k'), hasLength(total));
    }, timeout: t(30));
  });

  group('dispose joins the work the backend started', () {
    tearDown(_restorePatches);

    test('dispose waits for the opening sweep to stop', () async {
      final databaseName = 'cellar_dispose_${_databases++}';
      await ensureStoreSchema(databaseName);
      await rawPutPart(databaseName, 'k', '0123456789abcdef', 0, Uint8List(8));
      final probeReached = Completer<void>();
      JSFunction? proceed;
      _gateIfAvailableLockRequests((pending) {
        proceed = pending;
        if (!probeReached.isCompleted) probeReached.complete();
      });
      final backend = IndexedDbBackend(databaseName: databaseName);
      var released = false;
      addTearDown(() async {
        if (!released) {
          released = true;
          proceed?.callAsFunction(null);
        }
        await backend.dispose();
      });
      expect(await backend.exists('__probe__'), isFalse);
      await probeReached.future.boundedStep(
        _bound,
        'the opening sweep reaches its generation lock',
      );
      var disposed = false;
      final disposing = backend.dispose().then((_) => disposed = true);
      await eventLoopTurn();
      expect(
        disposed,
        isFalse,
        reason: 'dispose waits for the opening sweep it started',
      );
      released = true;
      proceed!.callAsFunction(null);
      await disposing.boundedStep(_bound, 'dispose finishes');
      expect(disposed, isTrue);
    }, timeout: t(30));
  });

  group('a page with no Web Locks', () {
    const orphanId = 'gone/9999999999999999/0';

    /// A database that holds one part row no object names.
    Future<String> databaseWithGarbage(String prefix) async {
      final name = '${prefix}_${_databases++}';
      await ensureStoreSchema(name);
      await rawPutPart(name, 'gone', '9999999999999999', 0, Uint8List(8));
      return name;
    }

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
        onNotice: (notice) => notices.add(notice.message),
      );
      addTearDown(backend.dispose);
      await backend.write('k', Uint8List(100));
      expect(await backend.read('k'), Uint8List(100));
      await backend.delete('k');

      expect(notices, hasLength(1));
      expect(notices.single, contains('Web Locks'));
    });

    test('Cellar(onNotice:) hears once for the bucket, and a callback that '
        'throws fails no open and no write', () async {
      _shadowLocks();
      expect(globalLockManager(), isNull);
      final notices = <String>[];
      final cellar = Cellar(
        name: 'cellar_notice_${_databases++}',
        onNotice: (notice) => notices.add(notice.message),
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
      final heard = <Object>[];
      await runZonedGuarded(() async {
        await throwing.open();
        await throwing.write('k', Uint8List(10));
        expect(await throwing.read('k'), Uint8List(10));
        await throwing.dispose();
      }, (error, stack) => heard.add(error));
      expect(heard, everyElement(isA<StateError>()));
      expect(heard, hasLength(notices.length));
    });

    test(
      'a sweep without Web Locks leaves another instance\'s fill alone',
      () async {
        _shadowLocks();
        expect(globalLockManager(), isNull);
        final databaseName = 'cellar_sweep_no_locks_${_databases++}';
        await ensureStoreSchema(databaseName);
        final writer = IndexedDbBackend(databaseName: databaseName);
        final sweeper = IndexedDbBackend(databaseName: databaseName);
        addTearDown(() async {
          await writer.dispose();
          await sweeper.dispose();
        });
        await indexedDbBackendOpening(writer);
        await indexedDbBackendOpening(sweeper);
        addTearDown(_restorePatches);
        final partCommitted = Completer<void>();
        _patchPartPutCompletions(() {
          if (!partCommitted.isCompleted) partCommitted.complete();
        });
        final controller = StreamController<Uint8List>();
        final writeFuture = writer.writeStream('k', controller.stream);
        const total = 4 * 1024 * 1024;
        controller.add(Uint8List(total));
        await partCommitted.future.boundedStep(_bound, 'the part commits');
        expect(await rawObjectRecord(databaseName, 'k'), isNull);
        expect(await rawPartRows(databaseName), hasLength(1));
        await sweeper.capabilities.leftovers!.sweep();
        expect(
          await rawPartRows(databaseName),
          hasLength(1),
          reason: 'a sweep without Web Locks removed another instance\'s part',
        );
        await controller.close();
        await writeFuture.boundedStep(_bound, 'the write commits');
        expect(
          (await rawObjectRecord(databaseName, 'k'))?['generation'],
          isNotNull,
        );
        expect(await writer.read('k'), hasLength(total));
      },
      timeout: t(30),
    );

    test('a backend\'s first operation starts a sweep with locks, and none '
        'without', () async {
      final swept = await databaseWithGarbage('cellar_swept');
      final backend = await initDefaultBackend(name: swept);
      addTearDown(backend.dispose);
      // The opening step starts at the backend's first operation.
      expect(await backend.exists('anything'), isFalse);
      await indexedDbBackendSettled(backend);
      expect(await _partIds(swept), isNot(contains(orphanId)));

      final kept = await databaseWithGarbage('cellar_unswept');
      _shadowLocks();
      expect(globalLockManager(), isNull);
      final bare = await initDefaultBackend(name: kept);
      addTearDown(bare.dispose);
      // Opening the database is what a sweep would have started with; with
      // no locks the sweep leaves the orphan in place.
      expect(await bare.exists('anything'), isFalse);
      await indexedDbBackendSettled(bare);
      expect(await _partIds(kept), contains(orphanId));
    });

    final removals = <String, Future<void> Function(StorageBackend backend)>{
      'clear': (backend) => backend.capabilities.clearer!.clear(),
      'deletePrefix': (backend) => backend.deletePrefix('a/'),
    };
    final changes = {
      'delete': (StorageBackend backend) => backend.delete('a/one'),
      ...removals,
    };
    for (final MapEntry(key: name, value: change) in changes.entries) {
      test('$name without Web Locks is one transaction, and a page that ends '
          'after it leaves no part behind', () async {
        _shadowLocks();
        final databaseName = 'cellar_once_${_databases++}';
        final bare = IndexedDbBackend(databaseName: databaseName);
        addTearDown(bare.dispose);
        await bare.write('a/one', Uint8List(300000));
        if (name != 'delete') {
          await bare.write('a/two', Uint8List(1000));
          await bare.write('a/three', Uint8List(10));
        }
        await indexedDbBackendSettled(bare);
        addTearDown(_restorePatches);
        final opened = _endThePageAfter(1);
        await change(bare);
        _restorePatches();
        expect(await rawPartRows(databaseName), isEmpty);
        expect(opened(), 1, reason: 'read-write transactions asked for');
      }, timeout: t(30));
    }

    final replaces = <String, Future<void> Function(StorageBackend backend)>{
      'write': (backend) => backend.write('k', Uint8List(2000)),
      'writeStream': (backend) =>
          backend.writeStream('k', Stream.value(Uint8List(2000))),
      'copy': (backend) => backend.copy('from', 'k'),
      'copy onto itself': (backend) => backend.copy('k', 'k'),
      'move': (backend) => backend.capabilities.mover!.move('from', 'k'),
      'move to a new key': (backend) =>
          backend.capabilities.mover!.move('from', 'new'),
    };
    for (final MapEntry(key: name, value: replace) in replaces.entries) {
      test('$name without Web Locks un-names parts in its commit, and a page '
          'that ends after it leaves none of them behind', () async {
        _shadowLocks();
        final databaseName = 'cellar_replace_${_databases++}';
        final bare = IndexedDbBackend(databaseName: databaseName);
        addTearDown(bare.dispose);
        await bare.write('k', Uint8List(100));
        await bare.write('from', Uint8List(2000));
        await indexedDbBackendSettled(bare);
        addTearDown(_restorePatches);
        // One transaction for the new part, one for the commit.
        final opened = _endThePageAfter(2);
        await replace(bare);
        _restorePatches();
        await expectIndexedDbNoResidue(databaseName);
        expect(opened(), 2, reason: 'read-write transactions asked for');
        final key = name.endsWith('new key') ? 'new' : 'k';
        expect(
          await bare.read(key),
          hasLength(name.endsWith('itself') ? 100 : 2000),
        );
      }, timeout: t(30));

      test('$name without Web Locks leaves the parts a read of this page holds '
          'to the end of the read', () async {
        _shadowLocks();
        final databaseName = 'cellar_replace_${_databases++}';
        final bare = IndexedDbBackend(databaseName: databaseName);
        addTearDown(bare.dispose);
        const part = 4 * 1024 * 1024;
        for (final key in ['k', 'from']) {
          await bare.write(key, Uint8List(part + 10));
        }
        final reads = [
          for (final key in ['k', 'from']) StreamIterator(bare.readStream(key)),
        ];
        for (final read in reads) {
          expect(await read.moveNext(), isTrue);
        }
        await replace(bare);
        for (final read in reads) {
          var length = read.current.length;
          while (await read.moveNext()) {
            length += read.current.length;
          }
          expect(length, part + 10);
        }
        await expectIndexedDbNoResidue(databaseName);
      }, timeout: t(30));
    }

    test('a record this build cannot read fails neither a clear nor a '
        'deletePrefix without Web Locks', () async {
      for (final MapEntry(key: name, value: remove) in removals.entries) {
        _shadowLocks();
        final databaseName = 'cellar_damaged_${_databases++}';
        final bare = IndexedDbBackend(databaseName: databaseName);
        await bare.write('a/one', Uint8List(100));
        await bare.write('a/two', Uint8List(100));
        await rawPut(
          databaseName,
          'objects',
          'a/damaged'.toJS,
          JSObject()..setProperty('size'.toJS, 'many'.toJS),
        );
        await remove(bare);
        expect(await rawPartRows(databaseName), isEmpty, reason: name);
        expect(await bare.exists('a/damaged'), isFalse, reason: name);
        await bare.dispose();
      }
    }, timeout: t(30));

    test('a deletePrefix and a delete without Web Locks leave the parts of a '
        'generation with a kept row', () async {
      _shadowLocks();
      final databaseName = 'cellar_kept_${_databases++}';
      final bare = IndexedDbBackend(databaseName: databaseName);
      addTearDown(bare.dispose);
      for (final key in ['a/kept', 'a/gone', 'k']) {
        await bare.write(key, Uint8List(100));
      }
      final generations = {
        for (final [key, generation, _] in await rawPartRows(databaseName))
          key! as String: generation! as String,
      };
      for (final key in ['a/kept', 'k']) {
        await rawPut(
          databaseName,
          'reserved',
          'kept/${generations[key]}'.toJS,
          true.toJS,
        );
      }
      await bare.deletePrefix('a/');
      await bare.delete('k');
      expect(await rawPartRows(databaseName), [
        ['a/kept', generations['a/kept'], 0],
        ['k', generations['k'], 0],
      ]);
    }, timeout: t(30));

    for (final MapEntry(key: name, value: remove) in removals.entries) {
      test('$name without Web Locks frees the bytes of the objects it removed, '
          'and leaves the parts no commit named', () async {
        _shadowLocks();
        final databaseName = await databaseWithGarbage('cellar_freed');
        final bare = IndexedDbBackend(databaseName: databaseName);
        addTearDown(bare.dispose);
        await bare.write('a/one', Uint8List(300000));
        await bare.write('a/two', Uint8List(1000));
        await bare.write('a/none', Uint8List(0));
        await bare.write('b', Uint8List(10));
        // Parts that no record names lie between the ones that go: before and
        // after an object's own, and under a key with no object.
        const strays = ['0000000000000000', 'ffffffffffffffff'];
        for (final generation in strays) {
          for (final key in ['a/one', 'a/p']) {
            await rawPutPart(databaseName, key, generation, 0, Uint8List(1));
          }
        }
        await remove(bare);
        expect(await _partIds(databaseName), [
          for (final key in ['a/one', 'a/p'])
            for (final generation in strays) '$key/$generation/0',
          if (name == 'deletePrefix') startsWith('b/'),
          orphanId,
        ]);
        expect(
          (await bare.listPage('', limit: 10)).entries,
          hasLength(name == 'clear' ? 0 : 1),
        );
      }, timeout: t(30));

      test('$name without Web Locks leaves another instance\'s fill alone, and '
          'its commit lands', () async {
        _shadowLocks();
        final databaseName = 'cellar_fill_${_databases++}';
        final writer = IndexedDbBackend(databaseName: databaseName);
        final remover = IndexedDbBackend(databaseName: databaseName);
        addTearDown(writer.dispose);
        addTearDown(remover.dispose);
        await remover.write('a/k', Uint8List(100));
        addTearDown(_restorePatches);
        final partCommitted = Completer<void>();
        _patchPartPutCompletions(() {
          if (!partCommitted.isCompleted) partCommitted.complete();
        });
        final controller = StreamController<Uint8List>();
        final written = writer.writeStream('a/k', controller.stream);
        const total = 4 * 1024 * 1024;
        controller.add(Uint8List(total));
        await partCommitted.future.boundedStep(_bound, 'the part commits');
        await remove(remover);
        expect(await rawPartRows(databaseName), hasLength(1));
        await controller.close();
        await written.boundedStep(_bound, 'the write commits');
        expect(await writer.read('a/k'), hasLength(total));
      }, timeout: t(30));

      test(
        '$name without Web Locks under an open stream of this page: the '
        'stream ends whole, and its bytes go when the last reader closes',
        () async {
          _shadowLocks();
          final databaseName = 'cellar_owed_${_databases++}';
          final bare = IndexedDbBackend(databaseName: databaseName);
          addTearDown(bare.dispose);
          const total = 4 * 1024 * 1024 + 5;
          await bare.write('a/k', Uint8List(total)..[total - 1] = 7);
          final read = StreamIterator(bare.readStream('a/k'));
          expect(await read.moveNext(), isTrue);
          final got = BytesBuilder()..add(read.current);
          final handle = await bare.capabilities.materializer!.materialize(
            'a/k',
          );
          await remove(bare);
          expect(await bare.exists('a/k'), isFalse);
          expect(await rawPartRows(databaseName), hasLength(2));
          while (await read.moveNext()) {
            got.add(read.current);
          }
          final bytes = got.takeBytes();
          expect(bytes, hasLength(total));
          expect(bytes.last, 7);
          expect(
            await rawPartRows(databaseName),
            hasLength(2),
            reason: 'the handle still holds them',
          );
          await handle.dispose();
          expect(await rawPartRows(databaseName), isEmpty);
        },
        timeout: t(30),
      );
    }

    // Without Web Locks a reader of another instance is not seen, so a delete
    // takes the parts it reads. Its stream took each part as a Blob before that.
    // A browser may keep the bytes of such a Blob or lose them with the row, and
    // Safari has done both. Whichever it does, the reader gets bytes of its own
    // object alone, and never a short stream that says nothing.
    for (final (how, end) in [
      ('the delete lands after its last byte: whole', _End.whole),
      (
        'the browser loses the bytes with the rows: a ReadError after a part of '
            'them',
        _End.cut,
      ),
      ('this browser decides: whole, or that ReadError', _End.either),
    ]) {
      test('a stream of another instance under a delete without Web Locks, '
          '$how', () async {
        _shadowLocks();
        final databaseName = 'cellar_under_${_databases++}';
        final reader = IndexedDbBackend(databaseName: databaseName);
        final remover = IndexedDbBackend(databaseName: databaseName);
        addTearDown(reader.dispose);
        addTearDown(remover.dispose);
        const part = 4 * 1024 * 1024;
        final old = Uint8List(3 * part);
        for (var i = 0; i < old.length; i++) {
          old[i] = i % 251;
        }
        final next = Uint8List(3 * part)..fillRange(0, 3 * part, 0xFF);
        await reader.write('k', old);

        final read = StreamIterator(reader.readStream('k'));
        final got = BytesBuilder();
        expect(await read.moveNext(), isTrue);
        got.add(read.current);
        while (end == _End.whole && got.length < old.length) {
          expect(await read.moveNext(), isTrue);
          got.add(read.current);
        }
        final before = got.length;
        await remover.delete('k');
        expect(await rawPartRows(databaseName), isEmpty);
        await remover.write('k', next);
        if (end == _End.cut) _loseBlobs();

        Object? error;
        try {
          while (await read.moveNext()) {
            got.add(read.current);
          }
        } catch (caught) {
          error = caught;
        }
        final bytes = got.takeBytes();
        expect(bytes.length, lessThanOrEqualTo(old.length));
        for (var i = 0; i < bytes.length; i++) {
          if (bytes[i] == old[i]) continue;
          fail('byte $i of ${bytes.length} is not of the object it read');
        }
        final readError = isA<ReadError>().having((e) => e.key, 'key', 'k');
        switch (end) {
          case _End.whole:
            expect(error, isNull);
          case _End.cut:
            expect(error, readError);
            expect(bytes.length, greaterThan(before));
            expect(bytes.length, lessThan(old.length));
          case _End.either:
            expect(error, anyOf(isNull, readError));
        }
        if (error == null) expect(bytes, hasLength(old.length));
        _keepBlobs();
        expect(await reader.read('k'), orderedEquals(next));
      }, timeout: t(60));
    }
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

JSObject _prototype(String className) => globalContext
    .getProperty<JSObject>(className.toJS)
    .getProperty<JSObject>('prototype'.toJS);

final _originals = <(JSObject, String), JSAny?>{};

void _patch(JSObject prototype, String method, JSAny? replacement) {
  _originals.putIfAbsent((
    prototype,
    method,
  ), () => prototype.getProperty<JSAny?>(method.toJS));
  prototype.setProperty(method.toJS, replacement);
}

void _restorePatches() {
  _originals.forEach((target, original) {
    target.$1.setProperty(target.$2.toJS, original);
  });
  _originals.clear();
}

JSFunction _afterCall(
  JSFunction original,
  void Function(JSObject self, JSAny? result, JSObject args) hook,
) {
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'hook'.toJS,
        'return function () {'
                ' var result = original.apply(this, arguments);'
                ' hook(this, result, arguments);'
                ' return result; };'
            .toJS,
      );
  return factory.callAsFunction(null, original, hook.toJS)! as JSFunction;
}

/// Calls [onCommit] when the transaction of a put on the `parts` store commits.
void _patchPartPutCompletions(void Function() onCommit) {
  final proto = _prototype('IDBObjectStore');
  _patch(
    proto,
    'put',
    _afterCall(proto.getProperty<JSFunction>('put'.toJS), (self, result, args) {
      if ((self as web.IDBObjectStore).name != 'parts' || result == null) {
        return;
      }
      final tx = (result as web.IDBRequest).transaction;
      tx?.callMethod(
        'addEventListener'.toJS,
        'complete'.toJS,
        ((web.Event _) => onCommit()).toJS,
      );
    }),
  );
}

/// Lets [changes] read-write transactions open and refuses every later one, as
/// when the page ends after the last of them has committed. Answers how many
/// were asked for.
int Function() _endThePageAfter(int changes) {
  final proto = _prototype('IDBDatabase');
  final original = proto.getProperty<JSFunction>('transaction'.toJS);
  var asked = 0;
  bool refuse() => ++asked > changes;
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'refuse'.toJS,
        'return function (stores, mode, options) {'
                ' if (mode === "readwrite" && refuse()) {'
                ' throw new DOMException("the page has ended", "InvalidStateError"); }'
                ' return original.apply(this, arguments); };'
            .toJS,
      );
  _patch(
    proto,
    'transaction',
    factory.callAsFunction(null, original, refuse.toJS),
  );
  return () => asked;
}

/// Holds every `ifAvailable` Web Lock request before it reaches the browser,
/// handing its proceed function to [onHeld].
void _gateIfAvailableLockRequests(void Function(JSFunction proceed) onHeld) {
  final locks = _navigator.getProperty<JSObject>('locks'.toJS);
  final proto = globalContext
      .getProperty<JSObject>('Object'.toJS)
      .callMethod<JSObject>('getPrototypeOf'.toJS, locks);
  final original = proto.getProperty<JSFunction>('request'.toJS);
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'hook'.toJS,
        'return function(name, options, callback) {'
                ' if (!(options && options.ifAvailable)) {'
                '   return original.apply(this, arguments); }'
                ' var self = this, args = arguments;'
                ' return new Promise(function(resolve, reject) {'
                '   hook(function() { try {'
                '     resolve(original.apply(self, args));'
                '   } catch (e) { reject(e); } });'
                ' });'
                '};'
            .toJS,
      );
  _patch(proto, 'request', factory.callAsFunction(null, original, onHeld.toJS));
}

/// How a stream ends whose object another instance deletes under it.
enum _End { whole, cut, either }

JSObject get _blobClass => globalContext
    .getProperty<JSObject>('Blob'.toJS)
    .getProperty<JSObject>('prototype'.toJS);

JSFunction? _blobStream;

/// Makes the stream of every Blob give its first 1000 bytes and then fail with
/// the `NotFoundError` of a browser that no longer has them, until [_keepBlobs]
/// or the end of the test.
void _loseBlobs() {
  final original = _blobClass.getProperty<JSFunction>('stream'.toJS);
  _blobStream = original;
  addTearDown(_keepBlobs);
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'return function () {'
                ' const head = this.slice(0, 1000);'
                ' let given = false;'
                ' return new ReadableStream({ async pull(controller) {'
                '   if (given) {'
                '     controller.error(new DOMException("gone", "NotFoundError"));'
                '     return;'
                '   }'
                '   given = true;'
                '   controller.enqueue(new Uint8Array(await head.arrayBuffer()));'
                ' } }, { highWaterMark: 0 }); };'
            .toJS,
      );
  _blobClass.setProperty('stream'.toJS, factory.callAsFunction());
}

/// Puts the browser's own stream of a Blob back.
void _keepBlobs() {
  final original = _blobStream;
  if (original == null) return;
  _blobStream = null;
  _blobClass.setProperty('stream'.toJS, original);
}
