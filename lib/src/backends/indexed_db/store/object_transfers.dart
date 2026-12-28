import 'dart:async';
import 'dart:js_interop';
import 'dart:math';

import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart'
    show globalLockManager;
import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:meta/meta.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_sizes.dart'
    show bodyPartSize;
import 'package:cellar/src/backends/indexed_db/format/standing_old_object.dart';
import 'package:cellar/src/backends/indexed_db/format/old_read.dart';
import 'package:cellar/src/backends/indexed_db/store/generation_leases.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_transactions.dart';
import 'package:cellar/src/backends/indexed_db/store/object_reads.dart';
import 'package:cellar/src/backends/indexed_db/store/object_records.dart';
import 'package:cellar/src/backends/indexed_db/store/object_rows.dart';
import 'package:cellar/src/backends/indexed_db/store/old_objects_host.dart';
import 'package:cellar/src/backends/indexed_db/store/older_objects.dart';
import 'package:cellar/src/backends/indexed_db/store/part_body.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/foundation/rev.dart';
import 'package:cellar/src/rules/key_validation.dart';

/// Test hook: awaited once the copy has pinned the source's version and before
/// it reads that version's parts. Null outside tests.
@visibleForTesting
Future<void> Function()? debugBeforeCopyBody;

/// Test hook: awaited by a copy of an old object after it has read the object's
/// first part and before it takes the destination's writer lease. Null outside
/// tests.
@visibleForTesting
Future<void> Function()? debugBeforeCopyLease;

/// Test hook: awaited by a move after it has read both keys' rows and before
/// its transaction. Null outside tests.
@visibleForTesting
Future<void> Function()? debugBeforeMoveCommit;

/// Copies and moves an object.
final class ObjectTransfers {
  /// Made once by the backend, after the parts it works with.
  ObjectTransfers({
    required this._connection,
    required this._host,
    required this._leases,
    required this._older,
    required this._reads,
    required this._records,
    required this._rows,
    required this._transactions,
  });
  final IdbConnection _connection;
  final StoreHost _host;
  final GenerationLeases _leases;
  final OlderObjects _older;
  final ObjectReads _reads;
  final ObjectRecords _records;
  final ObjectRows _rows;
  final IdbTransactions _transactions;

  /// Commits the copy at [destKey] and answers what it replaced, with the size
  /// the transaction saw there (0 for no object).
  Future<({StandingRow? replaced, int before})> _commitCopiedRecord({
    required String destKey,
    required String token,
    required int size,
    required String? contentType,
    required Map<String, String> metadata,
    required DateTime writtenAt,
    required int partCount,
    required String? crc32,
    required int noted,
  }) async {
    StandingRow? replaced;
    var before = 0;
    var overOld = false;
    final rung = _older.engine;
    final bare = globalLockManager() == null;
    await _transactions.write(
      [
        indexedDbObjectsStore,
        indexedDbPartsStore,
        if (bare) indexedDbReservedStore,
        if (rung != null) ...rung.spaces,
      ],
      destKey,
      (tx) => _host.partsKept(tx, destKey, token, partCount, noted, () {
        final objects = tx.store(indexedDbObjectsStore);
        tx.read(objects.get(destKey.toJS), (currentRaw) {
          final current = currentRaw == null
              ? null
              : _rows.standing(destKey, currentRaw);
          void place() {
            replaced = current;
            tx.put(
              indexedDbObjectsStore,
              _rows.build(
                size: size,
                rev: newRev(),
                contentType: contentType,
                metadata: metadata,
                writtenAt: writtenAt,
                agedFrom: null,
                generation: token,
                lease: token,
                partCount: partCount,
                crc32: crc32,
                carried: Carried.none,
              ),
              destKey.toJS,
            );
            if (bare && current != null) {
              _leases.removeUnnamedIn(tx, destKey, current.generation);
            }
          }

          if (current != null) {
            before = current.size;
            place();
            if (rung != null) rung.reapIn(tx, destKey);
            return;
          }
          void whenOld(StandingOldObject? old) {
            if (old != null) {
              before = old.size;
              place();
              rung!.removeIn(tx, destKey);
              overOld = true;
              return;
            }
            _records.checkKeyRuleInTx(tx, destKey, () {
              place();
              if (rung != null) rung.reapIn(tx, destKey);
            });
          }

          if (rung == null) {
            whenOld(null);
          } else {
            rung.recordIn(tx, destKey, whenOld);
          }
        });
      }),
      counts: !isStateKey(destKey),
    );
    if (overOld) await _older.reapAfterChange(destKey);
    return (replaced: replaced, before: before);
  }

  /// How many parts a copy of [source] has. The row of a copy names no part
  /// size, since this build never writes one, so its parts must have the size
  /// that such a row means.
  static int _partCountOfCopy(ObjectVersion source) =>
      source.record.partSize == bodyPartSize
      ? source.parts.length
      : (source.record.size / bodyPartSize).ceil();

  /// The part [index] of a copy of [source]: the source's own part, or its
  /// bytes cut again when another build cut them into parts of another size.
  static Future<PartBody> _partOfCopy(ObjectVersion source, int index) async {
    if (source.record.partSize == bodyPartSize) {
      return source.parts[index].owned(() => source.part(index));
    }
    final start = index * bodyPartSize;
    final end = min(start + bodyPartSize, source.record.size);
    return PartBody.of(await source.pieces(start, end), end - start);
  }

  /// What `IndexedDbStore.copy` does.
  Future<void> copy(String sourceKey, String destKey) async {
    _connection.checkNotDisposed();
    await _older.ensure(destKey);
    final rung = _older.engine;
    final found = await _records.find(sourceKey);
    final sourceRec = found.current?.whole;
    if (sourceRec == null) {
      final old = found.old?.whole;
      if (old == null) throw ObjectNotFoundError(sourceKey);
      final OldRead read;
      try {
        read = await rung!.openRead(sourceKey);
      } on ObjectNotFoundError {
        // Moved under the open: a new lookup finds it in the current store.
        return copy(sourceKey, destKey);
      }
      try {
        await debugBeforeCopyLease?.call();
        final token = newIncarnation();
        final letGo = await _leases.holdWriter(token);
        var released = false;
        Future<void> releaseWriter() async {
          if (released) return;
          released = true;
          await letGo?.call();
        }

        final put = <int>[];
        try {
          await _records.precheckDest(destKey);
          final noted = await _host.noteConnection(destKey);
          var partCount = 0;
          var offset = 0;
          while (true) {
            final piece = await _transactions.read(
              sourceKey,
              () => read.part(offset, bodyPartSize),
            );
            if (piece.isEmpty) break;
            put.add(partCount);
            await _leases.putPart(
              destKey,
              token,
              partCount++,
              PartBody.of([piece], piece.length),
            );
            offset += piece.length;
          }
          await _records.queue.run(destKey, () async {
            final found = await _records.find(destKey);
            final before = found.current?.size ?? found.old?.size ?? 0;
            _records.reports.changing(destKey, before: before);
            StandingRow? replaced;
            try {
              final committed = await _commitCopiedRecord(
                destKey: destKey,
                token: token,
                size: offset,
                contentType: old.contentType,
                metadata: old.metadata,
                writtenAt: old.lastModified,
                partCount: partCount,
                crc32: null,
                noted: noted,
              );
              replaced = committed.replaced;
              _records.reports.changed(
                destKey,
                before: committed.before,
                after: offset,
              );
            } catch (error, stack) {
              _records.reports.changed(destKey, before: before, after: before);
              Error.throwWithStackTrace(error, stack);
            }
            if (replaced != null && globalLockManager() != null) {
              await _leases.sweepReplaced(destKey, replaced.generation);
            }
          });
        } catch (error, stack) {
          for (final i in put) {
            try {
              await _leases.deletePart(destKey, token, i);
            } catch (_) {
              // The sweep removes what is left.
            }
          }
          Error.throwWithStackTrace(error, stack);
        } finally {
          await releaseWriter();
        }
      } finally {
        await read.close();
      }
      return;
    }
    final v = await _reads.pin(sourceKey);
    await debugBeforeCopyBody?.call();
    final token = newIncarnation();
    final letGo = await _leases.holdWriter(token);
    var released = false;
    Future<void> releaseWriter() async {
      if (released) return;
      released = true;
      await letGo?.call();
    }

    final put = <int>[];
    try {
      await _records.precheckDest(destKey);
      final noted = await _host.noteConnection(destKey);
      final partCount = _partCountOfCopy(v);
      for (var i = 0; i < partCount; i++) {
        put.add(i);
        await _leases.putPart(
          destKey,
          token,
          i,
          await _transactions.read(sourceKey, () => _partOfCopy(v, i)),
        );
      }
      // Every part is copied: this call's own hold goes before the commit, which
      // then removes the parts it un-names itself.
      final bare = globalLockManager() == null;
      if (bare) await v.release();
      await _records.queue.run(destKey, () async {
        final found = await _records.find(destKey);
        final before = found.current?.size ?? found.old?.size ?? 0;
        _records.reports.changing(destKey, before: before);
        StandingRow? replaced;
        try {
          final committed = await _commitCopiedRecord(
            destKey: destKey,
            token: token,
            size: v.record.size,
            contentType: v.record.contentType,
            metadata: v.record.metadata,
            writtenAt: v.record.writtenAt,
            partCount: partCount,
            crc32: v.record.crc32,
            noted: noted,
          );
          replaced = committed.replaced;
          _records.reports.changed(
            destKey,
            before: committed.before,
            after: v.record.size,
          );
        } catch (error, stack) {
          _records.reports.changed(destKey, before: before, after: before);
          Error.throwWithStackTrace(error, stack);
        }
        await v.release();
        if (replaced != null && !bare) {
          await _leases.sweepReplaced(destKey, replaced.generation);
        }
      });
    } catch (error, stack) {
      for (final i in put) {
        try {
          await _leases.deletePart(destKey, token, i);
        } catch (_) {
          // The sweep removes what is left.
        }
      }
      Error.throwWithStackTrace(error, stack);
    } finally {
      await releaseWriter();
      await v.release();
    }
  }

  /// Commits the move of [sourceKey] to [destKey] and answers the record it
  /// replaced there, with the size the transaction saw at [destKey].
  ///
  /// The destination's row is made from the source's row as this transaction
  /// reads it, never from an earlier read: a stamp keeps the etag, so another
  /// tab's stamp since then does not show in [expectedEtag].
  Future<({StandingRow? replaced, int before})> _commitMovedRecord({
    required String sourceKey,
    required String destKey,
    required String token,
    required int partCount,
    required String expectedEtag,
    required int noted,
    required Map<String, String> Function(Map<String, String> metadata) rewrite,
  }) async {
    StandingRow? replaced;
    var before = 0;
    var overOld = false;
    final rung = _older.engine;
    final bare = globalLockManager() == null;
    await _transactions.write(
      [
        indexedDbObjectsStore,
        indexedDbPartsStore,
        if (bare) indexedDbReservedStore,
        if (rung != null) ...rung.spaces,
      ],
      destKey,
      (tx) => _host.partsKept(tx, destKey, token, partCount, noted, () {
        final objects = tx.store(indexedDbObjectsStore);
        tx.read(objects.get(sourceKey.toJS), (sourceRaw) {
          final srcNow = sourceRaw == null
              ? null
              : _rows.parse(sourceKey, sourceRaw);
          if (srcNow == null || srcNow.etag != expectedEtag) {
            tx.fail(
              PreconditionFailedError(
                sourceKey,
                expected: expectedEtag,
                actual: srcNow?.etag,
              ),
            );
            return;
          }
          final metadata = _rows.rewritten(srcNow, rewrite);
          tx.read(objects.get(destKey.toJS), (destRaw) {
            final dest = destRaw == null
                ? null
                : _rows.standing(destKey, destRaw);
            void place() {
              replaced = dest;
              tx.put(
                indexedDbObjectsStore,
                _rows.build(
                  size: srcNow.size,
                  rev: newRev(),
                  contentType: srcNow.contentType,
                  metadata: metadata,
                  writtenAt: srcNow.writtenAt,
                  agedFrom: srcNow.agedFrom,
                  generation: token,
                  lease: token,
                  partCount: srcNow.partCount,
                  crc32: srcNow.crc32,
                  carried: srcNow.carried,
                ),
                destKey.toJS,
              );
              tx.delete(indexedDbObjectsStore, sourceKey.toJS);
              if (bare) {
                if (dest != null) {
                  _leases.removeUnnamedIn(tx, destKey, dest.generation);
                }
                _leases.removeUnnamedIn(tx, sourceKey, srcNow.generation);
              }
              if (rung != null) rung.reapIn(tx, sourceKey);
            }

            if (dest != null) {
              before = dest.size;
              place();
              if (rung != null) rung.reapIn(tx, destKey);
              return;
            }
            void whenOld(StandingOldObject? old) {
              if (old != null) {
                before = old.size;
                place();
                rung!.removeIn(tx, destKey);
                overOld = true;
                return;
              }
              _records.checkKeyRuleInTx(tx, destKey, () {
                place();
                if (rung != null) rung.reapIn(tx, destKey);
              });
            }

            if (rung == null) {
              whenOld(null);
            } else {
              rung.recordIn(tx, destKey, whenOld);
            }
          });
        });
      }),
      counts: !isStateKey(destKey),
    );
    if (overOld) await _older.reapAfterChange(destKey);
    return (replaced: replaced, before: before);
  }

  /// What `IndexedDbStore.moveRewritingMetadata` does. [rewrite] runs inside
  /// the transaction that moves the object, so it cannot wait for anything.
  Future<void> move(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) => thrownByRewrite(() => _move(sourceKey, destKey, rewrite));

  Future<void> _move(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) async {
    _connection.checkNotDisposed();
    await _older.ensure(destKey);
    if (sourceKey == destKey) {
      if (await _reads.exists(sourceKey)) return;
      throw ObjectNotFoundError(sourceKey);
    }
    final rung = _older.engine;
    final pre = await _records.find(sourceKey);
    if (pre.current == null && pre.old == null) {
      throw ObjectNotFoundError(sourceKey);
    }
    if (rung != null && pre.current == null && pre.old != null) {
      await _records.makeCurrent(sourceKey, rung);
    }
    for (var attempt = 0; attempt < 32; attempt++) {
      final first = await _records.read(sourceKey);
      if (first == null) throw ObjectNotFoundError(sourceKey);
      await _records.precheckDest(destKey);
      final v = await _reads.pin(sourceKey);
      final token = newIncarnation();
      final letGo = await _leases.holdWriter(token);
      var released = false;
      Future<void> releaseWriter() async {
        if (released) return;
        released = true;
        await letGo?.call();
      }

      final put = <int>[];
      var retry = false;
      StandingRow? overwritten;
      try {
        final noted = await _host.noteConnection(destKey);
        for (var i = 0; i < v.parts.length; i++) {
          put.add(i);
          await _leases.putPart(
            destKey,
            token,
            i,
            await _transactions.read(sourceKey, () => v.parts[i].owned()),
          );
        }
        // Every part is copied: this call's own hold goes before the commit,
        // which then removes the parts it un-names itself.
        final bare = globalLockManager() == null;
        if (bare) await v.release();
        await _records.queue.runAll([sourceKey, destKey], () async {
          final sourceNow = await _records.read(sourceKey);
          if (sourceNow == null || sourceNow.etag != v.record.etag) {
            retry = true;
            return;
          }
          final destNow = (await _records.find(destKey)).current;
          final destBefore =
              destNow?.size ??
              (rung == null ? 0 : (await rung.recordOf(destKey))?.size ?? 0);
          final sourceSize = sourceNow.size;
          await debugBeforeMoveCommit?.call();
          _records.reports.changing(destKey, before: destBefore);
          _records.reports.changing(sourceKey, before: sourceSize);
          StandingRow? replaced;
          try {
            final committed = await _commitMovedRecord(
              sourceKey: sourceKey,
              destKey: destKey,
              token: token,
              partCount: sourceNow.partCount,
              expectedEtag: v.record.etag,
              noted: noted,
              rewrite: rewrite,
            );
            replaced = committed.replaced;
            _records.reports.changed(
              destKey,
              before: committed.before,
              after: sourceSize,
            );
            _records.reports.changed(sourceKey, before: sourceSize, after: 0);
          } on PreconditionFailedError {
            _records.reports.changed(
              destKey,
              before: destBefore,
              after: destBefore,
            );
            _records.reports.changed(
              sourceKey,
              before: sourceSize,
              after: sourceSize,
            );
            retry = true;
            return;
          } catch (error, stack) {
            _records.reports.changed(
              destKey,
              before: destBefore,
              after: destBefore,
            );
            _records.reports.changed(
              sourceKey,
              before: sourceSize,
              after: sourceSize,
            );
            Error.throwWithStackTrace(error, stack);
          }
          overwritten = replaced;
        });
        await v.release();
        if (retry) {
          for (final i in put) {
            try {
              await _leases.deletePart(destKey, token, i);
            } catch (_) {
              // The sweep removes what is left.
            }
          }
          continue;
        }
        if (bare) return;
        final gone = overwritten;
        if (gone != null) {
          await _leases.sweepReplaced(destKey, gone.generation);
        }
        await _leases.sweep(sourceKey, v.record.generation);
        return;
      } catch (error, stack) {
        for (final i in put) {
          try {
            await _leases.deletePart(destKey, token, i);
          } catch (_) {
            // The sweep removes what is left.
          }
        }
        Error.throwWithStackTrace(error, stack);
      } finally {
        await releaseWriter();
        await v.release();
      }
    }
    throw WriteBusyError(sourceKey, cause: 'the object kept changing');
  }
}
