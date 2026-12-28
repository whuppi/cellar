/// Volumes on IndexedDB: a database cellar names for the key, registered in a
/// store no object operation reads, deleted by tombstone so that no call waits
/// for an engine. Browser-only; invoked ONLY by the web suite.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show IndexedDbBackend, VolumeHost;
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart'
    show copyLockName, globalLockManager, holdLock;
import 'package:cellar/src/backends/indexed_db/format/indexed_db_schema.dart'
    show databaseVersionOf, indexedDbSchemaVersion;
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show
        indexedDbBackendCanCreateWritable,
        indexedDbBackendSettled,
        indexedDbBackendWithSeams;
import 'package:cellar/src/backends/indexed_db/store/volume_host.dart'
    show volumeCopyBeforeCommit, volumeSizeBeforeRead;
import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/bytes_by.dart';
import '../../harness/step_log.dart';
import '../../harness/timeouts.dart';
import 'refusing_files.dart';
import 'indexed_db_helpers.dart' show rawGet, rawPut;

const _bound = Duration(seconds: 10);

var _databases = 0;
final _knownDatabases = <String>{};

web.IDBFactory get _factory => web.window.self.indexedDB;

Future<List<String>> _databaseNames() async {
  final names = <String>{..._knownDatabases};
  for (final database in [..._knownDatabases]) {
    names.addAll(await _reservedDatabaseNames(database));
  }
  final existing = <String>[];
  for (final name in names) {
    if (await _databaseExists(name)) {
      existing.add(name);
    }
  }
  return existing;
}

Future<bool> _databaseExists(String name) async {
  final opened = Completer<bool>();
  final request = _factory.open(name);
  var missing = false;
  request.onupgradeneeded = ((web.Event event) {
    missing = true;
    request.transaction?.abort();
  }).toJS;
  request.onsuccess = ((web.Event event) {
    (request.result as web.IDBDatabase).close();
    if (!opened.isCompleted) opened.complete(!missing);
  }).toJS;
  request.onerror = ((web.Event event) {
    if (!opened.isCompleted) opened.complete(!missing);
  }).toJS;
  return opened.future.boundedStep(_bound, 'the database lookup completes');
}

Future<List<String>> _reservedDatabaseNames(String name) async {
  // A database that is gone is never created by looking: the upgrade a
  // missing name would run is aborted, and it holds no names.
  final opened = Completer<web.IDBDatabase?>();
  final request = _factory.open(name);
  var missing = false;
  request.onupgradeneeded = ((web.Event event) {
    missing = true;
    request.transaction?.abort();
  }).toJS;
  request.onsuccess = ((web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }).toJS;
  request.onerror = ((web.Event event) {
    if (opened.isCompleted) return;
    if (missing) {
      opened.complete(null);
    } else {
      opened.completeError('the database could not open');
    }
  }).toJS;
  final db = await opened.future.boundedStep(_bound, 'the database opens');
  if (db == null) return const [];
  if (!db.objectStoreNames.contains('reserved')) {
    db.close();
    return const [];
  }
  try {
    final request = db
        .transaction('reserved'.toJS)
        .objectStore('reserved')
        .getAll();
    final done = Completer<List<String>>();
    request.onsuccess = ((web.Event event) {
      final names = <String>[];
      for (final value in (request.result! as JSArray<JSAny?>).toDart) {
        final record = value.dartify();
        if (record is Map<Object?, Object?> && record['name'] is String) {
          names.add(record['name'] as String);
        }
      }
      done.complete(names);
    }).toJS;
    request.onerror = ((web.Event event) {
      done.completeError('the database records could not be read');
    }).toJS;
    return await done.future.boundedStep(_bound, 'the records read');
  } finally {
    db.close();
  }
}

/// The records the engine still reads through its open connection [db]. A
/// database whose delete waits for that connection is the engine's until it
/// closes: this is what the wait is for. Whether the browser still lists such
/// a database is its own business (Firefox 126 does not, later ones do).
Future<int> _engineCounts(web.IDBDatabase db) async {
  final done = Completer<int>();
  final request = db.transaction('records'.toJS).objectStore('records').count();
  request.onsuccess = (web.Event event) {
    done.complete((request.result as JSNumber).toDartInt);
  }.toJS;
  request.onerror = (web.Event event) {
    done.completeError('the engine could not read its database');
  }.toJS;
  return done.future.boundedStep(_bound, 'the call completes');
}

/// What an engine does: creates the database [name] with one store, puts
/// [bytes] bytes in it, and leaves the connection open, as an engine does.
/// The connection does not close on a version change, so a delete of the
/// database waits for it.
Future<web.IDBDatabase> _engineOpens(String name, {int bytes = 10}) async {
  _knownDatabases.add(name);
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(name, 1);
  request.onupgradeneeded = (web.IDBVersionChangeEvent event) {
    (request.result as web.IDBDatabase).createObjectStore('records');
  }.toJS;
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  request.onerror = (web.Event event) {
    opened.completeError('the engine could not open $name');
  }.toJS;
  final db = await opened.future.boundedStep(_bound, 'the database opens');
  final tx = db.transaction('records'.toJS, 'readwrite');
  final done = Completer<void>();
  tx.oncomplete = (web.Event event) {
    done.complete();
  }.toJS;
  tx.objectStore('records').put(Uint8List(bytes).toJS, 'k'.toJS);
  await done.future.boundedStep(_bound, 'the call completes');
  return db;
}

/// The length of the bytes at key `k` of the store `records` in the database
/// [name], read on a connection of its own.
Future<int> _engineReads(String name) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(name);
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future.boundedStep(_bound, 'the database opens');
  try {
    final get = db
        .transaction('records'.toJS, 'readonly')
        .objectStore('records')
        .get('k'.toJS);
    final done = Completer<int>();
    get.onsuccess = (web.Event event) {
      done.complete((get.result! as JSUint8Array).toDart.lengthInBytes);
    }.toJS;
    return await done.future.boundedStep(_bound, 'the call completes');
  } finally {
    db.close();
  }
}

/// Every key of the store [store] of the bucket database [databaseName].
Future<List<String>> _storeKeys(String databaseName, String store) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(databaseName);
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future.boundedStep(_bound, 'the database opens');
  try {
    final keys = db
        .transaction(store.toJS, 'readonly')
        .objectStore(store)
        .getAllKeys();
    final done = Completer<List<String>>();
    keys.onsuccess = (web.Event event) {
      done.complete([
        for (final key in (keys.result! as JSArray<JSAny?>).toDart)
          (key! as JSString).toDart,
      ]);
    }.toJS;
    return await done.future.boundedStep(_bound, 'the call completes');
  } finally {
    db.close();
  }
}

/// Puts [name] among the tombstones of the bucket database [databaseName] straight
/// through the browser, as a delete (or, with [kind] `copy`, a copy) that a
/// closing tab left would have, put at [putAt] (now by default).
Future<void> _plantTombstone(
  String databaseName,
  String name, {
  String kind = 'delete',
  DateTime? putAt,
}) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(databaseName);
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future.boundedStep(_bound, 'the database opens');
  try {
    final tx = db.transaction('reserved'.toJS, 'readwrite');
    final done = Completer<void>();
    tx.oncomplete = (web.Event event) {
      done.complete();
    }.toJS;
    tx
        .objectStore('reserved')
        .put(
          {
            'name': name,
            'kind': kind,
            'putAt': (putAt ?? DateTime.now()).toUtc().millisecondsSinceEpoch,
          }.jsify(),
          'volumes/.tombstone/$name'.toJS,
        );
    await done.future.boundedStep(_bound, 'the call completes');
  } finally {
    db.close();
  }
}

/// Every row of the reserved store of [databaseName] under the volumes
/// kind, with the kind prefix stripped.
Future<List<String>> _reservedVolumeKeys(String databaseName) async => [
  for (final key in await _storeKeys(databaseName, 'reserved'))
    if (key.startsWith('volumes/')) key.substring('volumes/'.length),
];

/// Deletes the volume record [key] of the reserved store of [databaseName]
/// straight through the browser.
Future<void> _deleteVolumeRecord(String databaseName, String key) =>
    _deleteRecord(databaseName, 'reserved', 'volumes/$key');

/// Deletes the record [key] of the object store [store] of the bucket
/// database [databaseName] straight through the browser.
Future<void> _deleteRecord(
  String databaseName,
  String store,
  String key,
) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(databaseName);
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future.boundedStep(_bound, 'the database opens');
  try {
    final tx = db.transaction(store.toJS, 'readwrite');
    final done = Completer<void>();
    tx.oncomplete = (web.Event event) {
      done.complete();
    }.toJS;
    tx.objectStore(store).delete(key.toJS);
    await done.future.boundedStep(_bound, 'the call completes');
  } finally {
    db.close();
  }
}

/// The version and the object store names of the database [name].
Future<(int, List<String>)> _shapeOf(String name) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(name);
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future.boundedStep(_bound, 'the database opens');
  try {
    return (
      db.version,
      [
        for (var i = 0; i < db.objectStoreNames.length; i++)
          db.objectStoreNames.item(i)!,
      ]..sort(),
    );
  } finally {
    db.close();
  }
}

/// Makes the database [name] at [version] with the object stores [stores],
/// and puts one record in each, as an older build would have left it.
Future<void> _makeOldDatabase(
  String name,
  int version,
  List<String> stores,
) async {
  final opened = Completer<web.IDBDatabase>();
  final request = _factory.open(name, version);
  request.onupgradeneeded = (web.IDBVersionChangeEvent event) {
    final db = request.result as web.IDBDatabase;
    for (final store in stores) {
      db.createObjectStore(store);
    }
  }.toJS;
  request.onsuccess = (web.Event event) {
    opened.complete(request.result as web.IDBDatabase);
  }.toJS;
  final db = await opened.future.boundedStep(_bound, 'the database opens');
  try {
    final tx = db.transaction(
      [for (final store in stores) store.toJS].toJS,
      'readwrite',
    );
    final done = Completer<void>();
    tx.oncomplete = (web.Event event) {
      done.complete();
    }.toJS;
    for (final store in stores) {
      tx.objectStore(store).put('old'.toJS, 'k'.toJS);
    }
    await done.future.boundedStep(_bound, 'the call completes');
  } finally {
    db.close();
  }
}

/// The tombstone keys of the bucket database [databaseName].
Future<List<String>> _tombstoneKeys(String databaseName) async =>
    (await _reservedVolumeKeys(databaseName))
        .where((key) => key.startsWith('.tombstone/'))
        .toList();

/// A device clock a test moves: its wall time is fixed and its monotonic
/// reading stands still.
final class _DeviceClock implements Clock {
  _DeviceClock(this.wall);

  final DateTime wall;

  @override
  DateTime now() => wall;

  @override
  Duration monotonic() => Duration.zero;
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

void runVolumesBattery() {
  group('Volumes on IndexedDB', () {
    late String databaseName;
    late IndexedDbBackend backend;
    late VolumeHost volumes;
    final held = <web.IDBDatabase>[];

    IndexedDbBackend open(String name) {
      _knownDatabases.add(name);
      final made = IndexedDbBackend(databaseName: name);
      addTearDown(made.dispose);
      return made;
    }

    setUp(() {
      databaseName = 'cellar_volumes_${_databases++}';
      backend = open(databaseName);
      volumes = backend.capabilities.volumes!;
    });

    tearDown(() async {
      for (final db in held) {
        db.close();
      }
      held.clear();
      for (final name in await _databaseNames()) {
        if (name.startsWith(databaseName)) {
          final request = _factory.deleteDatabase(name);
          request.onsuccess = (web.Event event) {}.toJS;
        }
      }
    });

    Future<web.IDBDatabase> engineOpens(String name, {int bytes = 10}) async {
      final db = await _engineOpens(name, bytes: bytes);
      held.add(db);
      return db;
    }

    group('the folder form, beside an open engine', () {
      tearDown(() async {
        await _removeFolder(
          'cellar-volumes/d-${Uri.encodeComponent(databaseName)}',
        );
      });

      test('law 4: a delete with the engine closed removes the folder, and the '
          'next create is another folder', () async {
        final first = await volumes.create(
          'f/a',
          form: VolumeForm.directory,
        ) as VolumeOpfsDirectory;
        expect(await _folderAt(first.path), isNotNull);

        await volumes.delete('f/a');
        await indexedDbBackendSettled(backend);
        expect(await _folderAt(first.path), isNull);
        expect(await volumes.keys('f/'), isEmpty);
        final second = await volumes.create(
          'f/a',
          form: VolumeForm.directory,
        ) as VolumeOpfsDirectory;
        expect(second.path, isNot(first.path));
      }, timeout: t(10));

      test('law 5: a delete with a synchronous handle open in a worker returns '
          'without waiting; after the worker closes, a sweep removes the old '
          'folder, whether the first removal succeeded or was refused', () async {
        final worker = _holdingWorker();
        addTearDown(() => worker.terminate());
        if (await _workerAsk(worker, _message('probe')) != 'yes') {
          markTestSkipped(
            'this browser has no FileSystemFileHandle.createSyncAccessHandle '
            'in a worker, so no engine can hold a synchronous handle open here',
          );
          return;
        }
        final first = await volumes.create(
          'f/b',
          form: VolumeForm.directory,
        ) as VolumeOpfsDirectory;
        expect(await _workerAsk(worker, _message('open', first.path)), 'open');

        await volumes
            .delete('f/b')
            .boundedStep(
              _bound,
              'the delete returns without waiting for the open handle',
            );

        expect(await volumes.keys('f/'), isEmpty);
        final second = await volumes.create(
          'f/b',
          form: VolumeForm.directory,
        ) as VolumeOpfsDirectory;
        expect(second.path, isNot(first.path));
        expect(await _workerAsk(worker, _message('close')), 'closed');

        await backend.capabilities.leftovers!.sweep();
        expect(await _folderAt(first.path), isNull);
      }, timeout: t(20));

      test('law 7: a clear with a folder held in a worker returns in bounded time; '
          'after the worker closes, a sweep removes the folder', () async {
        final worker = _holdingWorker();
        addTearDown(() => worker.terminate());
        if (await _workerAsk(worker, _message('probe')) != 'yes') {
          markTestSkipped(
            'this browser has no FileSystemFileHandle.createSyncAccessHandle '
            'in a worker, so no engine can hold a synchronous handle open here',
          );
          return;
        }
        final held = await volumes.create(
          'f/c',
          form: VolumeForm.directory,
        ) as VolumeOpfsDirectory;
        expect(await _workerAsk(worker, _message('open', held.path)), 'open');
        await volumes.delete('f/c');

        await backend.capabilities.clearer!.clear().boundedStep(
          _bound,
          'clear returns with the folder held',
        );
        await backend.capabilities.leftovers!.sweep().boundedStep(
          _bound,
          'a sweep returns with the folder held',
        );

        expect(await _workerAsk(worker, _message('close')), 'closed');
        await backend.capabilities.leftovers!.sweep();
        expect(await _folderAt(held.path), isNull);
      }, timeout: t(20));

      test('law 6: a copy fills the destination; a second instance sweeping '
          'meanwhile leaves it alone; a copy that fails before its commit is '
          'removed by the next sweep', () async {
        final source = await volumes.create(
          'src',
          form: VolumeForm.directory,
        ) as VolumeOpfsDirectory;
        if (!indexedDbBackendCanCreateWritable()) {
          await expectLater(
            volumes.copyTo('src', volumes, 'dst'),
            throwsA(isA<CapabilityMissingError>()),
          );
          expect(await volumes.keys('dst'), isEmpty);
          expect(await volumes.keys('src'), ['src']);
          return;
        }
        await _writeFile(source.path, 'data', [1, 2, 3]);
        final other = open(databaseName);
        addTearDown(other.dispose);
        var folders = <String>[];
        volumeCopyBeforeCommit = (destKey) async {
          folders = await _incarnationFolders(databaseName);
          await other.capabilities.leftovers!.sweep();
          expect(
            await _incarnationFolders(databaseName),
            folders,
            reason: 'the sweep left the copy filling its folder alone',
          );
        };
        addTearDown(() => volumeCopyBeforeCommit = null);

        await volumes.copyTo('src', volumes, 'dst');

        expect(folders.length, 2, reason: 'the source and the copy filling');
        expect(await volumes.keys('dst'), ['dst']);
        final destination = await volumes.create(
          'dst',
          form: VolumeForm.directory,
        ) as VolumeOpfsDirectory;
        expect(await _readFile(destination.path, 'data'), [1, 2, 3]);

        volumeCopyBeforeCommit = (destKey) async {
          throw StateError('the copy died before its commit');
        };
        await expectLater(
          volumes.copyTo('src', volumes, 'dead'),
          throwsA(isA<StateError>()),
        );
        expect(await volumes.keys('dead'), isEmpty);
        await backend.capabilities.leftovers!.sweep();
        expect(await _incarnationFolders(databaseName), hasLength(2));
      }, timeout: t(20));

      test(
        'law 7: a file of the source that changes while the copy runs fails '
        'the copy with VolumeInUseError, and no destination exists',
        () async {
          final source = await volumes.create(
            'net',
            form: VolumeForm.directory,
          ) as VolumeOpfsDirectory;
          if (!indexedDbBackendCanCreateWritable()) {
            await expectLater(
              volumes.copyTo('net', volumes, 'net2'),
              throwsA(isA<CapabilityMissingError>()),
            );
            expect(await volumes.keys('net2'), isEmpty);
            return;
          }
          await _writeFile(source.path, 'data', [1, 2, 3]);
          volumeCopyBeforeCommit = (destKey) async {
            await _writeFile(source.path, 'data', [1, 2, 3, 4]);
          };
          addTearDown(() => volumeCopyBeforeCommit = null);

          await expectLater(
            volumes.copyTo('net', volumes, 'net2'),
            throwsA(isA<VolumeInUseError>()),
          );
          expect(await volumes.keys('net2'), isEmpty);
          await backend.capabilities.leftovers!.sweep();
          expect(await _incarnationFolders(databaseName), hasLength(1));
        },
        timeout: t(20),
      );

      for (final (error, full) in [
        ('NoModificationAllowedError', false),
        ('QuotaExceededError', true),
      ]) {
        test('every call of the private file system refused in turn with '
            '$error: a folder volume fails with a StorageError naming a key '
            'of the call, and a size is never a wrong number', () async {
          if (!indexedDbBackendCanCreateWritable()) {
            markTestSkipped('this page makes no files');
            return;
          }
          final source = await volumes.create(
            'v',
            form: VolumeForm.directory,
          ) as VolumeOpfsDirectory;
          final folder = (await _folderAt(source.path))!;
          final file = await folder
              .getFileHandle('data', web.FileSystemGetFileOptions(create: true))
              .toDart;
          final writable = await file.createWritable().toDart;
          await writable.write(Uint8List(5).toJS).toDart;
          await writable.close().toDart;

          // The opening's sweep calls the same file system in the background, and
          // the count below is of the volume's calls alone.
          await indexedDbBackendSettled(backend);
          final files = RefusingFiles();
          addTearDown(files.restore);
          var made = 0;
          final refused = <String, Set<String?>>{};
          Future<void> refuseEach(
            String name,
            Set<String> keys,
            Matcher type,
            Future<void> Function() call,
          ) async {
            final before = files.calls;
            await call();
            final calls = files.calls - before;
            expect(calls, greaterThan(1), reason: name);
            for (var n = 1; n <= calls; n++) {
              files.refuseCall(n, error);
              Object? failure;
              try {
                await call();
              } catch (caught) {
                failure = caught;
              }
              final at = '$name, call $n of $calls (${files.refused})';
              (refused[name] ??= {}).add(files.refused);
              expect(failure, type, reason: at);
              if (failure is StorageError) {
                expect(keys, contains(failure.key), reason: at);
              }
            }
          }

          await refuseEach(
            'create',
            {for (var i = 0; i < 20; i++) 'made$i'},
            // The first look asks whether the page has files at all.
            anyOf(
              full ? isA<StorageFullError>() : isA<WriteError>(),
              isA<CapabilityMissingError>(),
            ),
            () => volumes.create('made${made++}', form: VolumeForm.directory),
          );
          for (var i = 0; i < made; i++) {
            final again = await volumes.create(
              'made$i',
              form: VolumeForm.directory,
            );
            expect(
              await _folderAt((again as VolumeOpfsDirectory).path),
              isNotNull,
            );
          }
          await refuseEach(
            'size',
            {'v'},
            // A file that cannot be opened is one an engine holds.
            anyOf(isA<ReadError>(), isA<VolumeInUseError>()),
            () async => expect(await volumes.size('v'), 5),
          );
          var copies = 0;
          await refuseEach(
            'copyTo',
            {'v', for (var i = 0; i < 40; i++) 'copy$i'},
            anyOf(
              full ? isA<StorageFullError>() : isA<WriteError>(),
              isA<ReadError>(),
              isA<VolumeInUseError>(),
            ),
            () => volumes.copyTo('v', volumes, 'copy${copies++}'),
          );
          files.restore();
          expect(refused['create'], contains('getDirectoryHandle'));
          expect(refused['size'], containsAll(['values', 'getFile']));
          expect(
            refused['copyTo'],
            containsAll([
              'values',
              'getFileHandle',
              'createWritable',
              'pipeTo',
            ]),
          );
          expect(await volumes.keys('copy'), [
            'copy0',
          ], reason: 'only the copy that met no refusal is there');
          expect(await volumes.size('copy0'), 5);
          expect(await volumes.size('v'), 5);
        }, timeout: t(60));
      }

      test(
        'a copy of a folder volume holding a 256 MB file moves no byte '
        'through the page, and leaves its heap within 16 MB of where it started',
        () async {
          final source = await volumes.create(
            'big',
            form: VolumeForm.directory,
          ) as VolumeOpfsDirectory;
          if (!indexedDbBackendCanCreateWritable()) {
            await expectLater(
              volumes.copyTo('big', volumes, 'big2'),
              throwsA(isA<CapabilityMissingError>()),
            );
            expect(await volumes.keys('big2'), isEmpty);
            return;
          }
          final chunk = Uint8List(4 * 1024 * 1024);
          final folder = await _folderAt(source.path);
          final file = await folder!
              .getFileHandle('data', web.FileSystemGetFileOptions(create: true))
              .toDart;
          final writable = await file.createWritable().toDart;
          for (var i = 0; i < 64; i++) {
            await writable.write(chunk.toJS).toDart;
          }
          await writable.close().toDart;

          // The copy is the browser's pipe from file to file: a byte that
          // reached the page went through one of the calls [_PageBytes]
          // counts. The heap is read once before and once after the copy, each
          // quiet (see [_quietHeapBytes]): a collection forced while the pipe
          // runs killed Chromium 92's page, so none is forced during the copy.
          // Chrome runs with --enable-precise-memory-info (dart_test.yaml):
          // without it, one collection can leave `performance.memory` on the
          // same bucket, so a single read after one collection is stale.
          final start = _quietHeapBytes('before the copy');
          final pageBytes = _PageBytes();
          try {
            await volumes.copyTo('big', volumes, 'big2');
          } finally {
            pageBytes.restore();
          }
          final end = _quietHeapBytes('after the copy');

          expect(
            pageBytes.calls,
            isEmpty,
            reason: 'the copy moved bytes through the page',
          );
          expect(
            end - start,
            lessThan(16 * 1024 * 1024),
            reason: 'the copy left the file, or part of it, in the page',
          );
        },
        timeout: t(60),
        skip: _noGcReason(),
      );

      test('a write that fails mid-copy aborts its writer, so the sweep from '
          'the same page removes the half copy', () async {
        final source = await volumes.create(
          'wr',
          form: VolumeForm.directory,
        ) as VolumeOpfsDirectory;
        if (!indexedDbBackendCanCreateWritable()) {
          await expectLater(
            volumes.copyTo('wr', volumes, 'wr2'),
            throwsA(isA<CapabilityMissingError>()),
          );
          expect(await volumes.keys('wr2'), isEmpty);
          return;
        }
        await _writeFile(
          source.path,
          'data',
          bytesBy(9 * 1024 * 1024, (_) => 7),
        );
        final failing = _FailRead();
        try {
          await expectLater(
            volumes.copyTo('wr', volumes, 'wr2'),
            throwsA(anything),
          );
        } finally {
          failing.restore();
        }

        await backend.capabilities.leftovers!.sweep();
        expect(
          await _incarnationFolders(databaseName),
          hasLength(1),
          reason:
              'only the source remains: a writer left open would keep the '
              'half copy',
        );
      }, timeout: t(60));

      test('a source record whose folder is missing is damage: the copy throws '
          'naming the key and commits nothing', () async {
        final source = await volumes.create(
          'gone',
          form: VolumeForm.directory,
        ) as VolumeOpfsDirectory;
        await _removeFolder(source.path);

        if (!indexedDbBackendCanCreateWritable()) {
          await expectLater(
            volumes.copyTo('gone', volumes, 'gone2'),
            throwsA(isA<CapabilityMissingError>()),
          );
        } else {
          await expectLater(
            volumes.copyTo('gone', volumes, 'gone2'),
            throwsA(
              isA<CorruptedRecordError>().having(
                (error) => error.key,
                'key',
                'gone',
              ),
            ),
          );
        }
        expect(await volumes.keys('gone2'), isEmpty);
      }, timeout: t(20));

      test('law 8: moveBucket carries a folder volume and deletePrefix leaves '
          'it alone, while clearBucket removes it', () async {
        final cellar = Cellar(
          name: '${databaseName}_carry',
          buckets: {
            'main': const BucketConfig(),
            'other': const BucketConfig(),
          },
          defaultBucket: 'main',
        );
        await cellar.open();
        addTearDown(cellar.dispose);
        await cellar.volumes.create('p/a', form: VolumeForm.directory);
        await cellar.volumes.create('p/b', form: VolumeForm.directory);

        if (!indexedDbBackendCanCreateWritable()) {
          await expectLater(
            cellar.moveBucket(fromBucket: 'main', toBucket: 'other'),
            throwsA(isA<CapabilityMissingError>()),
          );
          expect(await cellar.volumes.listKeys(''), ['p/a', 'p/b']);
          expect(await cellar.volumes.listKeys('', bucket: 'other'), isEmpty);
          return;
        }

        await cellar.moveBucket(fromBucket: 'main', toBucket: 'other');
        expect(await cellar.volumes.listKeys('', bucket: 'other'), [
          'p/a',
          'p/b',
        ]);
        expect(await cellar.volumes.listKeys(''), isEmpty);

        await cellar.deletePrefix('p/', bucket: 'other');
        expect(await cellar.volumes.listKeys('', bucket: 'other'), [
          'p/a',
          'p/b',
        ]);

        await cellar.clearBucket('other');
        expect(await cellar.volumes.listKeys('', bucket: 'other'), isEmpty);
      }, timeout: t(20));

      test('law 9: with getDirectory hidden a folder create throws '
          'CapabilityMissingError and puts no record', () async {
        final storage = globalContext
            .getProperty<JSObject>('navigator'.toJS)
            .getProperty<JSObject>('storage'.toJS);
        final original = storage.getProperty<JSAny?>('getDirectory'.toJS);
        storage.setProperty('getDirectory'.toJS, null);
        try {
          await expectLater(
            volumes.create('hidden', form: VolumeForm.directory),
            throwsA(isA<CapabilityMissingError>()),
          );
        } finally {
          storage.setProperty('getDirectory'.toJS, original);
        }
        expect(await volumes.keys('hidden'), isEmpty);
      }, timeout: t(10));

      test('law 10: a registry record with an unknown form is a '
          'CorruptedRecordError naming the key, not a crash', () async {
        // The backend opens its database, and with it the registry store, on
        // first use: the raw open below must find the database made.
        await volumes.keys('');
        final opened = Completer<web.IDBDatabase>();
        final request = _factory.open(databaseName);
        request.onsuccess = (web.Event event) {
          opened.complete(request.result as web.IDBDatabase);
        }.toJS;
        final db = await opened.future.boundedStep(
          _bound,
          'the raw registry database opens',
        );
        final tx = db.transaction('reserved'.toJS, 'readwrite');
        final done = Completer<void>();
        tx.oncomplete = (web.Event event) {
          done.complete();
        }.toJS;
        final record = JSObject()
          ..setProperty('name'.toJS, 'x'.toJS)
          ..setProperty('form'.toJS, 'weird'.toJS);
        tx.objectStore('reserved').put(record, 'volumes/odd'.toJS);
        await done.future.boundedStep(_bound, 'the registry record commits');
        db.close();

        await expectLater(
          volumes.size('odd'),
          throwsA(
            isA<CorruptedRecordError>().having(
              (error) => error.key,
              'key',
              'odd',
            ),
          ),
        );
      }, timeout: t(10));
    });

    group('forms', () {
      JSObject storageManager() => globalContext
          .getProperty<JSObject>('navigator'.toJS)
          .getProperty<JSObject>('storage'.toJS);

      test('on Chrome both forms are hosted', () async {
        expect(await volumes.forms(), {
          VolumeForm.indexedDb,
          VolumeForm.directory,
        });
      });

      test('with getDirectory absent only IndexedDB is hosted', () async {
        final storage = storageManager();
        final original = storage.getProperty<JSAny?>('getDirectory'.toJS);
        storage.setProperty('getDirectory'.toJS, null);
        try {
          expect(await volumes.forms(), {VolumeForm.indexedDb});
        } finally {
          storage.setProperty('getDirectory'.toJS, original);
        }
      });

      test('with getDirectory refusing, as in a private window, only IndexedDB '
          'is hosted', () async {
        final storage = storageManager();
        final original = storage.getProperty<JSAny?>('getDirectory'.toJS);
        storage.setProperty(
          'getDirectory'.toJS,
          (() => Future<JSAny?>.error(StateError('refused')).toJS).toJS,
        );
        try {
          expect(await volumes.forms(), {VolumeForm.indexedDb});
        } finally {
          storage.setProperty('getDirectory'.toJS, original);
        }
      });
    });

    group('the cache root', () {
      test('a bucket with purgeable is not refused a volume on web, where the '
          'flag changes nothing', () async {
        final cellar = Cellar(
          name: '${databaseName}_cache',
          buckets: {
            'main': const BucketConfig(),
            'thumbs': BucketConfig(
              lifecycle: const Lifecycle.cache(maxBytes: 1024),
            ),
          },
          defaultBucket: 'main',
        );
        await cellar.open();
        addTearDown(cellar.dispose);

        final volume = await cellar.volumes.create('db/a', bucket: 'thumbs');

        expect(volume, isA<VolumeIndexedDb>());
        expect(await cellar.volumes.listKeys('', bucket: 'thumbs'), ['db/a']);
        await cellar.volumes.copy(
          'db/a',
          'db/b',
          bucket: 'thumbs',
          toBucket: 'thumbs',
        );
        expect(await cellar.volumes.listKeys('', bucket: 'thumbs'), [
          'db/a',
          'db/b',
        ]);
      });
    });

    group('the operations', () {
      test('at answers the same database for the same key, and another for '
          'another key and for another bucket', () async {
        final first = await volumes.create('db/a');
        expect(await volumes.create('db/a'), first);
        expect(await volumes.create('db/b'), isNot(first));
        final other = open('${databaseName}_other');
        expect(await other.capabilities.volumes!.create('db/a'), isNot(first));
        first as VolumeIndexedDb;
        expect(first.databaseName, startsWith('${databaseName}__volume__'));
      });

      test(
        'two instances racing at(key) always answer the same name',
        () async {
          final other = open(databaseName);
          for (var i = 0; i < 20; i++) {
            final key = 'race/k$i';
            final answers = await Future.wait([
              volumes.create(key),
              other.capabilities.volumes!.create(key),
            ]).boundedStep(_bound, 'every concurrent call finishes');
            expect(answers[0], answers[1], reason: 'round $i made two volumes');
          }
        },
      );

      test('list answers the keys by raw prefix, sorted', () async {
        for (final key in ['b/c', 'a2', 'a/b', 'a']) {
          await volumes.create(key);
        }
        expect(await volumes.keys(''), ['a', 'a/b', 'a2', 'b/c']);
        expect(await volumes.keys('a'), ['a', 'a/b', 'a2']);
        expect(await volumes.keys('a/'), ['a/b']);
        expect(await volumes.keys('zz'), isEmpty);
      });

      test('size is null for a key with none and 0 for a database the engine '
          'has not created, and counts what the engine wrote', () async {
        expect(await volumes.size('none'), isNull);
        final volume = await volumes.create('db/a') as VolumeIndexedDb;
        expect(await volumes.size('db/a'), 0);
        await engineOpens(volume.databaseName, bytes: 25);
        expect(await volumes.size('db/a'), 25);
      });

      for (final form in VolumeForm.values) {
        // What the engine keeps in a new volume at [key]: [bytes] bytes.
        Future<void> fill(String key, int bytes) async {
          switch (await volumes.create(key, form: form)) {
            case VolumeIndexedDb(:final databaseName):
              (await _engineOpens(databaseName, bytes: bytes)).close();
            case VolumeOpfsDirectory(:final path):
              await _writeFile(path, 'data', Uint8List(bytes));
            case final other:
              fail('no form of this host: $other');
          }
        }

        // Runs [act] between the two reads of the next size.
        void between(Future<void> Function() act) {
          volumeSizeBeforeRead = (_) async {
            volumeSizeBeforeRead = null;
            await act();
          };
          addTearDown(() => volumeSizeBeforeRead = null);
        }

        Future<void> gone() async {
          await volumes.delete('v');
          await indexedDbBackendSettled(backend);
        }

        bool cannotFill() {
          if (form != VolumeForm.directory) return false;
          if (indexedDbBackendCanCreateWritable()) return false;
          markTestSkipped('this browser has no createWritable');
          return true;
        }

        test('a delete that lands while the size of a volume is read makes it '
            'null, never 0, ${form.name}', () async {
          if (cannotFill()) return;
          await fill('v', 25);
          expect(await volumes.size('v'), 25);
          between(gone);
          expect(await volumes.size('v'), isNull);
          expect(volumeSizeBeforeRead, isNull);
        }, timeout: t(10));

        test('a volume made again while the size is read has the size of the '
            'new one, ${form.name}', () async {
          if (cannotFill()) return;
          await fill('v', 25);
          between(() async {
            await gone();
            await fill('v', 7);
          });
          expect(await volumes.size('v'), 7);
          expect(volumeSizeBeforeRead, isNull);
        }, timeout: t(10));
      }

      test('a read of a folder that fails since the volume was deleted is null, '
          'and one that fails for a volume that stands is its error', () async {
        await volumes.create('v', form: VolumeForm.directory);
        // The refused call must be the read's, not one of the opening's sweep.
        await indexedDbBackendSettled(backend);
        final files = RefusingFiles();
        addTearDown(files.restore);
        volumeSizeBeforeRead = (_) async {
          files.refuseCall(1, 'InvalidStateError');
        };
        addTearDown(() => volumeSizeBeforeRead = null);
        await expectLater(volumes.size('v'), throwsA(isA<ReadError>()));
        expect(files.refused, isNotNull);

        volumeSizeBeforeRead = (_) async {
          volumeSizeBeforeRead = null;
          await volumes.delete('v');
          await indexedDbBackendSettled(backend);
          files.refuseCall(1, 'InvalidStateError');
        };
        expect(await volumes.size('v'), isNull);
        expect(files.refused, isNotNull);
      }, timeout: t(10));

      test('a volume and an object may have the same key', () async {
        await backend.write('k', Uint8List(4));
        await volumes.create('k');
        expect(await backend.read('k'), Uint8List(4));
        await backend.delete('k');
        expect(await volumes.keys(''), ['k']);
        expect(await backend.list(''), isEmpty);
      });

      test('F3: a volume record keeps a property this build does not know '
          'through a move and a copy', () async {
        final source = await volumes.create('src') as VolumeIndexedDb;
        await engineOpens(source.databaseName);
        final planted =
            ((await rawGet(
                      databaseName,
                      'reserved',
                      'volumes/src'.toJS,
                    ))!.dartify()!
                    as Map)
                .cast<String, Object?>()
              ..['futureField'] = 'kept';
        await rawPut(
          databaseName,
          'reserved',
          'volumes/src'.toJS,
          planted.jsify() as JSObject,
        );

        await volumes.moveTo('src', volumes, 'moved');
        final moved =
            ((await rawGet(
                      databaseName,
                      'reserved',
                      'volumes/moved'.toJS,
                    ))!.dartify()!
                    as Map)
                .cast<String, Object?>();
        expect(moved['futureField'], 'kept', reason: 'move');
        expect(moved['name'], source.databaseName);

        await volumes.copyTo('moved', volumes, 'copied');
        final copied =
            ((await rawGet(
                      databaseName,
                      'reserved',
                      'volumes/copied'.toJS,
                    ))!.dartify()!
                    as Map)
                .cast<String, Object?>();
        expect(copied['futureField'], 'kept', reason: 'copy');
      }, timeout: t(30));

      for (final (label, toOther) in [
        ('in a bucket', false),
        ('across buckets', true),
      ]) {
        group(label, () {
          late VolumeHost target;
          late VolumeIndexedDb source;

          setUp(() async {
            target = toOther
                ? open('${databaseName}_other').capabilities.volumes!
                : volumes;
            source = await volumes.create('src') as VolumeIndexedDb;
            await engineOpens(source.databaseName, bytes: 12);
          });

          test('copy makes a new database with the same records', () async {
            await volumes.copyTo('src', target, 'dst');
            final copy = await target.create('dst') as VolumeIndexedDb;
            expect(copy.databaseName, isNot(source.databaseName));
            expect(await _engineReads(copy.databaseName), 12);
            expect(await volumes.create('src'), source);
          });

          test('move leaves no source, and the destination is whole', () async {
            await volumes.moveTo('src', target, 'dst');
            expect(await volumes.keys(''), toOther ? isEmpty : ['dst']);
            final moved = await target.create('dst') as VolumeIndexedDb;
            expect(await _engineReads(moved.databaseName), 12);
          });

          test('a destination that has a volume is a KeyConflictError and '
              'nothing changes', () async {
            final other = await target.create('dst');
            for (final act in [volumes.copyTo, volumes.moveTo]) {
              await expectLater(
                act('src', target, 'dst'),
                throwsA(
                  isA<KeyConflictError>().having((e) => e.key, 'key', 'dst'),
                ),
              );
            }
            expect(await target.create('dst'), other);
            expect(await volumes.create('src'), source);
          });

          test('a source with no volume is a ObjectNotFoundError', () async {
            for (final act in [volumes.copyTo, volumes.moveTo]) {
              await expectLater(
                act('absent', target, 'dst'),
                throwsA(
                  isA<ObjectNotFoundError>().having(
                    (e) => e.key,
                    'key',
                    'absent',
                  ),
                ),
              );
            }
          });
        });
      }

      test(
        'a move in one bucket copies nothing: the database name stays',
        () async {
          final volume = await volumes.create('db/a') as VolumeIndexedDb;
          await engineOpens(volume.databaseName);
          final before = await _databaseNames();

          await volumes.moveTo('db/a', volumes, 'db/b');

          expect(await volumes.keys(''), ['db/b']);
          expect(
            (await volumes.create('db/b') as VolumeIndexedDb).databaseName,
            volume.databaseName,
          );
          expect(await _databaseNames(), unorderedEquals(before));
          expect(
            (await _reservedVolumeKeys(databaseName))
                .where((key) => key.startsWith('.tombstone/')),
            isEmpty,
          );
        },
      );

      test('a copy to a host of another kind is an ArgumentError', () async {
        await volumes.create('k');
        await expectLater(
          volumes.copyTo('k', _OtherHost(), 'k'),
          throwsArgumentError,
        );
      });
    });

    group('a delete never waits', () {
      test('with a connection to the volume\'s database open, delete returns, '
          'at answers another database, and the tombstone is there', () async {
        final first = await volumes.create('db/a') as VolumeIndexedDb;
        final engine = await engineOpens(first.databaseName);

        await volumes.delete('db/a').boundedStep(_bound, 'the delete finishes');

        final second = await volumes.create('db/a') as VolumeIndexedDb;
        expect(second.databaseName, isNot(first.databaseName));
        expect(
          await _reservedVolumeKeys(databaseName),
          contains('.tombstone/${first.databaseName}'),
        );
        expect(await _engineCounts(engine), 1);

        engine.close();
        held.remove(engine);
        await indexedDbBackendSettled(backend);
        expect(await _databaseNames(), isNot(contains(first.databaseName)));
        expect(await _tombstoneKeys(databaseName), isEmpty);
      });

      test('size answers for the deleted key and another live volume while '
          'the delete is blocked', () async {
        final blocked = await volumes.create('db/blocked') as VolumeIndexedDb;
        final blocker = await engineOpens(blocked.databaseName);
        final live = await volumes.create('db/live') as VolumeIndexedDb;
        await engineOpens(live.databaseName, bytes: 25);

        await volumes
            .delete('db/blocked')
            .boundedStep(_bound, 'the delete finishes');

        expect(
          await volumes
              .size('db/blocked')
              .boundedStep(_bound, 'the deleted key answers'),
          isNull,
        );
        expect(
          await volumes
              .size('db/live')
              .boundedStep(_bound, 'the live key answers'),
          25,
        );
        expect(await _engineCounts(blocker), 1);
      });

      test('copy of a live volume answers while a delete is blocked', () async {
        final blocked = await volumes.create('db/blocked') as VolumeIndexedDb;
        await engineOpens(blocked.databaseName);
        final live = await volumes.create('db/live') as VolumeIndexedDb;
        await engineOpens(live.databaseName, bytes: 12);

        await volumes
            .delete('db/blocked')
            .boundedStep(_bound, 'the delete finishes');

        await volumes
            .copyTo('db/live', volumes, 'db/copy')
            .boundedStep(_bound, 'the copy finishes');
        final copy = await volumes.create('db/copy') as VolumeIndexedDb;
        expect(await _engineReads(copy.databaseName), 12);
      });

      test('the sweep of a reopen removes the database a tombstone names, '
          'and returns while a connection still holds it', () async {
        final volume = await volumes.create('db/a') as VolumeIndexedDb;
        final engine = await engineOpens(volume.databaseName);
        await backend.dispose();
        await _plantTombstone(databaseName, volume.databaseName);

        final reopened = open(databaseName);
        await reopened.capabilities.leftovers!.sweep().boundedStep(
          _bound,
          'the tombstone sweep finishes',
        );
        expect(await _engineCounts(engine), 1);
        expect(
          await _reservedVolumeKeys(databaseName),
          contains('.tombstone/${volume.databaseName}'),
        );

        engine.close();
        held.remove(engine);
        await indexedDbBackendSettled(reopened);
        expect(await _databaseNames(), isNot(contains(volume.databaseName)));
        expect(await _tombstoneKeys(databaseName), isEmpty);
      });

      test(
        'a sweep that meets a blocked database leaves its removal tracked',
        () async {
          final volume = await volumes.create('db/a') as VolumeIndexedDb;
          final engine = await engineOpens(volume.databaseName);
          await backend.dispose();
          await _plantTombstone(databaseName, volume.databaseName);
          final reopened = open(databaseName);
          await reopened.capabilities.leftovers!.sweep().boundedStep(
            _bound,
            'the sweep returns while the database is blocked',
          );
          expect(
            await _reservedVolumeKeys(databaseName),
            contains('.tombstone/${volume.databaseName}'),
          );
          final settled = indexedDbBackendSettled(reopened);
          var isSettled = false;
          unawaited(settled.then((_) => isSettled = true));
          await eventLoopTurn();
          expect(
            isSettled,
            isFalse,
            reason: 'the removal settled while the delete was blocked',
          );

          final probe = _TombstoneDeleteProbe(databaseName);
          try {
            engine.close();
            held.remove(engine);
            await settled.boundedStep(_bound, 'the removal settles');
            expect(
              probe.hit,
              isTrue,
              reason: 'settled returned before the tombstone was deleted',
            );
            expect(
              await _databaseNames(),
              isNot(contains(volume.databaseName)),
            );
            expect(await _tombstoneKeys(databaseName), isEmpty);
          } finally {
            probe.restore();
          }
        },
      );

      test('delete of a key with none is no error', () async {
        await volumes
            .delete('nothing/here')
            .boundedStep(_bound, 'the delete finishes');
        expect(await _reservedVolumeKeys(databaseName), isEmpty);
      });
    });

    group('a copy in flight', () {
      test('survives another instance opening: its sweep leaves the new '
          'database, and the copy commits with every byte', () async {
        final source = await volumes.create('db/a') as VolumeIndexedDb;
        await engineOpens(source.databaseName, bytes: 12);
        final otherName = '${databaseName}_other';
        final other = open(otherName);
        final reached = Completer<void>();
        final release = Completer<void>();
        volumeCopyBeforeCommit = (destKey) async {
          volumeCopyBeforeCommit = null;
          reached.complete();
          await release.future;
        };
        addTearDown(() => volumeCopyBeforeCommit = null);

        final copy = volumes.copyTo(
          'db/a',
          other.capabilities.volumes!,
          'db/copy',
        );
        await reached.future.boundedStep(
          _bound,
          'the held call reaches its hold',
        );
        final tombstones = (await _reservedVolumeKeys(otherName))
            .where((key) => key.startsWith('.tombstone/'));
        expect(tombstones, hasLength(1));
        final half = tombstones.single.substring('.tombstone/'.length);
        // The copy is alive, and its tombstone is two days old: a copy's life
        // is its Web Lock, never the age of its tombstone.
        await _plantTombstone(
          otherName,
          half,
          kind: 'copy',
          putAt: DateTime.now().subtract(const Duration(days: 2)),
        );

        await open(otherName).capabilities.leftovers!
            .sweep()
            .boundedStep(_bound, 'the tombstone sweep finishes');
        expect(
          await _databaseNames(),
          contains(half),
          reason: 'a live copy whose tombstone is old is not swept',
        );
        expect(
          await _reservedVolumeKeys(otherName),
          contains('.tombstone/$half'),
        );

        release.complete();
        await copy.boundedStep(_bound, 'the copy finishes');
        final made = await other.capabilities.volumes!.create(
          'db/copy',
        ) as VolumeIndexedDb;
        expect(made.databaseName, half);
        expect(await _engineReads(made.databaseName), 12);
        expect(await _databaseNames(), contains(half));
      });

      test('whose tombstone was removed fails with a WriteError for the '
          'destination key and leaves no record', () async {
        final source = await volumes.create('db/a') as VolumeIndexedDb;
        await engineOpens(source.databaseName);
        final otherName = '${databaseName}_other';
        final other = open(otherName);
        volumeCopyBeforeCommit = (destKey) async {
          volumeCopyBeforeCommit = null;
          for (final key in await _reservedVolumeKeys(otherName)) {
            if (key.startsWith('.tombstone/')) {
              await _deleteVolumeRecord(otherName, key);
            }
          }
        };
        addTearDown(() => volumeCopyBeforeCommit = null);

        await expectLater(
          volumes.copyTo('db/a', other.capabilities.volumes!, 'db/copy'),
          throwsA(isA<WriteError>().having((e) => e.key, 'key', 'db/copy')),
        );

        expect(await other.capabilities.volumes!.keys(''), isEmpty);
        expect(await _reservedVolumeKeys(otherName), isEmpty);
      });
    });

    group('the sweep of tombstones', () {
      test('removes a delete\'s at once, and a copy\'s when no instance holds '
          'its lock, however old its tombstone', () async {
        Future<String> leftover(String key) async {
          final volume = await volumes.create(key) as VolumeIndexedDb;
          final engine = await engineOpens(volume.databaseName);
          engine.close();
          held.remove(engine);
          return volume.databaseName;
        }

        final oldCopy = await leftover('x/oldcopy');
        final youngCopy = await leftover('x/youngcopy');
        final liveCopy = await leftover('x/livecopy');
        final freshDelete = await leftover('x/delete');
        await backend.dispose();
        await _deleteVolumeRecord(databaseName, 'x/oldcopy');
        await _deleteVolumeRecord(databaseName, 'x/youngcopy');
        await _deleteVolumeRecord(databaseName, 'x/livecopy');
        await _deleteVolumeRecord(databaseName, 'x/delete');
        final now = DateTime.now();
        await _plantTombstone(
          databaseName,
          liveCopy,
          kind: 'copy',
          putAt: now.subtract(const Duration(days: 2)),
        );
        // The copy runs in this tab: its lock is held, however old its tombstone.
        final liveLock = await holdLock(
          globalLockManager()!,
          copyLockName(databaseName, liveCopy),
        );
        await _plantTombstone(
          databaseName,
          oldCopy,
          kind: 'copy',
          putAt: now.subtract(const Duration(days: 2)),
        );
        await _plantTombstone(
          databaseName,
          youngCopy,
          kind: 'copy',
          putAt: now.subtract(const Duration(hours: 1)),
        );
        await _plantTombstone(databaseName, freshDelete);

        await open(databaseName).capabilities.leftovers!
            .sweep()
            .boundedStep(_bound, 'the tombstone sweep finishes');

        final names = await _databaseNames();
        expect(names, isNot(contains(oldCopy)));
        expect(names, isNot(contains(freshDelete)));
        expect(names, isNot(contains(youngCopy)));
        expect(names, contains(liveCopy));
        expect(
          (await _reservedVolumeKeys(databaseName))
              .where((key) => key.startsWith('.tombstone/')),
          ['.tombstone/$liveCopy'],
        );
        await liveLock!();
      });

      test(
        'law 11: the copy retention and the leftover sweeps read the '
        'trusted time, so a copy in flight survives a device clock at 2030',
        () async {
          final volume = await volumes.create('x/incopy') as VolumeIndexedDb;
          final engine = await engineOpens(volume.databaseName);
          engine.close();
          held.remove(engine);
          await backend.dispose();
          await _deleteVolumeRecord(databaseName, 'x/incopy');
          final today = DateTime.now().toUtc();
          await _plantTombstone(
            databaseName,
            volume.databaseName,
            kind: 'copy',
            putAt: today,
          );

          _shadowLocks();
          addTearDown(_restoreLocks);
          expect(globalLockManager(), isNull);
          final ahead = indexedDbBackendWithSeams(
            databaseName: databaseName,
            clock: _DeviceClock(DateTime.utc(2030, 1, 1)),
          );
          addTearDown(ahead.dispose);
          await ahead.capabilities.leftovers!
              .sweep(deletionNow: today)
              .boundedStep(_bound, 'the tombstone sweep finishes');

          expect(
            await _databaseNames(),
            contains(volume.databaseName),
            reason: 'the trusted time is today; the copy started today',
          );
          expect(
            (await _reservedVolumeKeys(databaseName))
                .where((key) => key.startsWith('.tombstone/')),
            ['.tombstone/${volume.databaseName}'],
          );

          // A sweep with no time keeps what would need one, whatever the
          // device clock says.
          await ahead.capabilities.leftovers!.sweep().boundedStep(
            _bound,
            'the tombstone sweep finishes',
          );
          expect(
            await _databaseNames(),
            contains(volume.databaseName),
            reason: 'no time: a copy tombstone is kept',
          );

          // Two days after the copy started, the retention takes it.
          await ahead.capabilities.leftovers!
              .sweep(deletionNow: today.add(const Duration(days: 2)))
              .boundedStep(_bound, 'the tombstone sweep finishes');
          expect(await _databaseNames(), isNot(contains(volume.databaseName)));
        },
      );

      test('law 12: a caller-built IndexedDbBackend under Cellar.withBackends '
          'keeps a fresh copy tombstone when the facade has trustedNow and the '
          'device clock is four years ahead', () async {
        final volume = await volumes.create('x/trusted') as VolumeIndexedDb;
        final engine = await engineOpens(volume.databaseName);
        engine.close();
        held.remove(engine);
        await backend.dispose();
        await _deleteVolumeRecord(databaseName, 'x/trusted');
        final today = DateTime.now().toUtc();
        await _plantTombstone(
          databaseName,
          volume.databaseName,
          kind: 'copy',
          putAt: today,
        );

        _shadowLocks();
        addTearDown(_restoreLocks);
        expect(globalLockManager(), isNull);
        final ahead = indexedDbBackendWithSeams(
          databaseName: databaseName,
          clock: _DeviceClock(today.add(const Duration(days: 1460))),
        );
        addTearDown(ahead.dispose);
        var sourceNow = today;
        var askAfterAdvance = false;
        final advancedAsked = Completer<void>();
        final evicted = Completer<void>();
        final nextEviction = Completer<void>();
        final cellar = Cellar.withBackends(
          {'main': ahead},
          defaultBucket: 'main',
          lifecycles: {
            'main': Lifecycle(
              maxBytes: 10,
              runInterval: const Duration(milliseconds: 20),
              onEvicted: (_) {
                if (!evicted.isCompleted) {
                  evicted.complete();
                } else if (!nextEviction.isCompleted) {
                  nextEviction.complete();
                }
              },
            ),
          },
          trustedNow: () async {
            if (askAfterAdvance && !advancedAsked.isCompleted) {
              advancedAsked.complete();
            }
            return sourceNow;
          },
        );
        await cellar.open();
        addTearDown(cellar.dispose);
        await cellar.write('k1', Uint8List(10));
        await cellar.write('k2', Uint8List(10));
        await evicted.future.boundedStep(
          const Duration(seconds: 5),
          'the timer tick evicts',
        );

        expect(
          await _databaseNames(),
          contains(volume.databaseName),
          reason: 'the trusted time is today; the copy started today',
        );
        expect(
          (await _reservedVolumeKeys(databaseName))
              .where((key) => key.startsWith('.tombstone/')),
          contains('.tombstone/${volume.databaseName}'),
        );

        sourceNow = today.add(const Duration(days: 2));
        askAfterAdvance = true;
        await advancedAsked.future.boundedStep(
          const Duration(seconds: 5),
          'trustedNow asks after the advance',
        );
        await cellar.write('k3', Uint8List(10));
        await nextEviction.future.boundedStep(
          const Duration(seconds: 5),
          'the next timer tick evicts',
        );
        await indexedDbBackendSettled(ahead);
        expect(
          await _databaseNames(),
          isNot(contains(volume.databaseName)),
          reason: 'the trusted time two days later removes the copy session',
        );
      });
    });

    group('the schema', () {
      test('a database made by 1.0.0, at version 1, opens and takes '
          'volumes', () async {
        await _makeOldDatabase(databaseName, 1, ['files']);
        final fresh = open(databaseName);

        await fresh.capabilities.volumes!.create('db/a');

        final (version, stores) = await _shapeOf(databaseName);
        expect(version, databaseVersionOf(indexedDbSchemaVersion));
        expect(stores, ['files', 'objects', 'parts', 'reserved']);
      });
    });

    group('a copy that does not commit', () {
      test('leaves a tombstone and no record, and the sweep removes the half '
          'copy', () async {
        final source = await volumes.create('db/a') as VolumeIndexedDb;
        await engineOpens(source.databaseName);
        final other = open('${databaseName}_other');
        final otherName = '${databaseName}_other';

        // The commit of the copy is the only put of a record under this key.
        final failing = _FailCommit('db/copy');
        addTearDown(failing.restore);
        await expectLater(
          volumes.copyTo('db/a', other.capabilities.volumes!, 'db/copy'),
          throwsA(isA<StorageError>()),
        );
        failing.restore();

        expect(await other.capabilities.volumes!.keys(''), isEmpty);
        final tombstones = (await _reservedVolumeKeys(otherName))
            .where((key) => key.startsWith('.tombstone/'));
        expect(tombstones, hasLength(1));
        final half = tombstones.single.substring('.tombstone/'.length);
        expect(await _databaseNames(), contains(half));

        // A copy that failed has released its Web Lock by the time its call
        // returned, so one sweep removes the half copy.
        await other.capabilities.leftovers!.sweep().boundedStep(
          _bound,
          'the tombstone sweep finishes',
        );
        expect(
          await _databaseNames(),
          isNot(contains(half)),
          reason: 'one sweep removes the half copy of a copy that returned',
        );
        expect(await _reservedVolumeKeys(otherName), isEmpty);
        expect(await _databaseNames(), contains(source.databaseName));
      });
    });

    group('tombstones are never listed', () {
      test(
        'keys leaves them out, and a volume key cannot collide with one',
        () async {
          final volume = await volumes.create('tombstone/x') as VolumeIndexedDb;
          await engineOpens(volume.databaseName);
          await volumes.delete('tombstone/x');
          await volumes.create('tombstone/y');
          expect(
            (await _reservedVolumeKeys(databaseName))
                .where((key) => key.startsWith('.tombstone/')),
            isNotEmpty,
          );

          expect(await volumes.keys(''), ['tombstone/y']);
          expect(await volumes.keys('tombstone/'), ['tombstone/y']);
          await expectLater(
            volumes.create('.tombstone/x'),
            throwsA(isA<InvalidKeyError>()),
          );
          await expectLater(
            volumes.keys('.tombstone/'),
            throwsA(isA<InvalidKeyError>()),
          );
        },
      );

      test('no object listing sees a volume or a tombstone, and each change of '
          'the registry is one commit', () async {
        await backend.write('o', Uint8List(3));
        final marks = backend.capabilities.otherWriters!;
        final other = open(databaseName);
        final before = await other.capabilities.otherWriters!.commitToken();
        final volume = await volumes.create('o') as VolumeIndexedDb;
        await volumes.create('o2');
        await volumes.moveTo('o2', volumes, 'o3');
        await volumes.delete('o3');
        await volumes.delete('o');
        expect(volume.key, 'o');

        expect([for (final info in await backend.list('')) info.key], ['o']);
        final page = await backend.listPage('', limit: 10);
        expect([for (final e in page.entries) e.key], ['o']);
        // Create, create, move, delete, delete: five changes of the registry.
        expect(
          await other.capabilities.otherWriters!.commitToken(),
          before + 5,
        );
        expect(marks, isNotNull);
      });
    });
  });
}

/// A host of another substrate than IndexedDB.
final class _OtherHost implements VolumeHost {
  @override
  Future<Volume> create(String key, {VolumeForm? form}) async =>
      const VolumeDirectory(key: 'k', path: '/p');

  @override
  Future<Set<VolumeForm>> forms() async => const {};

  @override
  Future<List<String>> keys(String prefix) async => const [];

  @override
  Future<int?> size(String key) async => null;

  @override
  Future<void> delete(String key) async {}

  @override
  Future<void> copyTo(String key, VolumeHost dest, String destKey) async {}

  @override
  Future<void> moveTo(String key, VolumeHost dest, String destKey) async {}
}

/// Records whether a delete of the tombstone row of [name] was called.
final class _TombstoneDeleteProbe {
  _TombstoneDeleteProbe(this.name) {
    _proto = globalContext
        .getProperty<JSObject>('IDBObjectStore'.toJS)
        .getProperty<JSObject>('prototype'.toJS);
    _original = _proto.getProperty<JSFunction>('delete'.toJS);
    final state = JSObject()..setProperty('hit'.toJS, false.toJS);
    _state = state;
    final factory = globalContext
        .getProperty<JSFunction>('Function'.toJS)
        .callAsConstructor<JSFunction>(
          'original'.toJS,
          'state'.toJS,
          'return function (key) {'
                  ' if (this.name === "reserved" &&'
                  '     String(key).indexOf("volumes/.tombstone/$name") === 0) {'
                  '   state.hit = true;'
                  ' }'
                  ' return original.apply(this, arguments); };'
              .toJS,
        );
    _proto.setProperty(
      'delete'.toJS,
      factory.callAsFunction(null, _original, state) as JSFunction,
    );
  }

  final String name;
  late final JSObject _proto;
  late final JSFunction _original;
  late final JSObject _state;

  bool get hit => (_state.getProperty<JSBoolean>('hit'.toJS)).toDart;

  void restore() => _proto.setProperty('delete'.toJS, _original);
}

/// Makes the transaction that commits the copy to [key] abort, by patching
/// `IDBObjectStore.put` of the page to throw for that key in the reserved
/// store alone, until [restore].
final class _FailCommit {
  _FailCommit(this.key) {
    final proto = globalContext
        .getProperty<JSObject>('IDBObjectStore'.toJS)
        .getProperty<JSObject>('prototype'.toJS);
    _original = proto.getProperty<JSFunction>('put'.toJS);
    final factory = globalContext
        .getProperty<JSFunction>('Function'.toJS)
        .callAsConstructor<JSFunction>(
          'original'.toJS,
          'return function (value, key) {'
                  ' if (key === "volumes/$key" && this.name === "reserved") {'
                  ' throw new DOMException("simulated", "DataError"); }'
                  ' return original.apply(this, arguments); };'
              .toJS,
        );
    proto.setProperty(
      'put'.toJS,
      factory.callAsFunction(null, _original) as JSFunction,
    );
    _proto = proto;
  }

  final String key;
  late final JSObject _proto;
  late final JSFunction _original;

  /// Puts the browser's own `put` back; harmless when called again.
  void restore() => _proto.setProperty('put'.toJS, _original);
}

/// Counts every call that moves bytes between the page and a stream, a file
/// or a Blob (a stream reader's `read`, a writer's `write`, a file stream's
/// `write`, a Blob's `arrayBuffer` and `text`), until [restore].
final class _PageBytes {
  _PageBytes() {
    _state = JSObject()..setProperty('calls'.toJS, <JSAny?>[].toJS);
    final factory = globalContext
        .getProperty<JSFunction>('Function'.toJS)
        .callAsConstructor<JSFunction>(
          'original'.toJS,
          'name'.toJS,
          'state'.toJS,
          'return function () { state.calls.push(name);'
                  ' return original.apply(this, arguments); };'
              .toJS,
        );
    for (final (type, method) in const [
      ('ReadableStreamDefaultReader', 'read'),
      ('WritableStreamDefaultWriter', 'write'),
      ('FileSystemWritableFileStream', 'write'),
      ('Blob', 'arrayBuffer'),
      ('Blob', 'text'),
    ]) {
      final constructor = globalContext.getProperty<JSObject?>(type.toJS);
      if (constructor == null) continue;
      final proto = constructor.getProperty<JSObject>('prototype'.toJS);
      final original = proto.getProperty<JSFunction>(method.toJS);
      proto.setProperty(
        method.toJS,
        factory.callAsFunction(null, original, '$type.$method'.toJS, _state)
            as JSFunction,
      );
      _patched.add((proto, method, original));
    }
  }

  late final JSObject _state;
  final List<(JSObject, String, JSFunction)> _patched = [];

  /// The calls made since the patch, by type and method.
  List<String> get calls => [
    for (final name
        in _state.getProperty<JSArray<JSString>>('calls'.toJS).toDart)
      name.toDart,
  ];

  /// Puts the browser's own methods back; harmless when called again.
  void restore() {
    for (final (proto, method, original) in _patched) {
      proto.setProperty(method.toJS, original);
    }
  }
}

/// Forces a collection of the page's heap. Only called where [_noGcReason] is
/// null: a page without `gc` cannot tell garbage from held bytes.
void _collectGarbage() => globalContext.callMethod<JSAny?>('gc'.toJS);

/// Why the heap law is not applicable here: null where the page exposes `gc`
/// (Chrome, with `--js-flags=--expose-gc` from dart_test.yaml), and the reason
/// otherwise.
String? _noGcReason() => globalContext.has('gc')
    ? null
    : 'the page exposes no gc, so the heap counts garbage as well as held bytes: '
          'this browser cannot tell them apart';

/// Collections [_quietHeapBytes] makes at most before it fails.
const int _quietCollections = 10;

/// The page's heap once it is quiet: a collection, then a read, repeated until
/// two reads in a row are equal. Each read is a new collection, so a number
/// that stays the same means the heap has stopped moving. [when] names the
/// point of the test in a failure. Fails when the heap does not settle within
/// [_quietCollections] collections.
double _quietHeapBytes(String when) {
  var previous = double.nan;
  for (var i = 0; i < _quietCollections; i++) {
    _collectGarbage();
    final now = _heapBytes();
    if (now == previous) return now;
    previous = now;
  }
  fail(
    'the heap did not settle within $_quietCollections collections $when '
    '(the last read was $previous bytes)',
  );
}

/// The page's JavaScript heap in bytes, from `performance.memory` (Chrome).
double _heapBytes() {
  final memory = globalContext
      .getProperty<JSObject>('performance'.toJS)
      .getProperty<JSObject>('memory'.toJS);
  return memory.getProperty<JSNumber>('usedJSHeapSize'.toJS).toDartDouble;
}

/// Makes every file of the page fail to stream after its first chunk, with an
/// unreadable error, until `restore`: a copy that fails while it writes.
final class _FailRead {
  _FailRead() {
    final proto = globalContext
        .getProperty<JSObject>('File'.toJS)
        .getProperty<JSObject>('prototype'.toJS);
    _original = proto.getProperty<JSFunction>('stream'.toJS);
    final factory = globalContext
        .getProperty<JSFunction>('Function'.toJS)
        .callAsConstructor<JSFunction>(
          'original'.toJS,
          'return function () {'
                  ' const reader = original.apply(this, arguments).getReader();'
                  ' let reads = 0;'
                  ' return new ReadableStream({ async pull(controller) {'
                  ' const part = await reader.read();'
                  ' if (part.done) { controller.close(); return; }'
                  ' reads += 1;'
                  ' if (reads === 2) {'
                  ' controller.error(new DOMException("simulated", "NotReadableError"));'
                  ' return; }'
                  ' controller.enqueue(part.value); } }); };'
              .toJS,
        );
    proto.setProperty(
      'stream'.toJS,
      factory.callAsFunction(null, _original) as JSFunction,
    );
    _proto = proto;
  }

  late final JSObject _proto;
  late final JSFunction _original;

  /// Puts the browser's own `stream` back; harmless when called again.
  void restore() => _proto.setProperty('stream'.toJS, _original);
}

/// The folder at [path] below the origin's root, or null when there is none.
Future<web.FileSystemDirectoryHandle?> _folderAt(String path) async {
  var folder = await web.window.navigator.storage.getDirectory().toDart;
  for (final segment in path.split('/')) {
    try {
      folder = await folder.getDirectoryHandle(segment).toDart;
    } catch (_) {
      return null;
    }
  }
  return folder;
}

/// Removes the folder at [path] below the origin's root, when it is there.
Future<void> _removeFolder(String path) async {
  final parts = path.split('/');
  final parent = await _folderAt(parts.sublist(0, parts.length - 1).join('/'));
  if (parent == null) return;
  try {
    await parent
        .removeEntry(parts.last, web.FileSystemRemoveOptions(recursive: true))
        .toDart;
  } catch (_) {
    // A folder a worker still holds stays; the sweep takes it later.
  }
}

/// The names of the incarnation folders the bucket database [databaseName]
/// has under the folder volumes, sorted.
Future<List<String>> _incarnationFolders(String databaseName) async {
  final folder = await _folderAt(
    'cellar-volumes/d-${Uri.encodeComponent(databaseName)}',
  );
  if (folder == null) return [];
  final names = <String>[];
  // The folder's async iterator, read through JavaScript: package:web does not
  // type `values()` on the handle yet.
  final entries = folder.callMethod<JSObject>('values'.toJS);
  while (true) {
    final next = await entries
        .callMethod<JSPromise<JSObject>>('next'.toJS)
        .toDart;
    if ((next.getProperty<JSBoolean>('done'.toJS)).toDart) break;
    final handle = next.getProperty<JSObject>('value'.toJS);
    names.add((handle.getProperty<JSString>('name'.toJS)).toDart);
  }
  names.sort();
  return names;
}

/// Writes [bytes] as the file [name] of the folder at [path].
Future<void> _writeFile(String path, String name, List<int> bytes) async {
  final folder = await _folderAt(path);
  final file = await folder!
      .getFileHandle(name, web.FileSystemGetFileOptions(create: true))
      .toDart;
  final writable = await file.createWritable().toDart;
  await writable.write(Uint8List.fromList(bytes).toJS).toDart;
  await writable.close().toDart;
}

/// The bytes of the file [name] of the folder at [path].
Future<List<int>> _readFile(String path, String name) async {
  final folder = await _folderAt(path);
  final file = await folder!.getFileHandle(name).toDart;
  final blob = await file.getFile().toDart;
  final buffer = await blob.arrayBuffer().toDart;
  return buffer.toDart.asUint8List();
}

/// A worker that opens a synchronous handle on a file of a folder and holds it
/// until told to close it. Plain JavaScript, so no Dart worker is compiled.
const _holdingWorkerSource = r'''
self.onmessage = async (e) => {
  try {
    if (e.data.op === 'probe') {
      const has =
        typeof self.FileSystemFileHandle !== 'undefined' &&
        typeof self.FileSystemFileHandle.prototype.createSyncAccessHandle ===
          'function';
      self.postMessage(has ? 'yes' : 'no');
    } else if (e.data.op === 'open') {
      let dir = await navigator.storage.getDirectory();
      for (const seg of e.data.path.split('/')) {
        dir = await dir.getDirectoryHandle(seg);
      }
      const fh = await dir.getFileHandle('data', { create: true });
      self.handle = await fh.createSyncAccessHandle();
      self.postMessage('open');
    } else if (e.data.op === 'close') {
      self.handle.close();
      self.postMessage('closed');
    }
  } catch (err) {
    self.postMessage('error: ' + err.name + ' ' + err.message);
  }
};
''';

web.Worker _holdingWorker() {
  final blob = web.Blob(
    [_holdingWorkerSource.toJS].toJS,
    web.BlobPropertyBag(type: 'text/javascript'),
  );
  return web.Worker(web.URL.createObjectURL(blob).toJS);
}

/// Posts [message] to [worker] and answers its one reply.
Future<String> _workerAsk(web.Worker worker, JSObject message) {
  final reply = Completer<String>();
  worker.onmessage = (web.MessageEvent event) {
    if (!reply.isCompleted) reply.complete((event.data! as JSString).toDart);
  }.toJS;
  worker.postMessage(message);
  return reply.future.boundedStep(_bound, 'the worker answers its reply');
}

JSObject _message(String op, [String? path]) {
  final message = JSObject();
  message.setProperty('op'.toJS, op.toJS);
  if (path != null) message.setProperty('path'.toJS, path.toJS);
  return message;
}
