import 'dart:async';
import 'dart:js_interop';

import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_format.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_ladder.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_ranges.dart';
import 'package:cellar/src/backends/indexed_db/store/generation_leases.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_requests.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_transactions.dart';
import 'package:cellar/src/backends/indexed_db/store/object_records.dart';
import 'package:cellar/src/backends/indexed_db/store/object_rows.dart';
import 'package:web/web.dart' as web;
import 'package:cellar/src/backends/indexed_db/store/older_objects.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/foundation/rev.dart';
import 'package:cellar/src/rules/key_validation.dart';
import 'package:cellar/src/rules/reserved_metadata.dart'
    show withoutCellarNames;
import 'package:meta/meta.dart';

/// Test hook: awaited by a delete before its lookup, once it holds the key's
/// queue. Null outside tests.
@visibleForTesting
Future<void> Function(String key)? debugBeforeDeleteLookup;

/// Test hook: awaited by a delete after its lookup and before its transaction.
/// Null outside tests.
@visibleForTesting
Future<void> Function(String key)? debugAfterDeleteLookup;

/// Deletes objects and changes what is kept beside a body.
final class ObjectChanges {
  /// Made once by the backend, after the parts it works with.
  ObjectChanges({
    required this._connection,
    required this._leases,
    required this._older,
    required this._records,
    required this._rows,
    required this._transactions,
  });
  final IdbConnection _connection;
  final GenerationLeases _leases;
  final OlderObjects _older;
  final ObjectRecords _records;
  final ObjectRows _rows;
  final IdbTransactions _transactions;

  /// What `IndexedDbStore.delete` does.
  Future<void> delete(String key, {String? ifMatch}) async {
    _connection.checkNotDisposed();
    await _older.ensure(key);
    await _records.queue.run(key, () async {
      final rung = _older.engine;
      await debugBeforeDeleteLookup?.call(key);
      final found = await _records.find(key);
      final opened = found.current?.size ?? found.old?.size ?? 0;
      _records.reports.changing(key, before: opened);
      await debugAfterDeleteLookup?.call(key);
      var seen = opened;
      var deleted = false;
      var overOld = false;
      StandingRow? removed;
      final bare = globalLockManager() == null;
      try {
        await _transactions.write(
          [
            indexedDbObjectsStore,
            if (bare) ...[indexedDbPartsStore, indexedDbReservedStore],
            if (rung != null) ...rung.spaces,
          ],
          key,
          (tx) {
            final objects = tx.store(indexedDbObjectsStore);
            tx.read(objects.get(key.toJS), (raw) {
              if (raw != null) {
                final now = _rows.standing(key, raw);
                seen = now.size;
                _rows.checkCondition(
                  key,
                  now,
                  ifAbsent: false,
                  ifMatch: ifMatch,
                );
                removed = now;
                deleted = true;
                tx.delete(indexedDbObjectsStore, key.toJS);
                if (bare) _leases.removeUnnamedIn(tx, key, now.generation);
                if (rung != null) rung.reapIn(tx, key);
                return;
              }
              void absent() {
                seen = 0;
                if (ifMatch != null) {
                  tx.fail(PreconditionFailedError(key, expected: ifMatch));
                  return;
                }
                if (rung != null) rung.reapIn(tx, key);
              }

              if (rung == null) {
                absent();
                return;
              }
              rung.recordIn(tx, key, (info) {
                if (info == null) {
                  absent();
                  return;
                }
                seen = info.size;
                info.checkCondition(ifAbsent: false, ifMatch: ifMatch);
                deleted = true;
                rung.removeIn(tx, key);
                overOld = true;
              });
            });
          },
          counts: !isStateKey(key),
        );
        _records.reports.changed(key, before: seen, after: deleted ? 0 : seen);
      } catch (error, stack) {
        _records.reports.changed(key, before: seen, after: seen);
        Error.throwWithStackTrace(error, stack);
      }
      if (overOld) await _older.reapAfterChange(key);
      final gone = removed;
      if (gone != null && !bare) {
        await _leases.sweepReplaced(key, gone.generation);
      }
    });
  }

  /// What `IndexedDbStore.deletePrefix` does.
  Future<void> deletePrefix(String prefix) async {
    _connection.checkNotDisposed();
    final bare = globalLockManager() == null;
    _records.reports.unknown(prefix);
    try {
      await _older.ensure(prefix);
      final rung = _older.engine;
      await _transactions.write(
        [
          indexedDbObjectsStore,
          if (bare) ...[indexedDbPartsStore, indexedDbReservedStore],
          if (rung != null) ...rung.spaces,
        ],
        prefix,
        (tx) {
          if (bare) _leases.removeAllUnnamedIn(tx, prefix);
          tx.deletePrefix(indexedDbObjectsStore, prefix, keysUnder(prefix));
          rung?.removeUnderIn(tx, prefix);
        },
      );
      _older.reapAfterPrefix(prefix);
    } finally {
      _records.reports.unknown(prefix);
    }
    if (!bare) await _leases.sweepGenerations();
  }

  /// What `IndexedDbStore.clearStore` does.
  Future<void> clearStore() async {
    _connection.checkNotDisposed();
    final leave = await _connection.mayChange('');
    final bare = globalLockManager() == null;
    _records.reports.unknown('');
    _connection.born = indexedDbFormatVersion;
    _connection.markCarried = Carried.none;
    try {
      final oldSpaces = [
        for (final reader in indexedDbReaders) ...reader.spaces,
      ];
      await _transactions.unlessSuperseded(
        () => commit<void>(
          leave,
          [
            ...[
              indexedDbObjectsStore,
              indexedDbPartsStore,
              indexedDbReservedStore,
            ],
            ...oldSpaces,
          ],
          '',
          (tx) {
            if (bare) _leases.removeAllUnnamedIn(tx, '', reservedCleared: true);
            tx.clear(indexedDbObjectsStore);
            // The commit counter is kept and counts this clear, so no instance
            // reads an older count again. Every other reserved row goes.
            tx.read(
              tx.store(indexedDbReservedStore).get(indexedDbCommitsKey.toJS),
              (current) {
                final count = IdbTransactions.commitsOf(current);
                tx.read(
                  tx.store(indexedDbReservedStore).get(indexedDbFormatKey.toJS),
                  (row) {
                    // The tombstones of removals the browser has not finished
                    // stay with the counter and the mark: a removal is still due.
                    final tombstones = web.IDBKeyRange.bound(
                      '$indexedDbVolumesKind$indexedDbTombstonePrefix'.toJS,
                      '$indexedDbVolumesKind$indexedDbTombstonePrefix\uffff'
                          .toJS,
                    );
                    final reserved = tx.store(indexedDbReservedStore);
                    tx.read(reserved.getAllKeys(tombstones), (keys) {
                      tx.read(reserved.getAll(tombstones), (values) {
                        tx.clear(indexedDbReservedStore);
                        final kept = (keys! as JSArray<JSAny?>).toDart;
                        final rows = (values! as JSArray<JSAny?>).toDart;
                        for (var i = 0; i < kept.length; i++) {
                          tx.put(indexedDbReservedStore, rows[i], kept[i]!);
                        }
                        tx.put(
                          indexedDbReservedStore,
                          (count + 1).toJS,
                          indexedDbCommitsKey.toJS,
                        );
                        tx.put(
                          indexedDbReservedStore,
                          _connection.formatMarkOver(row),
                          indexedDbFormatKey.toJS,
                        );
                      });
                    });
                  },
                );
              },
            );
            for (final space in oldSpaces) {
              tx.clear(space);
            }
          },
          durability: _transactions.durability,
          failed: _transactions.writeFailed,
        ),
      );
    } finally {
      _records.reports.unknown('');
    }
    _transactions.own++;
    _connection.formatMarked = true;
    _connection.born = indexedDbFormatVersion;
    _connection.markCarried = Carried.none;
    _older.engine = null;
    _older.olderInit = null;
    if (!bare) await _leases.sweepGenerations();
  }

  /// What `IndexedDbStore.replaceMetadata` does.
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    _connection.checkNotDisposed();
    await _older.ensure(key);
    final rung = _older.engine;
    final pre = await _records.find(key);
    if (rung != null && pre.current == null && pre.old != null) {
      await _records.makeCurrent(key, rung);
    }
    await _records.queue.run(key, () async {
      final found = await _records.find(key);
      var current = found.current?.whole;
      if (current == null && found.old != null && rung != null) {
        await _records.makeCurrent(key, rung);
        current = await _records.read(key);
      }
      if (current == null) {
        if (ifMatch != null) {
          throw PreconditionFailedError(key, expected: ifMatch, actual: null);
        }
        throw ObjectNotFoundError(key);
      }
      if (ifMatch != null && current.etag != ifMatch) {
        throw PreconditionFailedError(
          key,
          expected: ifMatch,
          actual: current.etag,
        );
      }
      final before = current.size;
      _records.reports.changing(key, before: before);
      var seen = before;
      try {
        await _transactions.write([indexedDbObjectsStore], key, (tx) {
          final objects = tx.store(indexedDbObjectsStore);
          tx.read(objects.get(key.toJS), (raw) {
            final standing = raw == null ? null : _rows.standing(key, raw);
            if (ifMatch != null) {
              _rows.checkCondition(
                key,
                standing,
                ifAbsent: false,
                ifMatch: ifMatch,
              );
            }
            final now = standing?.whole;
            if (now == null) {
              tx.fail(ObjectNotFoundError(key));
              return;
            }
            seen = now.size;
            tx.put(
              indexedDbObjectsStore,
              _rows.build(
                size: now.size,
                rev: newRev(),
                contentType: contentType,
                metadata: metadata,
                writtenAt: now.writtenAt,
                agedFrom: now.agedFrom,
                generation: now.generation,
                lease: now.lease,
                partCount: now.partCount,
                crc32: now.crc32,
                carried: now.carried,
              ),
              key.toJS,
            );
          });
        }, counts: !isStateKey(key));
        _records.reports.changed(key, before: seen, after: seen);
      } catch (error, stack) {
        _records.reports.changed(key, before: seen, after: seen);
        Error.throwWithStackTrace(error, stack);
      }
    });
  }

  /// What `IndexedDbStore.stamp` does.
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) async {
    _connection.checkNotDisposed();
    await _older.ensure(key);
    final rung = _older.engine;
    final pre = await _records.find(key);
    if (rung != null && pre.current == null && pre.old != null) {
      await _records.makeCurrent(key, rung);
    }
    await _transactions.write([indexedDbObjectsStore], key, (tx) {
      final objects = tx.store(indexedDbObjectsStore);
      tx.read(objects.get(key.toJS), (raw) {
        if (raw == null) {
          tx.fail(PreconditionFailedError(key, expected: ifMatch));
          return;
        }
        final now = _rows.parse(key, raw);
        if (now.etag != ifMatch) {
          tx.fail(
            PreconditionFailedError(key, expected: ifMatch, actual: now.etag),
          );
          return;
        }
        tx.put(
          indexedDbObjectsStore,
          _rows.recordOfParsed(now, agedFrom: agedFrom, rev: _rows.revOf(now)),
          key.toJS,
        );
      });
    }, counts: false);
  }

  /// What `IndexedDbStore.stampCellarNames` does.
  Future<void> stampCellarNames(
    String key,
    Map<String, String> Function(Map<String, String> metadata) rewrite, {
    required String? ifMatch,
    required bool durable,
  }) => thrownByRewrite(() async {
    _connection.checkNotDisposed();
    await _older.ensure(key);
    final rung = _older.engine;
    final pre = await _records.find(key);
    if (rung != null && pre.current == null && pre.old != null) {
      await _records.makeCurrent(key, rung);
    }
    await _transactions.write(
      [indexedDbObjectsStore],
      key,
      (tx) {
        final objects = tx.store(indexedDbObjectsStore);
        tx.read(objects.get(key.toJS), (raw) {
          final standing = raw == null ? null : _rows.standing(key, raw);
          _rows.checkCondition(
            key,
            standing,
            ifAbsent: false,
            ifMatch: ifMatch,
          );
          final now = standing?.whole;
          if (now == null) {
            tx.fail(ObjectNotFoundError(key));
            return;
          }
          final metadata = _rows.rewritten(now, rewrite);
          _checkCallerNamesKept(key, now.metadata, metadata);
          tx.put(
            indexedDbObjectsStore,
            _rows.recordOfParsed(
              now,
              metadata: metadata,
              rev: _rows.revOf(now),
            ),
            key.toJS,
          );
        });
      },
      counts: false,
      durability: durable ? Durability.strict : null,
    );
  });

  /// Throws a [StateError] when [after] holds other names of the caller's than
  /// [before], or other values at them.
  static void _checkCallerNamesKept(
    String key,
    Map<String, String> before,
    Map<String, String> after,
  ) {
    final kept = withoutCellarNames(before);
    final answered = withoutCellarNames(after);
    if (kept.length == answered.length &&
        kept.entries.every((entry) => answered[entry.key] == entry.value)) {
      return;
    }
    throw StateError(
      'A stamp of cellar\'s names on "$key" changed a name of the caller\'s.',
    );
  }
}
