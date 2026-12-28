import 'dart:async';
import 'dart:js_interop';
import 'dart:math';

import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_ranges.dart';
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

  /// On a page with no Web Locks: the generations a change of this page
  /// un-named while the page still read them, each with its key. The release of
  /// the last hold removes the parts.
  ///
  /// It and [_leases] are asked by generation, which is right while every
  /// record this build writes has the lease of its generation: a read holds
  /// the lease.
  final Map<String, String> _owed = {};

  /// Whether this page reads [generation] now; its removal is owed then.
  bool _oweIfHeld(String key, String generation) {
    final entry = _leases[generation];
    if (entry == null || entry.count == 0) return false;
    _owed[generation] = key;
    return true;
  }

  /// On a page with no Web Locks: removes the parts of [generation] of [key]
  /// inside [tx], the transaction that removes the record which named it. That
  /// transaction is the proof that no record names it, and a named generation
  /// is whole and its token never used again, so no writer fills it. Nothing is
  /// left to do when the page ends after the commit. A generation this page
  /// reads is owed to that read's release, and one with a kept row stays.
  ///
  /// A damaged row may not tell its [generation]: then nothing is removed.
  void removeUnnamedIn(WriteTx tx, String key, String? generation) {
    if (generation == null) return;
    if (_oweIfHeld(key, generation)) return;
    tx.read(
      tx
          .store(indexedDbReservedStore)
          .get('$indexedDbKeptPrefix$generation'.toJS),
      (kept) {
        if (kept == null) _deleteIn(tx, key, generation);
      },
    );
  }

  /// [removeUnnamedIn] for every record whose key begins with [prefix], read
  /// inside [tx] before the caller deletes them. A record of a shape this build
  /// cannot read is passed by, so it never fails the change. With
  /// [reservedCleared] the change removes the kept rows as well, and none is
  /// honoured.
  ///
  /// The parts lie in key order, so each run of parts that all go is one
  /// request: a request for each object makes the clear of a large store ten
  /// times as long.
  void removeAllUnnamedIn(
    WriteTx tx,
    String prefix, {
    bool reservedCleared = false,
  }) {
    final objects = tx.store(indexedDbObjectsStore);
    final range = prefix.isEmpty ? null : keysUnder(prefix);
    late final List<JSString> keys;
    final kept = <String>{};
    final gone = <String, String>{};
    tx.read(objects.getAllKeys(range), (names) {
      keys = (names! as JSArray<JSString>).toDart;
    });
    if (!reservedCleared) {
      tx.read(
        tx
            .store(indexedDbReservedStore)
            .getAllKeys(keysUnder(indexedDbKeptPrefix)),
        (names) {
          for (final name in (names! as JSArray<JSString>).toDart) {
            kept.add(name.toDart.substring(indexedDbKeptPrefix.length));
          }
        },
      );
    }
    tx.read(objects.getAll(range), (rows) {
      final values = (rows! as JSArray<JSAny?>).toDart;
      for (var i = 0; i < keys.length; i++) {
        final generation = indexedDbObjectRecordGeneration(
          values[i]?.dartify(),
        );
        if (generation == null || kept.contains(generation)) continue;
        final key = keys[i].toDart;
        if (!_oweIfHeld(key, generation)) gone[key] = generation;
      }
    });
    tx.read(tx.store(indexedDbPartsStore).getAllKeys(partsUnder(prefix)), (
      rows,
    ) {
      JSArray<JSAny?>? first;
      JSArray<JSAny?>? last;
      void endRun() {
        if (first != null) tx.deletePartRun(first!, last!);
        first = null;
      }

      for (final row in (rows! as JSArray<JSArray<JSAny?>>).toDart) {
        final key = (row[0]! as JSString).toDart;
        if (gone[key] == (row[1]! as JSString).toDart) {
          first ??= row;
          last = row;
        } else {
          endRun();
        }
      }
      endRun();
    });
  }

  static void _deleteIn(WriteTx tx, String key, String generation) =>
      tx.deleteGeneration(key, generation, generationRange(key, generation));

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
              tx
                  .store(indexedDbReservedStore)
                  .get('$indexedDbKeptPrefix$generation'.toJS),
              (kept) {
                if (kept == null) _deleteIn(tx, key, generation);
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
    final owedKey = _owed.remove(handle.lease);
    if (owedKey != null) await sweep(owedKey, handle.lease);
  }

  /// Deletes the parts of [generation] of [key] when no reader or writer holds
  /// that generation's exclusive lock and no record names it. A generation
  /// token is new for every write and never reused, and its writer holds the
  /// lock from before its first part until after its record commits; a sweep
  /// that holds the lock therefore sees either no writer or a committed
  /// record, and the recheck under the lock sees that commit. With no Web
  /// Locks the caller passes only a generation that a record named and its own
  /// committed change un-named: it is rechecked and deleted, or owed to the
  /// release of the last hold of this page. Another tab's reader is not seen,
  /// and the notice already told that tabs are not coordinated.
  Future<void> sweep(String key, String generation) async {
    if (_connection.isDisposed) return;
    final locks = globalLockManager();
    if (locks == null) {
      if (_oweIfHeld(key, generation)) return;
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
      if (_connection.isDisposed) return;
      await _deletePartsIfDead(key, generation);
    } finally {
      await release();
    }
  }

  /// Frees the parts of the row that a committed change of [key] replaced or
  /// removed. A damaged row may not tell its [generation]: every generation
  /// that no row names is swept then.
  Future<void> sweepReplaced(String key, String? generation) =>
      generation == null ? sweepGenerations() : sweep(key, generation);

  /// What `IndexedDbStore.sweepGenerations` does.
  Future<void> sweepGenerations() async {
    if (_connection.isDisposed) return;
    final locks = globalLockManager();
    if (locks == null) return;
    final orphans = await _transactions.read('', () async {
      final db = await _connection.open('');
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
