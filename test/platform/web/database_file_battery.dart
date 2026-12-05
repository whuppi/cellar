/// IndexedDB database files — browser-only by nature: a database file on
/// this substrate IS a real IndexedDB database, and the assertions look
/// at it through `package:web` directly. Invoked ONLY by the web runner.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/capability_wrapper.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/planted_objects.dart';

void runDatabaseFileBattery() {
  group('IndexedDbBackend database files', () {
    var counter = 0;
    late IndexedDbBackend backend;

    setUp(() {
      backend = IndexedDbBackend(dbName: 'cellar_dbfile_${counter++}');
    });

    tearDown(() async {
      // Delete before dispose: deleting a database file removes its
      // database, and the registry that names it lives in the backend.
      await backend.deletePrefix('');
      await backend.dispose();
    });

    test('resolving a key registers it and answers a database name', () async {
      final file = await backend.databaseFile('db/profile.db');

      expect(file, isA<DatabaseFileIndexedDb>());
      final indexedDb = file as DatabaseFileIndexedDb;
      expect(indexedDb.key, 'db/profile.db');
      expect(indexedDb.databaseName, endsWith('__engine__db/profile.db'));
      expect(await backend.isDatabaseFile('db/profile.db'), isTrue);
      expect(await backend.isDatabaseFile('db/other.db'), isFalse);
    });

    test('resolving twice answers the same file', () async {
      final first = await backend.databaseFile('db/profile.db');
      final second = await backend.databaseFile('db/profile.db');

      expect(second, equals(first));
    });

    group('a database file follows the key rule of every object', () {
      Matcher conflict(String key, String conflictsWith) =>
          isA<KeyConflictError>()
              .having((e) => e.key, 'key', key)
              .having((e) => e.conflictsWith, 'conflictsWith', conflictsWith);

      final one = Uint8List.fromList([1]);

      test('a registered key refuses an object below it', () async {
        await backend.databaseFile('d1');
        await expectLater(
          backend.write('d1/x', one),
          throwsA(conflict('d1/x', 'd1')),
        );
        await expectLater(
          backend.writeStream('d1/x', Stream.value(one)),
          throwsA(conflict('d1/x', 'd1')),
        );
        expect(await backend.exists('d1/x'), isFalse);
      });

      test(
        'a registered key below an object\'s key refuses that object',
        () async {
          await backend.databaseFile('d2/x');
          await expectLater(
            backend.write('d2', one),
            throwsA(conflict('d2', 'd2/x')),
          );
          await expectLater(
            backend.copy('d2/x', 'd2'),
            throwsA(conflict('d2', 'd2/x')),
          );
          expect(await backend.exists('d2'), isFalse);
        },
      );

      test('a registered key refuses another registered key below or above '
          'it', () async {
        await backend.databaseFile('e');
        await expectLater(
          backend.databaseFile('e/x'),
          throwsA(conflict('e/x', 'e')),
        );
        await backend.databaseFile('f/x');
        await expectLater(
          backend.databaseFile('f'),
          throwsA(conflict('f', 'f/x')),
        );
        expect(await backend.isDatabaseFile('e/x'), isFalse);
        expect(await backend.isDatabaseFile('f'), isFalse);
      });

      test(
        'an object refuses a database file below it, and above it',
        () async {
          await backend.write('g', one);
          await backend.write('h/x', one);
          await expectLater(
            backend.databaseFile('g/db'),
            throwsA(conflict('g/db', 'g')),
          );
          await expectLater(
            backend.databaseFile('h'),
            throwsA(conflict('h', 'h/x')),
          );
          expect(await backend.isDatabaseFile('g/db'), isFalse);
          expect(await backend.isDatabaseFile('h'), isFalse);
        },
      );

      test('a database file with an object below it, written by an earlier '
          'version, resolves again', () async {
        final file = await backend.databaseFile('j');
        await plantChunkedObject(backend.backing, 'j/x', one);

        expect(await backend.databaseFile('j'), file);
        expect(await backend.isDatabaseFile('j'), isTrue);
        expect(await backend.read('j/x'), one);
        await expectLater(
          backend.databaseFile('j/y'),
          throwsA(conflict('j/y', 'j')),
        );
      });

      test('a database file with an object above it, written by an earlier '
          'version, resolves again', () async {
        final file = await backend.databaseFile('k/db');
        await plantChunkedObject(backend.backing, 'k', one);

        expect(await backend.databaseFile('k/db'), file);
        expect(await backend.isDatabaseFile('k/db'), isTrue);
        expect(await backend.read('k'), one);
        await expectLater(
          backend.databaseFile('k/other'),
          throwsA(conflict('k/other', 'k')),
        );
      });

      test('a registered database file does not waive an object at its key, '
          'whichever way the object is written', () async {
        await backend.databaseFile('m');
        await plantChunkedObject(backend.backing, 'm/x', one);

        await expectLater(
          backend.write('m', one),
          throwsA(conflict('m', 'm/x')),
        );
        await expectLater(
          backend.writeStream('m', Stream.value(one)),
          throwsA(conflict('m', 'm/x')),
        );
        expect(await backend.exists('m/x'), isTrue);
      });

      test('an object does not waive a database file at its key', () async {
        await plantChunkedObject(backend.backing, 'n', one);
        await plantChunkedObject(backend.backing, 'n/x', one);

        await expectLater(
          backend.databaseFile('n'),
          throwsA(conflict('n', 'n/x')),
        );
        expect(await backend.isDatabaseFile('n'), isFalse);
      });

      test('registering the same key again is not a conflict', () async {
        await backend.databaseFile('i/db');
        await backend.databaseFile('i/db');
        expect(await backend.isDatabaseFile('i/db'), isTrue);
      });
    });

    test('the key joins the key space — exists, head, list', () async {
      await backend.databaseFile('db/profile.db');
      await backend.write('db/notes.txt', Uint8List.fromList([1, 2, 3]));

      expect(await backend.exists('db/profile.db'), isTrue);

      final info = await backend.head('db/profile.db');
      expect(info, isNotNull);
      expect(info!.key, 'db/profile.db');
      expect(info.contentType, isNull);
      expect(info.metadata, isEmpty);
      expect(info.lastModified, isNotNull);
      // Registered but never opened: the engine creates the database on
      // its first open, and until then there is nothing in it.
      expect(info.size, 0);

      final listed = await backend.list('db/');
      expect(
        listed.map((e) => e.key),
        containsAll(<String>['db/profile.db', 'db/notes.txt']),
      );
    });

    test('head.size sums the bytes of every record in the database', () async {
      final file = await backend.databaseFile('db/profile.db');
      await _writeFakeDatabaseFile(
        (file as DatabaseFileIndexedDb).databaseName,
      );

      final info = await backend.head('db/profile.db');
      // 100 + 4096 bytes of block records, plus 'abc' at two bytes per
      // UTF-16 code unit. The two records in the `files` store are plain
      // objects and count as zero.
      expect(info!.size, 100 + 4096 + 6);
    });

    test('copy duplicates the whole database', () async {
      final source = await backend.databaseFile('db/profile.db');
      await _writeFakeDatabaseFile(
        (source as DatabaseFileIndexedDb).databaseName,
      );
      final before = await _snapshotDatabase(source.databaseName);

      await backend.copy('db/profile.db', 'db/copy.db');

      expect(await backend.isDatabaseFile('db/copy.db'), isTrue);
      final dest = await backend.databaseFile('db/copy.db');
      final after = await _snapshotDatabase(
        (dest as DatabaseFileIndexedDb).databaseName,
      );
      expect(after, equals(before));
    });

    test('copyDatabaseFile copies into another backend', () async {
      final other = IndexedDbBackend(dbName: 'cellar_dbfile_dest_$counter');
      addTearDown(() async {
        await other.deletePrefix('');
        await other.dispose();
      });

      final source = await backend.databaseFile('db/profile.db');
      await _writeFakeDatabaseFile(
        (source as DatabaseFileIndexedDb).databaseName,
      );
      final before = await _snapshotDatabase(source.databaseName);

      await backend.copyDatabaseFile('db/profile.db', other, 'db/copy.db');

      final dest =
          await other.databaseFile('db/copy.db') as DatabaseFileIndexedDb;
      expect(dest.databaseName, isNot(source.databaseName));
      expect(await _snapshotDatabase(dest.databaseName), equals(before));
    });

    test('a copy or a move onto its own key keeps the database', () async {
      final source = await backend.databaseFile('db/profile.db');
      await _writeFakeDatabaseFile(
        (source as DatabaseFileIndexedDb).databaseName,
      );
      final before = await _snapshotDatabase(source.databaseName);

      await backend.copyDatabaseFile('db/profile.db', backend, 'db/profile.db');
      expect(await _snapshotDatabase(source.databaseName), equals(before));

      await backend.copy('db/profile.db', 'db/profile.db');
      expect(await _snapshotDatabase(source.databaseName), equals(before));

      await StorageScope(backend).move('db/profile.db', 'db/profile.db');
      expect(await backend.isDatabaseFile('db/profile.db'), isTrue);
      expect(await _snapshotDatabase(source.databaseName), equals(before));
    });

    test('a move to another key through a prefixed scope keeps the whole '
        'database at the destination and leaves none at the source', () async {
      final scope = StorageScope(backend, keyPrefix: 'u');
      final source =
          await scope.databaseFile('db/profile.db') as DatabaseFileIndexedDb;
      await _writeFakeDatabaseFile(source.databaseName);
      final before = await _snapshotDatabase(source.databaseName);

      await scope.move('db/profile.db', 'db/moved.db');

      expect(await scope.isDatabaseFile('db/profile.db'), isFalse);
      expect(await scope.exists('db/profile.db'), isFalse);
      expect(await _databaseNames(), isNot(contains(source.databaseName)));
      expect(await scope.isDatabaseFile('db/moved.db'), isTrue);
      final dest =
          await scope.databaseFile('db/moved.db') as DatabaseFileIndexedDb;
      expect(dest.key, 'db/moved.db');
      expect(await _snapshotDatabase(dest.databaseName), equals(before));
      expect((await scope.listKeys('')).where((k) => k.startsWith('db/')), [
        'db/moved.db',
      ]);
    });

    test('a copy onto its own key deletes no database', () async {
      final source = await backend.databaseFile('db/profile.db');
      await _writeFakeDatabaseFile(
        (source as DatabaseFileIndexedDb).databaseName,
      );

      final deletes = _countDeleteDatabaseCalls();
      try {
        await backend.copyDatabaseFile(
          'db/profile.db',
          backend,
          'db/profile.db',
        );
        await backend.copy('db/profile.db', 'db/profile.db');
        expect(deletes.count(), 0);
      } finally {
        deletes.stop();
      }
    });

    test('a copy onto its own key of a missing source is not found', () async {
      await expectLater(
        backend.copyDatabaseFile('db/none.db', backend, 'db/none.db'),
        throwsA(isA<FileNotFoundError>()),
      );
    });

    test(
      'copyDatabaseFile refuses a key that is not a database file',
      () async {
        await backend.write('db/notes.txt', Uint8List.fromList([1]));

        await expectLater(
          backend.copyDatabaseFile('db/notes.txt', backend, 'db/copy.db'),
          throwsA(isA<FileNotFoundError>()),
        );
      },
    );

    test('delete removes the registry entry and the database', () async {
      final file = await backend.databaseFile('db/profile.db');
      final databaseName = (file as DatabaseFileIndexedDb).databaseName;
      await _writeFakeDatabaseFile(databaseName);
      expect(await _databaseNames(), contains(databaseName));

      await backend.delete('db/profile.db');

      expect(await backend.isDatabaseFile('db/profile.db'), isFalse);
      expect(await backend.exists('db/profile.db'), isFalse);
      expect(await _databaseNames(), isNot(contains(databaseName)));
    });

    test(
      'deletePrefix removes database files under it and leaves siblings',
      () async {
        final inside =
            await backend.databaseFile('db/one.db') as DatabaseFileIndexedDb;
        await _writeFakeDatabaseFile(inside.databaseName);
        final sibling =
            await backend.databaseFile('other/two.db') as DatabaseFileIndexedDb;
        await _writeFakeDatabaseFile(sibling.databaseName);

        await backend.deletePrefix('db/');

        expect(await backend.isDatabaseFile('db/one.db'), isFalse);
        expect(await _databaseNames(), isNot(contains(inside.databaseName)));
        expect(await backend.isDatabaseFile('other/two.db'), isTrue);
        expect(await _databaseNames(), contains(sibling.databaseName));
      },
    );

    test('object reads of a database-file key are not found', () async {
      final file =
          await backend.databaseFile('db/profile.db') as DatabaseFileIndexedDb;
      await _writeFakeDatabaseFile(file.databaseName);

      const key = 'db/profile.db';
      await expectLater(backend.read(key), throwsA(isA<FileNotFoundError>()));
      await expectLater(
        backend.readStream(key).toList(),
        throwsA(isA<FileNotFoundError>()),
      );
      await expectLater(
        backend.readRange(key, start: 0, length: 1),
        throwsA(isA<FileNotFoundError>()),
      );
      await expectLater(
        backend.materialize(key),
        throwsA(isA<FileNotFoundError>()),
      );
      await expectLater(
        backend.updateMetadata(key, contentType: 'text/plain'),
        throwsA(isA<FileNotFoundError>()),
      );
    });

    test('a database file with no registry record is swept', () async {
      // The residue of a crash between naming a database file and writing
      // its registry record. A fresh backend over the same bucket
      // sweeps it on its first operation.
      const bucket = 'cellar_dbfile_orphan';
      final orphan = '${bucket}__engine__db/ghost.db';
      await _writeFakeDatabaseFile(orphan);
      expect(await _databaseNames(), contains(orphan));

      final fresh = IndexedDbBackend(dbName: bucket);
      addTearDown(fresh.dispose);
      await fresh.exists('anything');

      expect(await _databaseNames(), isNot(contains(orphan)));
    });

    test('the sweep leaves a registered database file alone', () async {
      const bucket = 'cellar_dbfile_keeper';
      final first = IndexedDbBackend(dbName: bucket);
      final file =
          await first.databaseFile('db/keep.db') as DatabaseFileIndexedDb;
      await _writeFakeDatabaseFile(file.databaseName);
      await first.dispose();

      final second = IndexedDbBackend(dbName: bucket);
      addTearDown(() async {
        await second.deletePrefix('');
        await second.dispose();
      });
      await second.exists('anything');

      expect(await _databaseNames(), contains(file.databaseName));
    });

    test(
      'a decorator offers the same host and the same database file',
      () async {
        final encrypted = EncryptedBackend(
          inner: backend,
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('database-file-key'),
        );
        final host = encrypted.capabilities.databaseFiles!;
        expect(host, same(backend));

        final direct = await backend.databaseFile('db/profile.db');
        final throughDecorator = await StorageScope(
          encrypted,
        ).databaseFile('db/profile.db');

        expect(throughDecorator, equals(direct));
        expect(await host.isDatabaseFile('db/profile.db'), isTrue);
      },
    );

    test('a wrapper that does not pass the host on hides it, typed', () async {
      final hidden = CapabilityWrapper(backend);
      final encryptedOverHidden = EncryptedBackend(
        inner: hidden,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('database-file-key'),
      );

      for (final stack in <StorageBackend>[hidden, encryptedOverHidden]) {
        expect(stack.capabilities.databaseFiles, isNull);
        final scope = StorageScope(stack);
        expect(await scope.isDatabaseFile('db/profile.db'), isFalse);
        await expectLater(
          scope.databaseFile('db/profile.db'),
          throwsA(isA<DatabaseFileUnsupportedError>()),
        );
      }
    });

    test('a wrapper that passes the host on offers it', () async {
      final open = CapabilityWrapper(backend, passesOn: true);

      expect(open.capabilities.databaseFiles, same(backend));
      final file = await StorageScope(open).databaseFile('db/profile.db');
      expect(file, isA<DatabaseFileIndexedDb>());
    });

    test('every stack over IndexedDB says what it can do', () async {
      final chunked = ChunkedBackend(backing: backend);
      final encrypted = EncryptedBackend(
        inner: backend,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('database-file-key'),
      );
      final encryptedOverChunked = EncryptedBackend(
        inner: chunked,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('database-file-key'),
      );

      expect(backend.capabilities.databaseFiles, same(backend));
      expect(backend.capabilities.chunkStore, isNull);
      for (final stack in <StorageBackend>[
        chunked,
        encrypted,
        encryptedOverChunked,
      ]) {
        expect(stack.capabilities.databaseFiles, same(backend));
        expect(stack.capabilities.chunkStore, isNull);
      }
    });

    group('stored-bytes reports', () {
      late List<StoredBytesReport> got;

      setUp(() {
        got = [];
        final stop = backend.capabilities.storedBytes!.listen(got.add);
        addTearDown(stop);
      });

      test('databaseFile reports unknown for its key', () async {
        await backend.databaseFile('db/profile.db');
        expect(got, [const StoredBytesUnknown('db/profile.db')]);
      });

      test('delete of a database file reports unknown, of a missing key '
          'nothing', () async {
        await backend.databaseFile('db/profile.db');
        got.clear();
        await backend.delete('db/other.db');
        expect(got, isEmpty);
        await backend.delete('db/profile.db');
        expect(got, [const StoredBytesUnknown('db/profile.db')]);
      });

      test('deletePrefix reports unknown for its prefix', () async {
        await backend.databaseFile('db/profile.db');
        got.clear();
        await backend.deletePrefix('db/');
        expect(got, everyElement(const StoredBytesUnknown('db/')));
        expect(got, isNotEmpty);
      });

      test('copyDatabaseFile reports unknown on the destination', () async {
        final other = IndexedDbBackend(dbName: 'cellar_dbfile_dest_$counter');
        addTearDown(() async {
          await other.deletePrefix('');
          await other.dispose();
        });
        await backend.databaseFile('db/profile.db');
        final destGot = <StoredBytesReport>[];
        addTearDown(other.capabilities.storedBytes!.listen(destGot.add));
        got.clear();
        await backend.copyDatabaseFile('db/profile.db', other, 'copy.db');
        expect(got, isEmpty);
        expect(destGot, everyElement(const StoredBytesUnknown('copy.db')));
        expect(destGot, isNotEmpty);
      });
    });
  });
}

// ── A fake engine: an arbitrary IndexedDB database under cellar's name ──
//
// Shaped like the database a virtual filesystem keeps: one store with an
// in-line key path and an index, one out-of-line store holding the bytes
// under array keys. Written through package:web directly, exactly as a
// real engine would — cellar only ever names this database.

const _fakeVersion = 3;

Future<void> _writeFakeDatabaseFile(String name) async {
  final db = await _open(
    name,
    version: _fakeVersion,
    onUpgrade: (db) {
      final files = db.createObjectStore(
        'files',
        web.IDBObjectStoreParameters(
          keyPath: 'name'.toJS,
          autoIncrement: false,
        ),
      );
      files.createIndex(
        'byLength',
        'length'.toJS,
        web.IDBIndexParameters(unique: false, multiEntry: false),
      );
      db.createObjectStore('blocks');
    },
  );

  final filesTx = db.transaction('files'.toJS, 'readwrite');
  final files = filesTx.objectStore('files');
  files.put(<String, Object?>{'name': 'database', 'length': 4196}.jsify());
  files.put(<String, Object?>{'name': 'journal', 'length': 0}.jsify());
  await _transactionDone(filesTx);

  final blocksTx = db.transaction('blocks'.toJS, 'readwrite');
  final blocks = blocksTx.objectStore('blocks');
  blocks.put(
    Uint8List.fromList(List<int>.generate(100, (i) => i)).toJS,
    <JSAny>['database'.toJS, 0.toJS].toJS,
  );
  blocks.put(Uint8List(4096).toJS, <JSAny>['database'.toJS, 4096.toJS].toJS);
  blocks.put('abc'.toJS, 'label'.toJS);
  await _transactionDone(blocksTx);

  db.close();
}

/// Counts the calls to `indexedDB.deleteDatabase` until `stop` is called.
({int Function() count, void Function() stop}) _countDeleteDatabaseCalls() {
  final eval = web.window.getProperty<JSFunction>('eval'.toJS);
  eval.callAsFunction(
    null,
    '''
(() => {
  const proto = IDBFactory.prototype;
  const original = proto.deleteDatabase;
  globalThis.__cellarDeleteCalls = 0;
  globalThis.__cellarDeleteOriginal = original;
  proto.deleteDatabase = function (...args) {
    globalThis.__cellarDeleteCalls += 1;
    return original.apply(this, args);
  };
})()
'''
        .toJS,
  );
  return (
    count: () => (web.window.getProperty<JSNumber>(
      '__cellarDeleteCalls'.toJS,
    )).toDartInt,
    stop: () {
      eval.callAsFunction(
        null,
        'IDBFactory.prototype.deleteDatabase = globalThis.__cellarDeleteOriginal'
            .toJS,
      );
    },
  );
}

/// Everything about a database that a faithful copy must reproduce.
Future<Map<String, Object?>> _snapshotDatabase(String name) async {
  final db = await _open(name);
  try {
    final stores = <Map<String, Object?>>[];
    for (var i = 0; i < db.objectStoreNames.length; i++) {
      final storeName = db.objectStoreNames.item(i)!;
      final tx = db.transaction(storeName.toJS, 'readonly');
      final store = tx.objectStore(storeName);

      final indexes = <Map<String, Object?>>[];
      for (var j = 0; j < store.indexNames.length; j++) {
        final index = store.index(store.indexNames.item(j)!);
        indexes.add(<String, Object?>{
          'name': index.name,
          'keyPath': index.keyPath.dartify(),
          'unique': index.unique,
          'multiEntry': index.multiEntry,
        });
      }

      stores.add(<String, Object?>{
        'name': storeName,
        'keyPath': store.keyPath.dartify(),
        'autoIncrement': store.autoIncrement,
        'indexes': indexes,
        'records': await _readRecords(db, storeName),
      });
    }
    return <String, Object?>{'version': db.version, 'stores': stores};
  } finally {
    db.close();
  }
}

Future<List<Map<String, Object?>>> _readRecords(
  web.IDBDatabase db,
  String storeName,
) {
  final tx = db.transaction(storeName.toJS, 'readonly');
  final request = tx.objectStore(storeName).openCursor();

  final records = <Map<String, Object?>>[];
  final completer = Completer<List<Map<String, Object?>>>();
  request.onsuccess = (web.Event event) {
    final cursor = request.result;
    if (cursor == null) {
      completer.complete(records);
      return;
    }
    final valueCursor = cursor as web.IDBCursorWithValue;
    records.add(<String, Object?>{
      'key': valueCursor.key.dartify(),
      'value': _describe(valueCursor.value),
    });
    valueCursor.continue_();
  }.toJS;
  request.onerror = (web.Event event) {
    completer.completeError(StateError('cursor failed on $storeName'));
  }.toJS;
  return completer.future;
}

Object? _describe(JSAny? value) {
  if (value != null && value.isA<JSUint8Array>()) {
    return (value as JSUint8Array).toDart.toList();
  }
  return value.dartify();
}

Future<List<String>> _databaseNames() async {
  final infos = await web.window.self.indexedDB.databases().toDart;
  return [for (final info in infos.toDart) info.name];
}

Future<web.IDBDatabase> _open(
  String name, {
  int? version,
  void Function(web.IDBDatabase db)? onUpgrade,
}) {
  final completer = Completer<web.IDBDatabase>();
  final request = version == null
      ? web.window.self.indexedDB.open(name)
      : web.window.self.indexedDB.open(name, version);
  if (onUpgrade != null) {
    request.onupgradeneeded = (web.IDBVersionChangeEvent event) {
      onUpgrade(request.result as web.IDBDatabase);
    }.toJS;
  }
  request.onsuccess = (web.Event event) {
    completer.complete(request.result as web.IDBDatabase);
  }.toJS;
  request.onerror = (web.Event event) {
    completer.completeError(StateError('failed to open $name'));
  }.toJS;
  return completer.future;
}

Future<void> _transactionDone(web.IDBTransaction tx) {
  final completer = Completer<void>();
  tx.oncomplete = (web.Event event) {
    completer.complete();
  }.toJS;
  tx.onerror = (web.Event event) {
    completer.completeError(StateError('transaction failed'));
  }.toJS;
  return completer.future;
}
