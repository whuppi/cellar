/// The store access of `IndexedDbBackend` when an older build holds the
/// database: the state, the wait and the notice of an open that is blocked.
/// Invoked ONLY by the web suite.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart'
    show indexedDbObjectsStore, indexedDbPartsStore;
import 'package:cellar/src/backends/indexed_db/format/indexed_db_schema.dart'
    show databaseVersionOf, indexedDbSchemaVersion;
import 'package:cellar/src/backends/indexed_db/indexed_db_opening.dart';
import 'package:cellar/src/contract/store_access.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/fake_encryptor.dart';
import '../../harness/heard_by_zone.dart';
import '../../harness/real_time.dart';
import '../../harness/sha256.dart';
import '../../harness/step_log.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_fixture_loader.dart';
import 'indexed_db_helpers.dart' show blobOfPart;
import 'new_tab_stand_in.dart';
import 'old_stores.dart' show defaultStackStore, loadOldStores;
import 'old_tab_stand_in.dart';

var _databases = 0;

/// The notice of a held store, passed on to [onHeld]. The store also sends
/// other notices, such as the one of an upgrade from the 1.0.0 layout, which a
/// test of holds must not count.
void Function(String) heldNotice(void Function() onHeld) => (String message) {
  if (message.contains('older build')) onHeld();
};

/// Counts the `open` requests the page sends for [databaseName] until the
/// returned restore runs.
void Function() _countOpens(
  String databaseName,
  void Function({required bool probe}) onOpen,
) {
  final factory = web.window.indexedDB as JSObject;
  final original = factory.getProperty<JSFunction>('open'.toJS);
  factory.setProperty(
    'open'.toJS,
    ((JSAny? name, [JSAny? version]) {
      if ((name as JSString?)?.toDart == databaseName) {
        onOpen(probe: version == null);
      }
      final args = [factory, name, if (version != null) version];
      return (original as JSObject).callMethodVarArgs<JSAny?>(
        'call'.toJS,
        args,
      );
    }).toJS,
  );
  return () => factory.setProperty('open'.toJS, original);
}

/// Makes [name] at version 1 with one store that is not cellar's: a database
/// no cellar build made, or one whose 1.0.0 layout was never written.
Future<void> _plantForeignDatabase(String name) async {
  final done = Completer<void>();
  final request = web.window.indexedDB.open(name, 1);
  request.onupgradeneeded = ((web.Event _) {
    (request.result as web.IDBDatabase).createObjectStore('other');
  }).toJS;
  request.onsuccess = ((web.Event _) {
    (request.result as web.IDBDatabase).close();
    if (!done.isCompleted) done.complete();
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(StateError('plant failed'));
  }).toJS;
  await done.future;
}

// ── A newer build closes the connection inside a call (B2) ──────────────

var _midDatabases = 0;

final _midOriginals = <JSObject, JSAny?>{};

/// How another connection reaches the open one: a newer build's upgrade (the
/// browser queues the `versionchange` as a task, or dispatches it at once), a
/// delete of the database, or a `close` the browser sends by itself.
enum _MidMode { queued, synchronous, deleted, closed }

/// Acts on the open connection [db] of [name] as [mode] says, inside a call.
Future<void> _midAct(String name, _MidMode mode, JSObject db) {
  final done = Completer<void>();
  switch (mode) {
    case _MidMode.queued || _MidMode.synchronous:
      _newerBuildUpgrades(name, mode, db);
      done.complete();
    case _MidMode.deleted:
      final request = web.window.indexedDB.deleteDatabase(name);
      void end(web.Event _) => done.complete();
      request.onsuccess = end.toJS;
      request.onerror = end.toJS;
    case _MidMode.closed:
      final connection = db as web.IDBDatabase;
      connection.close();
      connection.dispatchEvent(web.Event('close'));
      done.complete();
  }
  return done.future;
}

void _restoreMidCall() {
  _midOriginals.forEach((proto, original) {
    proto.setProperty('transaction'.toJS, original);
  });
  _midOriginals.clear();
}

/// Asks for the version after the one this code opens, of [name], from a second
/// connection of this page and lets go of it once the upgrade ends. A
/// synchronous upgrade first dispatches `versionchange` at [db], which closes
/// the connection before the call goes on.
void _newerBuildUpgrades(String name, _MidMode mode, JSObject db) {
  final request = web.window.indexedDB.open(
    name,
    databaseVersionOf(indexedDbSchemaVersion + 1),
  );
  request.onsuccess = ((web.Event _) {
    (request.result as web.IDBDatabase).close();
  }).toJS;
  if (mode == _MidMode.synchronous) {
    (db as web.IDBDatabase).dispatchEvent(web.Event('versionchange'));
  }
}

/// Makes the [nth] `transaction` call (1-based) on a connection to [name] run
/// [hook] first, with that connection. Other databases are not counted.
void _patchMidCall(String name, int nth, void Function(JSObject db) hook) {
  final proto = globalContext
      .getProperty<JSObject>('IDBDatabase'.toJS)
      .getProperty<JSObject>('prototype'.toJS);
  final original = proto.getProperty<JSFunction>('transaction'.toJS);
  _midOriginals.putIfAbsent(proto, () => original);
  final state = JSObject()
    ..setProperty('name'.toJS, name.toJS)
    ..setProperty('nth'.toJS, nth.toJS)
    ..setProperty('count'.toJS, 0.toJS)
    ..setProperty('hook'.toJS, ((JSObject db) => hook(db)).toJS);
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'state'.toJS,
        'return function () {'
                ' if (this.name === state.name) {'
                '   state.count++;'
                '   if (state.count === state.nth) state.hook(this);'
                ' }'
                ' return original.apply(this, arguments); };'
            .toJS,
      );
  proto.setProperty(
    'transaction'.toJS,
    factory.callAsFunction(null, original, state),
  );
}

/// The result of a plain request, once it ends.
Future<JSAny?> _resolved(web.IDBRequest request) {
  final done = Completer<JSAny?>();
  request.onsuccess = ((web.Event _) {
    if (!done.isCompleted) done.complete(request.result);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(StateError('plain read failed'));
  }).toJS;
  return done.future;
}

/// The problems of the objects of [name], read with plain calls: each record
/// names a generation whose parts are all there, with the record's size. An
/// empty list when the database does not exist.
Future<List<String>> _halfObjectProblems(String name) async {
  if (await _storedVersion(name) == 0) return const [];
  final db =
      (await _resolved(web.window.indexedDB.open(name)))! as web.IDBDatabase;
  try {
    final tx = db.transaction(
      [indexedDbObjectsStore.toJS, indexedDbPartsStore.toJS].toJS,
      'readonly',
    );
    final objects = tx.objectStore(indexedDbObjectsStore);
    final parts = tx.objectStore(indexedDbPartsStore);
    final objectKeys =
        (await _resolved(objects.getAllKeys()))! as JSArray<JSAny?>;
    final objectValues =
        (await _resolved(objects.getAll()))! as JSArray<JSAny?>;
    final partKeys = (await _resolved(parts.getAllKeys()))! as JSArray<JSAny?>;
    final partBlobs = (await _resolved(parts.getAll()))! as JSArray<JSAny?>;

    final sizes = <String, int>{};
    final pk = partKeys.toDart;
    final pb = partBlobs.toDart;
    for (var i = 0; i < pk.length; i++) {
      final id = (pk[i]! as JSArray<JSAny?>).toDart;
      final partKey =
          '${(id[0]! as JSString).toDart}|'
          '${(id[1]! as JSString).toDart}|${(id[2]! as JSNumber).toDartInt}';
      sizes[partKey] = blobOfPart(pb[i]!).size;
    }

    final problems = <String>[];
    final ok = objectKeys.toDart;
    final ov = objectValues.toDart;
    for (var i = 0; i < ok.length; i++) {
      final key = (ok[i]! as JSString).toDart;
      if (key.isEmpty || ov[i] == null) continue;
      final record = ov[i]!.dartify()! as Map<Object?, Object?>;
      final generation = record['generation']! as String;
      final partCount = (record['partCount']! as num).toInt();
      final size = (record['size']! as num).toInt();
      var total = 0;
      for (var index = 0; index < partCount; index++) {
        final found = sizes['$key|$generation|$index'];
        if (found == null) {
          problems.add('$key: part $index of $generation is missing');
        } else {
          total += found;
        }
      }
      if (total != size) {
        problems.add('$key: parts hold $total bytes, the record says $size');
      }
    }
    return problems;
  } finally {
    db.close();
  }
}

typedef _MidPath = (
  String,
  Future<void> Function(IndexedDbBackend),
  Future<Object?> Function(IndexedDbBackend),
);

void _registerMidCallTests() {
  tearDown(_restoreMidCall);

  Future<void> small(IndexedDbBackend b) async {
    for (var i = 1; i <= 5; i++) {
      await b.write('a/$i', Uint8List.fromList([i]));
    }
  }

  Future<void> big(IndexedDbBackend b) async {
    await small(b);
    await b.write('big', Uint8List(9 * 1024 * 1024));
  }

  Future<void> listing(IndexedDbBackend b) async {
    for (var i = 0; i < 200; i++) {
      await b.write('l/$i', Uint8List.fromList([i % 256]));
    }
  }

  Future<void> prefix(IndexedDbBackend b) async {
    for (var i = 1; i <= 3; i++) {
      await b.write('d/$i', Uint8List.fromList([i]));
    }
  }

  final paths = <_MidPath>[
    (
      'write 9 MiB',
      small,
      (b) async {
        await b.write('new', Uint8List(9 * 1024 * 1024));
        return null;
      },
    ),
    (
      'streamed write',
      small,
      (b) async {
        await b.writeStream(
          's',
          Stream<List<int>>.fromIterable([
            Uint8List(4 * 1024 * 1024),
            Uint8List(4 * 1024 * 1024),
            Uint8List(1024 * 1024),
          ]),
        );
        return null;
      },
    ),
    ('read', small, (b) => b.read('a/1')),
    (
      'readStream of two parts',
      big,
      (b) async {
        await for (final _ in b.readStream('big')) {}
        return null;
      },
    ),
    (
      'readRange across a part boundary',
      big,
      (b) => b.readRange('big', start: 4 * 1024 * 1024 - 2, length: 10),
    ),
    (
      'copy',
      small,
      (b) async {
        await b.copy('a/2', 'a/2c');
        return null;
      },
    ),
    (
      'move',
      small,
      (b) async {
        await b.capabilities.mover!.move('a/3', 'a/3m');
        return null;
      },
    ),
    (
      'replaceMetadata',
      small,
      (b) async {
        await b.replaceMetadata('a/4', contentType: 'x/y');
        return null;
      },
    ),
    (
      'listing of 200 objects',
      listing,
      (b) async {
        await b.listPage('l/', limit: 200);
        return null;
      },
    ),
    (
      'deletePrefix',
      prefix,
      (b) async {
        await b.deletePrefix('d/');
        return null;
      },
    ),
    (
      'sweep',
      small,
      (b) async {
        await b.capabilities.leftovers!.sweep();
        return null;
      },
    ),
    (
      'materialize',
      big,
      (b) async {
        final made = await b.capabilities.materializer!.materialize('big');
        await made.dispose();
        return null;
      },
    ),
    (
      'clear',
      small,
      (b) async {
        await b.clear();
        return null;
      },
    ),
  ];

  for (final mode in _MidMode.values) {
    for (final (label, seed, call) in paths) {
      test('$label, ${mode.name}: each call ends with success, '
          'IncompatibleStoreError or (after a delete) WriteError, never a hang, '
          'a raw error or a record without its parts', () async {
        final failures = <String>[];
        var nth = 0;
        for (nth = 1; nth <= 80; nth++) {
          final name = 'cellar_mid_${_midDatabases++}';
          final b = IndexedDbBackend(databaseName: name);
          var fired = false;
          await seed(b);
          var acted = Future<void>.value();
          _patchMidCall(name, nth, (db) {
            fired = true;
            acted = _midAct(name, mode, db);
          });
          var outcome = 'ok';
          try {
            await call(b)
                .boundedStep(const Duration(seconds: 20), '$label, n=$nth');
          } on TimeoutException {
            outcome = 'HANG';
          } catch (error) {
            outcome = switch (error) {
              IncompatibleStoreError() => 'IncompatibleStoreError',
              WriteError() => 'WriteError',
              ReadError() => 'ReadError',
              ObjectNotFoundError() => 'ObjectNotFoundError',
              _ => 'raw ${error.runtimeType}',
            };
          }
          _restoreMidCall();
          final losing = mode == _MidMode.deleted || mode == _MidMode.closed;
          if (fired && losing) {
            // The delete may end after the call: a write it lands in fails, and
            // rightly, so the next write waits for it.
            await acted.boundedStep(
              const Duration(seconds: 20),
              'the delete ends, n=$nth',
            );
            try {
              await b
                  .write('after', Uint8List.fromList([1]))
                  .boundedStep(const Duration(seconds: 20), 'write after');
              final back = await b
                  .read('after')
                  .boundedStep(const Duration(seconds: 20), 'read after');
              if (back.length != 1) {
                failures.add('n=$nth read after: ${back.length} bytes');
              }
            } catch (error) {
              failures.add('n=$nth write or read after: ${error.runtimeType}');
            }
          }
          await b.dispose();
          final half = await _halfObjectProblems(name).boundedStep(
            const Duration(seconds: 20),
            'the plain read of $label, n=$nth',
          );
          failures.addAll(half.map((p) => 'n=$nth half object: $p'));
          if (!fired) break;
          final lostParts =
              losing &&
              const {
                'WriteError',
                'ReadError',
                'ObjectNotFoundError',
              }.contains(outcome);
          if (outcome != 'ok' &&
              outcome != 'IncompatibleStoreError' &&
              !lostParts) {
            failures.add('n=$nth $outcome');
          }
        }
        print(
          'MID | $label | ${mode.name} | calls=${nth - 1} | '
          '${failures.isEmpty ? 'clean' : failures.join('; ')}',
        );
        expect(failures, isEmpty, reason: '$label, ${mode.name}');
      }, timeout: t(60));
    }
  }
}

// ── A page lets go before it asks again ──────────────────────────────

var _letDatabases = 0;

/// One connection the page opened, as the test sees it: its running
/// transactions and whether the page closed it.
final class _LetConn {
  _LetConn(this.db);

  final web.IDBDatabase db;
  int running = 0;
  bool closed = false;
}

/// Watches, from outside the store, every open the page sends for [name] and
/// every connection that open yields. A failure is recorded when an open is
/// sent while a closed connection still runs a transaction, or while another
/// connection of the page is open.
final class _LetLedger {
  _LetLedger._(this.name);

  final String name;
  final List<_LetConn> _conns = [];
  final List<String> failures = [];
  int probes = 0;
  int transactions = 0;

  /// Whether an open sent while another connection of the page is open is a
  /// failure. Two cellars on one name hold a connection each, so a case with
  /// two of them turns it off and checks the closed connections alone.
  bool checkOpen = true;
  void Function(int nth)? onTransaction;
  void Function()? _restore;

  static _LetLedger install(String name) {
    final ledger = _LetLedger._(name);
    final factory = web.window.indexedDB as JSObject;
    final original = factory.getProperty<JSFunction>('open'.toJS);
    factory.setProperty(
      'open'.toJS,
      ((JSAny? target, [JSAny? version]) {
        final ours = (target as JSString?)?.toDart == name;
        if (ours) ledger._sending(version == null);
        final args = [factory, target, if (version != null) version];
        final request =
            (original as JSObject).callMethodVarArgs<JSAny?>('call'.toJS, args)!
                as web.IDBOpenDBRequest;
        if (ours) {
          request.addEventListener(
            'success',
            ((web.Event _) {
              ledger._track(request.result as web.IDBDatabase);
            }).toJS,
          );
        }
        return request;
      }).toJS,
    );
    ledger._restore = () => factory.setProperty('open'.toJS, original);
    return ledger;
  }

  void uninstall() => _restore?.call();

  void _sending(bool probe) {
    if (probe) probes++;
    final closedRunning = _conns.where((c) => c.closed && c.running > 0).length;
    final open = _conns.where((c) => !c.closed).length;
    if (closedRunning > 0) {
      failures.add(
        'an open was sent while $closedRunning closed connection(s) still ran '
        'a transaction',
      );
    }
    if (checkOpen && open > 0) {
      failures.add(
        'an open was sent while $open connection(s) of the page were open',
      );
    }
  }

  void _track(web.IDBDatabase db) {
    final conn = _LetConn(db);
    _conns.add(conn);
    final object = db as JSObject;
    final transaction = object.getProperty<JSFunction>('transaction'.toJS);
    object.setProperty(
      'transaction'.toJS,
      ((JSAny stores, [JSAny? mode, JSAny? options]) {
        transactions++;
        onTransaction?.call(transactions);
        final args = [
          db,
          stores,
          if (mode != null) mode,
          if (options != null) options,
        ];
        final tx =
            (transaction as JSObject).callMethodVarArgs<JSAny?>(
                  'call'.toJS,
                  args,
                )!
                as web.IDBTransaction;
        conn.running++;
        var ended = false;
        final done = ((web.Event _) {
          if (ended) return;
          ended = true;
          conn.running--;
        }).toJS;
        tx.addEventListener('complete', done);
        tx.addEventListener('abort', done);
        return tx;
      }).toJS,
    );
    final close = object.getProperty<JSFunction>('close'.toJS);
    object.setProperty(
      'close'.toJS,
      (() {
        conn.closed = true;
        (close as JSObject).callMethodVarArgs<JSAny?>('call'.toJS, [db]);
      }).toJS,
    );
  }
}

/// Runs [scenario] once for each transaction the page makes from 1 to 8 of its
/// write, and collects what the ledger failed on.
Future<List<String>> _letGoCases(
  Future<void> Function(
    String name,
    _LetLedger ledger,
    int nth,
    Future<void> Function(Future<void> Function()) worker,
  )
  scenario,
) async {
  final failures = <String>[];
  for (var nth = 1; nth <= 8; nth++) {
    final name = 'cellar_let_${_letDatabases++}';
    final ledger = _LetLedger.install(name);
    final workers = <Future<void>>[];
    try {
      await scenario(name, ledger, nth, (start) {
        final run = start();
        workers.add(run);
        return run;
      });
    } finally {
      ledger.uninstall();
    }
    failures.addAll(ledger.failures.map((f) => 'n=$nth $f'));
    for (final worker in workers) {
      await worker.boundedStep(
        const Duration(seconds: 20),
        'the worker upgrade, n=$nth',
      );
    }
  }
  return failures;
}

void _registerLetGoTests() {
  test('a 9 MiB write, and a worker tab upgrades mid-write: no open is sent '
      'while a closed connection runs a transaction or another connection of '
      'the page is open; the write ends saved or typed', () async {
    final failures = await _letGoCases((name, ledger, nth, worker) async {
      final b = IndexedDbBackend(databaseName: name);
      await b.write('seed', Uint8List.fromList([1]));
      final base = ledger.transactions;
      var fired = false;
      ledger.onTransaction = (n) {
        if (!fired && n - base == nth) {
          fired = true;
          unawaited(worker(() => upgradeToNewer(name)));
        }
      };
      try {
        await b
            .write('big', Uint8List(9 * 1024 * 1024))
            .boundedStep(const Duration(seconds: 20), 'the 9 MiB write');
      } on StorageError {
        // A typed refusal is an outcome of the write.
      } on StateError {
        // A disposed or refused backend is an outcome of the write.
      } finally {
        await b.dispose();
      }
    });
    expect(failures, isEmpty, reason: 'a 9 MiB write, a worker upgrade');
  }, timeout: t(60));

  test('two cellars on one name, one saving while a worker tab upgrades: no '
      'open is sent while a closed connection runs a transaction; one probe; '
      'each listener hears the change once', () async {
    final failures = await _letGoCases((name, ledger, nth, worker) async {
      ledger.checkOpen = false;
      final saver = IndexedDbBackend(databaseName: name);
      final other = IndexedDbBackend(databaseName: name);
      await saver.write('seed', Uint8List.fromList([1]));
      final heard = [0, 0];
      final listeners = [
        for (var i = 0; i < 2; i++)
          accessChangesOf(name).listen((access) {
            if (access == StoreAccess.supersededByNewerBuild) heard[i]++;
          }),
      ];
      final base = ledger.transactions;
      var fired = false;
      Future<void>? upgrade;
      ledger.onTransaction = (n) {
        if (!fired && n - base == nth) {
          fired = true;
          upgrade = worker(() => upgradeToNewer(name));
        }
      };
      try {
        await saver
            .write('big', Uint8List(9 * 1024 * 1024))
            .boundedStep(const Duration(seconds: 20), 'the 9 MiB write');
      } on StorageError {
        // A typed refusal is an outcome of the write.
      } on StateError {
        // A refused backend is an outcome of the write.
      }
      await upgrade?.boundedStep(
        const Duration(seconds: 20),
        'the worker upgrade',
      );
      ledger.onTransaction = null;
      await other
          .read('seed')
          .boundedStep(const Duration(seconds: 20), 'the other cellar reads')
          .then<void>((_) {}, onError: (Object _) {});
      for (final listener in listeners) {
        await listener.cancel();
      }
      await saver.dispose();
      await other.dispose();
      // One versionless open is the probe that the closed connection's
      // versionchange starts: it asks what became of the name. A second is the
      // second cellar's answer to its own VersionError, sent only when that
      // cellar opens before the probe has found the name superseded; after
      // that it is refused with no open. So one or two, never more.
      if (fired && ledger.probes > 2) {
        ledger.failures.add('probes ${ledger.probes}, want at most 2');
      }
      if (fired && heard.any((count) => count != 1)) {
        ledger.failures.add('listeners heard the change $heard times, want 1');
      }
    });
    expect(failures, isEmpty, reason: 'two cellars, one saving');
  }, timeout: t(60));

  test('a backend disposed in a write, a new backend opened at once, a worker '
      'tab upgrading: no open is sent while a closed connection runs a '
      'transaction; each ends typed or saved', () async {
    final failures = await _letGoCases((name, ledger, nth, worker) async {
      // The disposed backend may still hold its connection open while it ends
      // what it runs, so only the closed ones are checked.
      ledger.checkOpen = false;
      final first = IndexedDbBackend(databaseName: name);
      await first.write('seed', Uint8List.fromList([1]));
      final base = ledger.transactions;
      var fired = false;
      IndexedDbBackend? second;
      Future<void>? reading;
      Future<void>? upgrade;
      ledger.onTransaction = (n) {
        if (!fired && n - base == nth) {
          fired = true;
          unawaited(first.dispose());
          second = IndexedDbBackend(databaseName: name);
          // Listened to from here: it may end before the upgrade does.
          reading = second!
              .read('seed')
              .then<void>(
                (_) {},
                onError: (Object error) {
                  if (error is! StorageError && error is! StateError) {
                    ledger.failures.add(
                      'the new cellar: raw ${error.runtimeType}',
                    );
                  }
                },
              );
          upgrade = worker(() => upgradeToNewer(name));
        }
      };
      try {
        await first
            .write('big', Uint8List(9 * 1024 * 1024))
            .boundedStep(const Duration(seconds: 20), 'the 9 MiB write');
      } on StorageError {
        // A typed refusal is an outcome of the write.
      } on StateError {
        // A disposed backend is an outcome of the write.
      }
      await upgrade?.boundedStep(
        const Duration(seconds: 20),
        'the worker upgrade',
      );
      await reading?.boundedStep(
        const Duration(seconds: 20),
        'the new cellar reads',
      );
      await first.dispose();
      await second?.dispose();
    });
    expect(failures, isEmpty, reason: 'disposed, then a new cellar');
  }, timeout: t(60));
}

/// Registers the old-tab tests of `IndexedDbBackend`.
void runIndexedDbOldTabBattery() {
  setUpAll(loadOldStores);
  group(
    'old tab: a newer build closes the connection inside a call',
    _registerMidCallTests,
  );
  group('old tab: a page lets go before it asks again', _registerLetGoTests);
  group('old tab: store access of IndexedDbBackend', () {
    tearDown(resetStoreAccessForTests);

    test('a store nobody holds reports free through its capability', () async {
      final name = 'cellar_old_tab_access_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final reporter = backend.capabilities.storeAccess;
      expect(reporter, isNotNull);
      expect(reporter!.access, StoreAccess.free);
    });

    test(
      'a store held past a second is reported held, with one notice',
      () async {
        final name = 'cellar_old_tab_held_${_databases++}';
        final tab = await OldTabStandIn.open(name);
        addTearDown(tab.terminate);
        var notices = 0;
        final first = IndexedDbBackend(
          databaseName: name,
          onNotice: heldNotice(() => notices++),
        );
        addTearDown(first.dispose);
        final second = IndexedDbBackend(databaseName: name);
        addTearDown(second.dispose);

        final read = first.exists('missing');
        final joined = second.exists('missing');
        await givenTime(
          const Duration(milliseconds: 1500),
          stays: 'the open of the held store is still pending',
        );
        expect(
          first.capabilities.storeAccess!.access,
          StoreAccess.heldByOlderBuild,
        );
        expect(
          second.capabilities.storeAccess!.access,
          StoreAccess.heldByOlderBuild,
        );
        expect(notices, 1);

        await tab.close();
        expect(
          await Future.wait([read, joined]).boundedStep(
            const Duration(seconds: 20),
            'the reads finish once the 1.0.0 tab lets go',
          ),
          everyElement(isFalse),
        );
        expect(first.capabilities.storeAccess!.access, StoreAccess.free);
        expect(notices, 1);
      },
    );

    test('a notice of a held store that throws goes to the zone once, and the '
        'open ends when the tab lets go', () async {
      final name = 'cellar_old_tab_held_throws_${_databases++}';
      final tab = await OldTabStandIn.open(name);
      addTearDown(tab.terminate);
      final heard = await heardByZone(() async {
        final backend = IndexedDbBackend(
          databaseName: name,
          onNotice: heldNotice(() => throw StateError('held')),
        );
        addTearDown(backend.dispose);
        final read = backend.exists('missing');
        await givenTime(
          const Duration(milliseconds: 1500),
          stays: 'the open of the held store is still pending',
        );
        expect(
          backend.capabilities.storeAccess!.access,
          StoreAccess.heldByOlderBuild,
        );
        await tab.close();
        expect(
          await read.boundedStep(
            const Duration(seconds: 20),
            'the read finishes once the 1.0.0 tab lets go',
          ),
          isFalse,
        );
      });
      expect(heard, [
        isA<StateError>().having((error) => error.message, 'message', 'held'),
      ]);
    });

    test('a store nobody holds is never reported held', () async {
      final name = 'cellar_old_tab_fast_${_databases++}';
      var notices = 0;
      final backend = IndexedDbBackend(
        databaseName: name,
        onNotice: heldNotice(() => notices++),
      );
      addTearDown(backend.dispose);
      expect(await backend.exists('missing'), isFalse);
      expect(backend.capabilities.storeAccess!.access, StoreAccess.free);
      expect(notices, 0);
    });

    group('the wait for a held store is bounded', () {
      const wait = Duration(seconds: 2);

      /// Starts [call] on a store an older tab holds, and expects it to give
      /// up with a [StoreHeldError] after [wait], then a second call to give up
      /// at once.
      Future<void> expectGivesUp(
        String label,
        Future<Object?> Function(IndexedDbBackend backend) call,
      ) async {
        final name = 'cellar_old_tab_bound_${_databases++}';
        final tab = await OldTabStandIn.open(name);
        addTearDown(tab.terminate);
        final backend = IndexedDbBackend(
          databaseName: name,
          heldStoreWait: wait,
        );
        addTearDown(backend.dispose);

        final started = DateTime.now();
        await expectLater(
          call(backend).boundedStep(const Duration(seconds: 20), label),
          throwsA(isA<StoreHeldError>()),
          reason: '$label gives up with StoreHeldError',
        );
        expect(
          DateTime.now().difference(started),
          greaterThanOrEqualTo(wait - const Duration(milliseconds: 100)),
          reason: '$label waits for the bound first',
        );

        final again = DateTime.now();
        await expectLater(
          call(backend).boundedStep(const Duration(seconds: 1), '$label again'),
          throwsA(isA<StoreHeldError>()),
        );
        expect(
          DateTime.now().difference(again),
          lessThan(const Duration(milliseconds: 500)),
          reason: 'a call after the bound gives up at once',
        );
        await tab.close();
      }

      test('a read', () async {
        await expectGivesUp('read', (b) => b.exists('missing'));
      });

      test('a write', () async {
        await expectGivesUp(
          'write',
          (b) => b.write('written', Uint8List.fromList([1, 2, 3])),
        );
      });

      test('a list', () async {
        await expectGivesUp('list', (b) => b.listPage('', limit: 10));
      });
    });

    test('a slow open with no older tab is never a hold', () async {
      final name = 'cellar_old_tab_slow_${_databases++}';
      final old = await OldTabStandIn.open(name);
      addTearDown(old.terminate);
      await old.close();
      final upgrade = await SlowUpgrade.start(name);
      addTearDown(upgrade.terminate);
      var notices = 0;
      final backend = IndexedDbBackend(
        databaseName: name,
        onNotice: heldNotice(() => notices++),
        heldStoreWait: const Duration(seconds: 1),
      );
      addTearDown(backend.dispose);

      final read = backend
          .exists('k')
          .then<Object?>((found) => found, onError: (Object error) => error);
      await givenTime(
        const Duration(milliseconds: 2500),
        stays: 'the open waits behind the slow upgrade',
      );
      expect(backend.capabilities.storeAccess!.access, StoreAccess.free);
      expect(notices, 0);
      final outcome = await read.boundedStep(
        const Duration(seconds: 30),
        'the open finishes after the slow upgrade',
      );
      expect(outcome, isNot(isA<StoreHeldError>()));
      expect(notices, 0);
      expect(backend.capabilities.storeAccess!.access, StoreAccess.free);
    }, timeout: t(60));

    test('two new tabs behind one older tab both report held', () async {
      final name = 'cellar_old_tab_two_new_${_databases++}';
      final old = await OldTabStandIn.open(name);
      addTearDown(old.terminate);
      final first = await BlockedNewTab.blocked(name);
      addTearDown(first.terminate);

      var notices = 0;
      final second = IndexedDbBackend(
        databaseName: name,
        onNotice: heldNotice(() => notices++),
      );
      addTearDown(second.dispose);
      final joined = IndexedDbBackend(databaseName: name);
      addTearDown(joined.dispose);
      final reads = [second.exists('k'), joined.exists('k')];

      await givenTime(
        const Duration(milliseconds: 2500),
        stays: 'the second new tab waits behind the blocked one',
      );
      expect(
        second.capabilities.storeAccess!.access,
        StoreAccess.heldByOlderBuild,
      );
      expect(
        joined.capabilities.storeAccess!.access,
        StoreAccess.heldByOlderBuild,
      );
      expect(notices, 1);

      first.terminate();
      await givenTime(
        const Duration(milliseconds: 2500),
        stays: 'the second new tab proves the hold again',
      );
      expect(
        second.capabilities.storeAccess!.access,
        StoreAccess.heldByOlderBuild,
      );
      expect(notices, 1);

      await old.close();
      expect(
        await Future.wait(reads).boundedStep(
          const Duration(seconds: 30),
          'both reads finish once the older tab lets go',
        ),
        everyElement(isFalse),
      );
      expect(second.capabilities.storeAccess!.access, StoreAccess.free);
      expect(joined.capabilities.storeAccess!.access, StoreAccess.free);
      expect(notices, 1);
    }, timeout: t(60));

    test(
      'a database without the 1.0.0 files store has no older layout',
      () async {
        final name = 'cellar_old_tab_foreign_${_databases++}';
        await _plantForeignDatabase(name);
        final backend = IndexedDbBackend(databaseName: name);
        addTearDown(backend.dispose);
        expect(await backend.exists('missing'), isFalse);
        expect(await backend.exists('missing'), isFalse);
      },
    );

    test('two backends on a held store send one open request', () async {
      final name = 'cellar_old_tab_one_request_${_databases++}';
      final tab = await OldTabStandIn.open(name);
      addTearDown(tab.terminate);
      var opens = 0;
      final restore = _countOpens(name, ({required probe}) => opens++);
      addTearDown(restore);
      final first = IndexedDbBackend(databaseName: name);
      addTearDown(first.dispose);
      final second = IndexedDbBackend(databaseName: name);
      addTearDown(second.dispose);

      final reads = [
        for (var i = 0; i < 10; i++) first.exists('missing-$i'),
        for (var i = 0; i < 10; i++) second.exists('missing-$i'),
      ];
      await givenTime(
        const Duration(milliseconds: 500),
        stays: 'the open of the held store is still pending',
      );
      expect(opens, 1, reason: 'the open of the held store is shared');

      await tab.close();
      final found = await Future.wait(reads).boundedStep(
        const Duration(seconds: 20),
        'the reads finish once the 1.0.0 tab lets go',
      );
      expect(found, everyElement(isFalse));
    });

    group('owners, the one change, and a disposed backend', () {
      test(
        'a joiner past its bound hears free once the older tab lets go',
        () async {
          final name = 'cellar_old_tab_joiner_free_${_databases++}';
          final tab = await OldTabStandIn.open(name);
          addTearDown(tab.terminate);
          final first = IndexedDbBackend(databaseName: name);
          addTearDown(first.dispose);
          final joiner = IndexedDbBackend(
            databaseName: name,
            heldStoreWait: const Duration(seconds: 2),
          );
          addTearDown(joiner.dispose);
          final heard = <StoreAccess>[];
          final sub = joiner.capabilities.storeAccess!.changes.listen(
            heard.add,
          );
          addTearDown(sub.cancel);

          final firstRead = first.exists('k');
          final joined = joiner
              .exists('k')
              .then<Object?>(
                (found) => found,
                onError: (Object error) => error,
              );
          expect(
            await joined.boundedStep(
              const Duration(seconds: 20),
              'the joiner gives up at its bound',
            ),
            isA<StoreHeldError>(),
          );
          await tab.close();
          await firstRead.boundedStep(
            const Duration(seconds: 30),
            'the first read finishes once the older tab lets go',
          );
          expect(heard, contains(StoreAccess.free));
        },
        timeout: t(60),
      );

      test(
        'a waiting call ends at dispose, while the older tab still holds',
        () async {
          final name = 'cellar_old_tab_wait_dispose_${_databases++}';
          final tab = await OldTabStandIn.open(name);
          addTearDown(tab.terminate);
          final backend = IndexedDbBackend(databaseName: name);
          final waiting = backend
              .exists('k')
              .then<Object?>(
                (found) => found,
                onError: (Object error) => error,
              );
          await givenTime(
            const Duration(milliseconds: 1500),
            stays: 'the open is held by the older tab',
          );
          await backend.dispose();
          expect(
            await waiting.boundedStep(
              const Duration(seconds: 2),
              'the waiting call ends at dispose',
            ),
            isA<StateError>(),
          );
          await tab.close();
        },
        timeout: t(60),
      );

      test(
        'dispose while pending, then the older tab closes: upgraded, let go',
        () async {
          final name = 'cellar_old_tab_disposed_pending_${_databases++}';
          final tab = await OldTabStandIn.open(name);
          addTearDown(tab.terminate);
          final backend = IndexedDbBackend(databaseName: name);
          final waiting = backend
              .exists('k')
              .then<Object?>(
                (found) => found,
                onError: (Object error) => error,
              );
          await givenTime(
            const Duration(milliseconds: 1500),
            stays: 'the open is held by the older tab',
          );
          await backend.dispose();
          await waiting.boundedStep(
            const Duration(seconds: 2),
            'the waiting call ends at dispose',
          );
          await tab.close();
          expect(
            await _storedVersion(name).boundedStep(
              const Duration(seconds: 20),
              'the database opens once the older tab lets go',
            ),
            databaseVersionOf(indexedDbSchemaVersion),
            reason: 'an upgrade of an existing database is never aborted',
          );
          await _expectLetGo(name);
        },
        timeout: t(60),
      );

      test(
        'dispose while pending with a listener left: version 2 and free heard',
        () async {
          final name = 'cellar_old_tab_listener_left_${_databases++}';
          final tab = await OldTabStandIn.open(name);
          addTearDown(tab.terminate);
          final backend = IndexedDbBackend(databaseName: name);
          final heard = <StoreAccess>[];
          final sub = backend.capabilities.storeAccess!.changes.listen(
            heard.add,
          );
          addTearDown(sub.cancel);
          final waiting = backend
              .exists('k')
              .then<Object?>(
                (found) => found,
                onError: (Object error) => error,
              );
          await givenTime(
            const Duration(milliseconds: 1500),
            stays: 'the open is held by the older tab',
          );
          await backend.dispose();
          await waiting.boundedStep(
            const Duration(seconds: 2),
            'the waiting call ends at dispose',
          );
          await tab.close();
          expect(
            await _storedVersion(name).boundedStep(
              const Duration(seconds: 20),
              'the database opens once the older tab lets go',
            ),
            greaterThan(1),
            reason: 'the listener is an owner, so the upgrade runs',
          );
          expect(heard, contains(StoreAccess.free));
        },
        timeout: t(60),
      );

      test('dispose between request and success, with no older tab, leaves no database', () async {
        final name = 'cellar_old_tab_no_block_${_databases++}';
        final backend = IndexedDbBackend(databaseName: name);
        final call = backend
            .exists('k')
            .then<Object?>((found) => found, onError: (Object error) => error);
        await backend.dispose();
        expect(
          await _storedVersion(name)
              .boundedStep(const Duration(seconds: 20), 'the database is read'),
          0,
          reason: 'the disposed request owns nothing, so the upgrade aborts',
        );
        expect(await call, isA<StateError>());
      }, timeout: t(60));

      test(
        'an app that asks again inside its free listener is answered',
        () async {
          final name = 'cellar_old_tab_ask_in_free_${_databases++}';
          final tab = await OldTabStandIn.open(name);
          addTearDown(tab.terminate);
          final first = IndexedDbBackend(databaseName: name);
          addTearDown(first.dispose);
          final second = IndexedDbBackend(databaseName: name);
          addTearDown(second.dispose);
          Future<Object?>? again;
          final sub = first.capabilities.storeAccess!.changes.listen((access) {
            if (access == StoreAccess.free && again == null) {
              again = second
                  .exists('k')
                  .then<Object?>(
                    (found) => found,
                    onError: (Object error) => error,
                  );
            }
          });
          addTearDown(sub.cancel);

          final firstRead = first.exists('k');
          await givenTime(
            const Duration(milliseconds: 1500),
            stays: 'the open is proven held',
          );
          await tab.close();
          await firstRead.boundedStep(
            const Duration(seconds: 30),
            'the first read finishes once the older tab lets go',
          );
          expect(again, isNotNull, reason: 'the listener heard free');
          expect(
            await again!.boundedStep(
              const Duration(seconds: 20),
              'the call made inside the listener finishes',
            ),
            isFalse,
          );
        },
        timeout: t(60),
      );
    });
    group('ready', _readyEnds);
    group('changes', _changesAfterCancel);
  });
}

/// The four ends of `ready()`: an open that ended, a bound, a dispose, and no
/// open at all.
void _changesAfterCancel() {
  test('a kept changes stream hears the next change after a cancel', () async {
    final name = 'cellar_old_tab_listen_again_${_databases++}';
    final tab = await OldTabStandIn.open(name);
    addTearDown(tab.terminate);
    final backend = IndexedDbBackend(databaseName: name);
    addTearDown(backend.dispose);
    final changes = backend.capabilities.storeAccess!.changes;
    await changes.listen((_) {}).cancel();
    final heard = <StoreAccess>[];
    var done = false;
    final sub = changes.listen(heard.add, onDone: () => done = true);
    addTearDown(sub.cancel);

    final read = backend.exists('k');
    await givenTime(
      const Duration(milliseconds: 1500),
      stays: 'the open is proven held',
    );
    await tab.close();
    await read.boundedStep(
      const Duration(seconds: 30),
      'the read finishes once the older tab lets go',
    );
    expect(done, isFalse, reason: 'the stream stays open for its next change');
    expect(heard, contains(StoreAccess.free));
  }, timeout: t(60));
}

void _readyEnds() {
  test(
    'ready on a fresh backend sends the open and throws over a held store',
    () async {
      final name = 'cellar_old_tab_ready_fresh_${_databases++}';
      final tab = await OldTabStandIn.open(name);
      addTearDown(tab.terminate);
      final backend = IndexedDbBackend(
        databaseName: name,
        heldStoreWait: const Duration(seconds: 2),
      );
      addTearDown(backend.dispose);
      await expectLater(
        backend.capabilities.storeAccess!.ready().boundedStep(
          const Duration(seconds: 20),
          'ready gives up at the bound',
        ),
        throwsA(isA<StoreHeldError>()),
      );
      await tab.close();
    },
    timeout: t(60),
  );

  test('ready completes at once when no open is pending', () async {
    final backend = IndexedDbBackend(
      databaseName: 'cellar_old_tab_ready_none_${_databases++}',
    );
    addTearDown(backend.dispose);
    await backend.capabilities.storeAccess!.ready().boundedStep(
      const Duration(seconds: 2),
      'ready with no open pending',
    );
  });

  test('ready completes normally when the held open ends', () async {
    final name = 'cellar_old_tab_ready_ends_${_databases++}';
    final tab = await OldTabStandIn.open(name);
    addTearDown(tab.terminate);
    final first = IndexedDbBackend(databaseName: name);
    addTearDown(first.dispose);
    final second = IndexedDbBackend(databaseName: name);
    addTearDown(second.dispose);
    final read = first.exists('k');
    final ready = second.capabilities.storeAccess!.ready();
    await givenTime(
      const Duration(milliseconds: 1500),
      stays: 'the open is held by the older tab',
    );
    await tab.close();
    await ready.boundedStep(
      const Duration(seconds: 30),
      'ready completes once the open ends',
    );
    await read.boundedStep(
      const Duration(seconds: 30),
      'the first read finishes',
    );
  }, timeout: t(60));

  test('ready fails with StoreHeldError at the bound', () async {
    final name = 'cellar_old_tab_ready_bound_${_databases++}';
    final tab = await OldTabStandIn.open(name);
    addTearDown(tab.terminate);
    final first = IndexedDbBackend(databaseName: name);
    addTearDown(first.dispose);
    final read = first.exists('k');
    final joiner = IndexedDbBackend(
      databaseName: name,
      heldStoreWait: const Duration(seconds: 2),
    );
    addTearDown(joiner.dispose);
    await expectLater(
      joiner.capabilities.storeAccess!.ready().boundedStep(
        const Duration(seconds: 20),
        'ready gives up at the bound',
      ),
      throwsA(isA<StoreHeldError>()),
    );
    await tab.close();
    await read.boundedStep(
      const Duration(seconds: 30),
      'the first read finishes',
    );
  }, timeout: t(60));

  test(
    'ready fails with the disposed error when its backend is disposed',
    () async {
      final name = 'cellar_old_tab_ready_dispose_${_databases++}';
      final tab = await OldTabStandIn.open(name);
      addTearDown(tab.terminate);
      final first = IndexedDbBackend(databaseName: name);
      addTearDown(first.dispose);
      final read = first.exists('k');
      final backend = IndexedDbBackend(databaseName: name);
      final ready = backend.capabilities.storeAccess!.ready().then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      await givenTime(
        const Duration(milliseconds: 1500),
        stays: 'the open is held by the older tab',
      );
      await backend.dispose();
      expect(
        await ready.boundedStep(
          const Duration(seconds: 2),
          'ready ends at dispose',
        ),
        isA<StateError>(),
      );
      await tab.close();
      await read.boundedStep(
        const Duration(seconds: 30),
        'the first read finishes',
      );
    },
    timeout: t(60),
  );

  group('old tab: Cellar', _registerCellarTests);

  group('old tab: a newer build has upgraded the database', () {
    test(
      'superseded is heard once, every call is refused with no open request',
      () async {
        final name = 'cellar_old_tab_newer_${_databases++}';
        final dbName = '${name}__$defaultBucketName';
        final cellar = Cellar(name: name);
        addTearDown(cellar.dispose);
        await cellar.open();
        final heard = <StoreAccess>[];
        final sub = cellar.storeAccessChanges.listen(heard.add);
        addTearDown(sub.cancel);
        await cellar.write('k', Uint8List.fromList([1, 2]));

        await upgradeToNewer(dbName);
        await givenTime(
          const Duration(milliseconds: 1500),
          stays: 'the probe of the upgraded database ends',
        );
        expect(heard, [StoreAccess.supersededByNewerBuild]);
        expect(cellar.storeAccess, StoreAccess.supersededByNewerBuild);

        var opens = 0;
        addTearDown(_countOpens(dbName, ({required probe}) => opens++));
        for (final call in <Future<Object?> Function()>[
          () => cellar.read('k'),
          () => cellar.write('k', Uint8List.fromList([3])),
          () => cellar.listPage('', limit: 10),
          () => Cellar(name: name).open(),
        ]) {
          await expectLater(
            call().boundedStep(const Duration(seconds: 5), 'a refused call'),
            throwsA(
              isA<IncompatibleStoreError>().having(
                (error) => error.found,
                'found',
                indexedDbSchemaVersion + 1,
              ),
            ),
          );
        }
        expect(opens, 0, reason: 'a refused call sends no open request');
        expect(heard, [StoreAccess.supersededByNewerBuild]);
      },
      timeout: t(60),
    );

    test('another tab deletes the database: free, and the probe does not make '
        'it again', () async {
      final name = 'cellar_old_tab_deleted_${_databases++}';
      final dbName = '${name}__$defaultBucketName';
      final cellar = Cellar(name: name);
      addTearDown(cellar.dispose);
      await cellar.open();
      final heard = <StoreAccess>[];
      final sub = cellar.storeAccessChanges.listen(heard.add);
      addTearDown(sub.cancel);
      await cellar.write('k', Uint8List.fromList([1, 2]));

      await deleteInOtherTab(dbName);
      await givenTime(
        const Duration(milliseconds: 1500),
        stays: 'the probe of the deleted database ends',
      );
      expect(await _storedVersion(dbName), 0);
      expect(cellar.storeAccess, StoreAccess.free);
      expect(heard, isEmpty);

      await cellar.write('k', Uint8List.fromList([3]));
      expect(await cellar.read('k'), orderedEquals([3]));
    }, timeout: t(60));

    test('a tab that opens late meets version 3 and is refused', () async {
      final name = 'cellar_old_tab_late_${_databases++}';
      final dbName = '${name}__$defaultBucketName';
      await upgradeToNewer(dbName);
      final late = Cellar(name: name);
      addTearDown(late.dispose);
      await expectLater(
        late.open().boundedStep(
          const Duration(seconds: 20),
          'the late tab is refused',
        ),
        throwsA(
          isA<IncompatibleStoreError>().having(
            (e) => e.found,
            'found',
            indexedDbSchemaVersion + 1,
          ),
        ),
      );
      expect(late.storeAccess, StoreAccess.supersededByNewerBuild);
    }, timeout: t(60));

    test('a disposed cellar sends no probe', () async {
      final name = 'cellar_old_tab_disposed_newer_${_databases++}';
      final dbName = '${name}__$defaultBucketName';
      final cellar = Cellar(name: name);
      await cellar.open();
      await cellar.dispose();
      var opens = 0;
      addTearDown(_countOpens(dbName, ({required probe}) => opens++));
      await upgradeToNewer(dbName);
      await givenTime(
        const Duration(milliseconds: 1500),
        stays: 'a probe of the disposed cellar would have ended',
      );
      expect(opens, 0);
    }, timeout: t(60));

    test('two cellars on one name: one probe, and each hears it once', () async {
      final name = 'cellar_old_tab_two_probe_${_databases++}';
      final dbName = '${name}__$defaultBucketName';
      final first = Cellar(name: name);
      final second = Cellar(name: name);
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      await first.open();
      await second.open();
      final heardFirst = <StoreAccess>[];
      final heardSecond = <StoreAccess>[];
      addTearDown(first.storeAccessChanges.listen(heardFirst.add).cancel);
      addTearDown(second.storeAccessChanges.listen(heardSecond.add).cancel);
      // A cellar's own background work may ask for the store as well: only the
      // opens without a version are probes.
      var probes = 0;
      addTearDown(
        _countOpens(dbName, ({required probe}) {
          if (probe) probes++;
        }),
      );

      await upgradeToNewer(dbName);
      await givenTime(
        const Duration(milliseconds: 1500),
        stays: 'the probes end',
      );
      // The probe of the closed connections is one for the name. A cellar's own
      // work that opens before its answer is told by the browser that the
      // database is newer, and asks which version it is: one more, shared by
      // the name as every open is.
      expect(
        probes,
        inInclusiveRange(1, 2),
        reason: 'one probe for the name, and at most one open that met it',
      );
      expect(heardFirst, [StoreAccess.supersededByNewerBuild]);
      expect(heardSecond, [StoreAccess.supersededByNewerBuild]);
    }, timeout: t(60));

    test('superseded beats held in the worst of two', () {
      expect(
        worseAccess(
          StoreAccess.heldByOlderBuild,
          StoreAccess.supersededByNewerBuild,
        ),
        StoreAccess.supersededByNewerBuild,
      );
      expect(
        worseAccess(
          StoreAccess.supersededByNewerBuild,
          StoreAccess.heldByOlderBuild,
        ),
        StoreAccess.supersededByNewerBuild,
      );
    });
  });
}

/// The `Cellar` tests of an older tab: the open a held store ends, the notices
/// it sends, the listener that opens again, dispose, two buckets and the
/// encrypted open.
void _registerCellarTests() {
  Cellar heldCellar(String name) =>
      Cellar(name: name, heldStoreWait: const Duration(seconds: 2));

  test(
    'open over a held store gives up with StoreHeldError at its bound',
    () async {
      final name = 'cellar_old_tab_cellar_give_up_${_databases++}';
      final tab = await OldTabStandIn.open('${name}__$defaultBucketName');
      addTearDown(tab.terminate);
      final cellar = heldCellar(name);
      addTearDown(cellar.dispose);
      await expectLater(
        cellar.open().boundedStep(
          const Duration(seconds: 20),
          'open gives up at its bound',
        ),
        throwsA(isA<StoreHeldError>()),
      );
      await tab.close();
    },
    timeout: t(60),
  );

  test('after a give-up, held then free is sent once each, and open works and '
      'reads what the older tab had stored', () async {
    final name = 'cellar_old_tab_cellar_changes_${_databases++}';
    await loadStoreFixture('${name}__$defaultBucketName', defaultStackStore);
    final tab = await OldTabStandIn.open('${name}__$defaultBucketName');
    addTearDown(tab.terminate);
    final cellar = heldCellar(name);
    addTearDown(cellar.dispose);
    final heard = <StoreAccess>[];
    final sub = cellar.storeAccessChanges.listen(heard.add);
    addTearDown(sub.cancel);
    await expectLater(
      cellar.open().boundedStep(
        const Duration(seconds: 20),
        'open gives up at its bound',
      ),
      throwsA(isA<StoreHeldError>()),
    );
    final freed = cellar.storeAccessChanges.firstWhere(
      (access) => access == StoreAccess.free,
    );
    await tab.close();
    await freed.boundedStep(
      const Duration(seconds: 20),
      'the free notice arrives once the older tab lets go',
    );
    await cellar.open();
    final one = defaultStackStore.aNestedOne;
    final bytes = await cellar.read(one.key);
    expect(bytes, hasLength(one.size));
    expect(sha256Hex(bytes), one.sha256);
    await cellar.write('k', Uint8List.fromList([1, 2]));
    expect(await cellar.read('k'), orderedEquals([1, 2]));
    expect(heard, [StoreAccess.heldByOlderBuild, StoreAccess.free]);
  }, timeout: t(60));

  test('open called from the listener at free succeeds', () async {
    final name = 'cellar_old_tab_cellar_reopen_${_databases++}';
    final tab = await OldTabStandIn.open('${name}__$defaultBucketName');
    addTearDown(tab.terminate);
    final cellar = heldCellar(name);
    addTearDown(cellar.dispose);
    final reopened = Completer<void>();
    final sub = cellar.storeAccessChanges.listen((access) {
      if (access == StoreAccess.free && !reopened.isCompleted) {
        unawaited(
          cellar.open().then(
            reopened.complete,
            onError: reopened.completeError,
          ),
        );
      }
    });
    addTearDown(sub.cancel);
    await expectLater(
      cellar.open().boundedStep(
        const Duration(seconds: 20),
        'open gives up at its bound',
      ),
      throwsA(isA<StoreHeldError>()),
    );
    await tab.close();
    await reopened.future.boundedStep(
      const Duration(seconds: 20),
      'the open from the listener ends',
    );
    expect(cellar.isOpen, isTrue);
  }, timeout: t(60));

  test(
    'dispose while held is prompt, and nothing holds the database',
    () async {
      final name = 'cellar_old_tab_cellar_dispose_${_databases++}';
      final dbName = '${name}__$defaultBucketName';
      final tab = await OldTabStandIn.open(dbName);
      addTearDown(tab.terminate);
      final cellar = Cellar(
        name: name,
        heldStoreWait: const Duration(minutes: 1),
      );
      final opening = cellar.open().then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      await givenTime(
        const Duration(milliseconds: 1500),
        stays: 'the open is held by the older tab',
      );
      await cellar.dispose().boundedStep(
        const Duration(seconds: 2),
        'dispose returns while held',
      );
      expect(
        await opening.boundedStep(
          const Duration(seconds: 2),
          'the open ends at dispose',
        ),
        isNotNull,
      );
      await tab.close();
      expect(
        await _storedVersion(dbName),
        databaseVersionOf(indexedDbSchemaVersion),
      );
      await _expectLetGo(dbName);
    },
    timeout: t(60),
  );

  test(
    'two buckets, one held: open gives up and storeAccess reports held',
    () async {
      final name = 'cellar_old_tab_cellar_two_${_databases++}';
      final tab = await OldTabStandIn.open('${name}__a');
      addTearDown(tab.terminate);
      final cellar = Cellar(
        name: name,
        buckets: {'a': const BucketConfig(), 'b': const BucketConfig()},
        defaultBucket: 'a',
        heldStoreWait: const Duration(seconds: 2),
      );
      addTearDown(cellar.dispose);
      await expectLater(
        cellar.open().boundedStep(
          const Duration(seconds: 20),
          'open gives up at its bound',
        ),
        throwsA(isA<StoreHeldError>()),
      );
      expect(cellar.storeAccess, StoreAccess.heldByOlderBuild);
      await tab.close();
    },
    timeout: t(60),
  );

  test('encrypted open over a held store: one StoreHeldError, nothing in the zone', () async {
    final name = 'cellar_old_tab_cellar_encrypted_${_databases++}';
    final tab = await OldTabStandIn.open('${name}__$defaultBucketName');
    addTearDown(tab.terminate);
    final cellar = Cellar(
      name: name,
      encryption: CellarEncryption(
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('k'),
      ),
      heldStoreWait: const Duration(seconds: 2),
    );
    addTearDown(cellar.dispose);
    final zoneErrors = <Object>[];
    await runZonedGuarded(
      () => expectLater(
        cellar.open().boundedStep(
          const Duration(seconds: 20),
          'open gives up at its bound',
        ),
        throwsA(isA<StoreHeldError>()),
      ),
      (error, stack) => zoneErrors.add(error),
    );
    await tab.close();
    await givenTime(
      const Duration(milliseconds: 500),
      stays:
          'a late error of the encrypted opening reaches the zone if it leaks',
    );
    expect(zoneErrors, isEmpty);
  }, timeout: t(60));
}

/// Expects a delete of [name] to finish: a connection that is closing may block
/// it for a moment, one that never closes blocks it for good.
Future<void> _expectLetGo(String name) async {
  final request = web.window.indexedDB.deleteDatabase(name);
  final done = Completer<void>();
  request.onsuccess = ((web.Event _) {
    if (!done.isCompleted) done.complete();
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) {
      done.completeError(StateError('the delete of $name failed'));
    }
  }).toJS;
  await done.future.boundedStep(
    const Duration(seconds: 20),
    'the delete of the database finishes',
  );
}

/// The version of [name] as an open without a version reads it: 0 when the
/// database does not exist. Opens nothing that could upgrade it.
Future<int> _storedVersion(String name) async {
  final done = Completer<int>();
  final request = web.window.indexedDB.open(name);
  request.onupgradeneeded = ((web.IDBVersionChangeEvent event) {
    if (event.oldVersion == 0) request.transaction?.abort();
  }).toJS;
  request.onsuccess = ((web.Event _) {
    final db = request.result as web.IDBDatabase;
    final version = db.version;
    db.close();
    if (!done.isCompleted) done.complete(version);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) done.complete(0);
  }).toJS;
  return done.future;
}
