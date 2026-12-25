import 'dart:async';
import 'dart:js_interop';
import 'dart:math';

import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_record.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_requests.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_transactions.dart';
import 'package:cellar/src/backends/indexed_db/store/object_rows.dart';
import 'package:cellar/src/backends/indexed_db/store/part_body.dart';
import 'package:web/web.dart' as web;

/// Sixteen random lower-case hex characters: the token of a new generation.
String newIncarnation() => [
  for (var i = 0; i < 8; i++)
    _incarnationRandom.nextInt(256).toRadixString(16).padLeft(2, '0'),
].join();

final Random _incarnationRandom = Random.secure();

/// The fixed size of one stored part: 4 MiB. Measured on the web bench:
/// 16 MiB wrote small objects three times slower in the first prototype, and
/// 4 MiB is the default the design was proven at.
const int bodyPartSize = 4 * 1024 * 1024;

/// One generation's shared Web Lock, counted across the handles and reads of
/// this backend object that hold it.
final class _Lease {
  _Lease(this.lease);

  final String lease;
  int count = 0;
  final Completer<void> ready = Completer<void>();
  Future<void> Function()? release;

  /// What a take that waits for this lease is woken by, when the count falls
  /// to zero.
  final List<void Function()> onIdle = [];
}

/// One hold of a lease, given back once.
final class LeaseHandle {
  /// A hold of [lease].
  LeaseHandle(this.lease);

  /// The lease held.
  final String lease;

  /// Whether it was given back.
  bool released = false;
}

/// The parts of a body and who holds them: a generation is read, written and
/// removed only under its lock.
final class GenerationLeases {
  /// Made once by the backend, after the parts it works with.
  GenerationLeases({
    required this._connection,
    required this._rows,
    required this._transactions,
  });
  final IdbConnection _connection;
  final ObjectRows _rows;
  final IdbTransactions _transactions;

  final Map<String, _Lease> _leases = {};

  /// The keys of the parts of [generation] of [key].
  static web.IDBKeyRange generationRange(String key, String generation) =>
      web.IDBKeyRange.bound(
        <JSAny>[key.toJS, generation.toJS].toJS,
        <JSAny>[key.toJS, generation.toJS, <JSAny>[].toJS].toJS,
      );

  /// Puts the part [index] of the generation [token] of [key], in a transaction
  /// of its own.
  Future<void> putPart(String key, String token, int index, PartBody part) =>
      _transactions.write([indexedDbPartsStore], key, (tx) {
        tx.put(
          indexedDbPartsStore,
          part.value,
          <JSAny>[key.toJS, token.toJS, index.toJS].toJS,
        );
      }, counts: false);

  /// Removes the part [index] of the generation [token] of [key].
  Future<void> deletePart(String key, String token, int index) =>
      _transactions.write([indexedDbPartsStore], key, (tx) {
        tx.delete(
          indexedDbPartsStore,
          <JSAny>[key.toJS, token.toJS, index.toJS].toJS,
        );
      }, counts: false);

  /// Deletes the parts of [generation] of [key] when no object record names
  /// it. The record is read and the parts deleted in one read-write
  /// transaction, so a commit cannot land between the two. A sweep that cannot
  /// delete now leaves the generation for the next.
  Future<void> _deletePartsIfDead(String key, String generation) async {
    try {
      await _transactions.write(
        [indexedDbObjectsStore, indexedDbPartsStore, indexedDbReservedStore],
        key,
        (tx) {
          tx.read(tx.store(indexedDbObjectsStore).get(key.toJS), (raw) {
            if (raw != null) {
              final record = _rows.parse(key, raw);
              if (record.generation == generation) return;
            }
            tx.read(
              tx.store(indexedDbReservedStore).get(
                '$indexedDbKeptPrefix$generation'.toJS,
              ),
              (kept) {
                if (kept != null) return;
                tx.deleteGeneration(
                  key,
                  generation,
                  generationRange(key, generation),
                );
              },
            );
          });
        },
        counts: false,
      );
    } catch (_) {
      // A sweep that cannot delete now leaves the generation for the next.
    }
  }

  /// Holds the generation [token] for the write that fills it; the answer lets
  /// it go. Null where the page has no Web Locks.
  Future<Future<void> Function()?> holdWriter(String token) async {
    final locks = globalLockManager();
    if (locks == null) return null;
    return holdLock(locks, generationLockName(_connection.databaseName, token));
  }

  /// Takes a shared hold of the lease [lease]; holds of one instance share one
  /// lock.
  Future<LeaseHandle> acquire(String lease) async {
    var entry = _leases[lease];
    if (entry == null) {
      entry = _Lease(lease);
      _leases[lease] = entry;
      final locks = globalLockManager();
      if (locks == null) {
        entry.ready.complete();
      } else {
        final acquired = entry;
        unawaited(
          holdLock(
            locks,
            generationLockName(_connection.databaseName, lease),
            shared: true,
          ).then(
            (release) {
              acquired.release = release;
              if (!acquired.ready.isCompleted) acquired.ready.complete();
            },
            onError: (Object error, StackTrace stack) {
              if (!acquired.ready.isCompleted) {
                acquired.ready.completeError(error, stack);
              }
            },
          ),
        );
      }
    }
    try {
      await entry.ready.future;
    } catch (error, stack) {
      if (identical(_leases[lease], entry) && entry.count == 0) {
        _leases.remove(lease);
      }
      Error.throwWithStackTrace(error, stack);
    }
    entry.count++;
    return LeaseHandle(lease);
  }

  /// Gives [handle] back; the last one lets the lock go.
  Future<void> release(LeaseHandle handle) async {
    if (handle.released) return;
    handle.released = true;
    final entry = _leases[handle.lease];
    if (entry == null) return;
    entry.count--;
    if (entry.count > 0) return;
    if (identical(_leases[handle.lease], entry)) _leases.remove(handle.lease);
    for (final wake in List.of(entry.onIdle)) {
      wake();
    }
    await entry.release?.call();
  }

  /// Deletes the parts of [generation] of [key] when no reader or writer holds
  /// that generation's exclusive lock and no record names it. A generation
  /// token is new for every write and never reused, and its writer holds the
  /// lock from before its first part until after its record commits; a sweep
  /// that holds the lock therefore sees either no writer or a committed
  /// record, and the recheck under the lock sees that commit. With no Web
  /// Locks, a generation this instance holds no lease on is rechecked and
  /// deleted; across instances nothing is proven and the notice already told
  /// that tabs are not coordinated.
  Future<void> sweep(String key, String generation) async {
    if (_connection.isDisposed) return;
    final locks = globalLockManager();
    if (locks == null) {
      final entry = _leases[generation];
      if (entry != null && entry.count > 0) return;
      await _deletePartsIfDead(key, generation);
      return;
    }
    final release = await holdLock(
      locks,
      generationLockName(_connection.databaseName, generation),
      ifAvailable: true,
    );
    if (release == null) return;
    try {
      await _deletePartsIfDead(key, generation);
    } finally {
      await release();
    }
  }

  /// What `IndexedDbStore.sweepGenerations` does.
  Future<void> sweepGenerations() async {
    if (_connection.isDisposed) return;
    final locks = globalLockManager();
    if (locks == null) return;
    final orphans = await _transactions.read('', () async {
      final db = await _connection.toRead('');
      final tx = transactionOn(
        db,
        [indexedDbObjectsStore.toJS, indexedDbPartsStore.toJS].toJS,
        'readonly',
      );
      final objects = tx.objectStore(indexedDbObjectsStore);
      final parts = tx.objectStore(indexedDbPartsStore);
      final recKeysReq = objects.getAllKeys();
      final recValsReq = objects.getAll();
      final partKeysReq = parts.getAllKeys();
      final recKeys = (await readRequest(recKeysReq, ''))! as JSArray<JSAny?>;
      final recVals = (await readRequest(recValsReq, ''))! as JSArray<JSAny?>;
      final partKeys = (await readRequest(partKeysReq, ''))! as JSArray<JSAny?>;
      final live = <String, String>{};
      final rk = recKeys.toDart;
      final rv = recVals.toDart;
      for (var i = 0; i < rk.length; i++) {
        final key = (rk[i]! as JSString).toDart;
        if (key.isEmpty) continue;
        final value = rv[i];
        if (value == null) continue;
        final gen = indexedDbObjectRecordGeneration(value.dartify());
        if (gen != null) live[key] = gen;
      }
      final seen = <String>{};
      final found = <({String key, String generation})>[];
      for (final pk in partKeys.toDart) {
        final cells = (pk!.dartify()! as List).cast<Object?>();
        final key = cells[0]! as String;
        final generation = cells[1]! as String;
        if (live[key] == generation) continue;
        if (seen.add('$key\u0000$generation')) {
          found.add((key: key, generation: generation));
        }
      }
      return found;
    });
    for (final orphan in orphans) {
      if (_connection.isDisposed) return;
      await sweep(orphan.key, orphan.generation);
    }
  }

  /// The take of [lease] when the page has no lock manager: the page's own
  /// counts decide. A take that waits is woken by the last release, or ends
  /// after [keyLockWait] with the lease still held.
  Future<Future<void> Function()?> takeInPage(
    String lease, {
    required bool wait,
  }) async {
    final entry = _leases[lease];
    if (entry == null || entry.count == 0) return () async {};
    if (!wait) return null;
    final woken = Completer<void>();
    void wake() {
      if (!woken.isCompleted) woken.complete();
    }

    entry.onIdle.add(wake);
    final timer = Timer(keyLockWait, wake);
    try {
      await debugInPageWait?.call(lease);
      await woken.future;
    } finally {
      timer.cancel();
      entry.onIdle.remove(wake);
    }
    final after = _leases[lease];
    return after == null || after.count == 0 ? () async {} : null;
  }
}
