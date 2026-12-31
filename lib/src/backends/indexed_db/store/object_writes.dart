import 'dart:async';
import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart'
    show globalLockManager;
import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_sizes.dart'
    show bodyPartSize;
import 'package:cellar/src/backends/indexed_db/format/standing_old_object.dart';
import 'package:cellar/src/backends/indexed_db/store/generation_leases.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_transactions.dart';
import 'package:cellar/src/backends/indexed_db/store/object_records.dart';
import 'package:cellar/src/backends/indexed_db/store/object_rows.dart';
import 'package:cellar/src/backends/indexed_db/store/old_objects_host.dart';
import 'package:cellar/src/backends/indexed_db/store/older_objects.dart';
import 'package:cellar/src/backends/indexed_db/store/part_body.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/foundation/bytes_in_turns.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/chunk_buffer/chunk_buffer.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/rev.dart';
import 'package:cellar/src/rules/encryption_asked.dart';
import 'package:cellar/src/rules/key_validation.dart';
import 'package:cellar/src/rules/write_conditions.dart';

/// Writes an object: its parts first, then the record that names them.
final class ObjectWrites {
  /// Made once by the backend, after the parts it works with.
  ObjectWrites({
    required this._connection,
    required this._host,
    required this._leases,
    required this._older,
    required this._records,
    required this._rows,
    required this._transactions,
  });
  final IdbConnection _connection;
  final StoreHost _host;
  final GenerationLeases _leases;
  final OlderObjects _older;
  final ObjectRecords _records;
  final ObjectRows _rows;
  final IdbTransactions _transactions;

  /// What `IndexedDbStore.write` does.
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) => writeStream(key, Stream<List<int>>.value(bytes), options);

  /// What `IndexedDbStore.writeStream` does.
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    _connection.checkNotDisposed();
    checkConditionsExclusive(options);
    refuseEncryptionAsked(key, options, 'IndexedDbBackend');
    await _older.ensure(key);
    await _writeStream(key, byteStream, options);
  }

  Future<void> _writeStream(
    String key,
    Stream<List<int>> byteStream,
    WriteOptions options,
  ) async {
    await _records.precheckWrite(key, options);
    final token = newIncarnation();
    final letGo = await _leases.holdWriter(token);
    var released = false;
    Future<void> releaseWriter() async {
      if (released) return;
      released = true;
      await letGo?.call();
    }

    final put = <int>[];
    var partCount = 0;
    var size = 0;
    final crc = _host.checksum ? Crc32() : null;
    var pieces = <Uint8List>[];
    var fill = 0;

    Future<void> flushPart() async {
      final part = PartBody.of(pieces, fill);
      final index = partCount++;
      put.add(index);
      await _leases.putPart(key, token, index, part);
      pieces = <Uint8List>[];
      fill = 0;
    }

    try {
      final noted = await _host.noteConnection(key);
      await for (final chunk in byteStream) {
        if (chunk.isEmpty) continue;
        var offset = 0;
        while (offset < chunk.length) {
          final take = min(bodyPartSize - fill, chunk.length - offset);
          // A copy: the source may fill its buffer again for the next chunk.
          // The browser's own list, which it stores with no copy in one step.
          pieces.add(
            await copyInTurns(
              chunk,
              offset,
              offset + take,
              crc,
              into: newChunkBuffer(take),
            ),
          );
          fill += take;
          size += take;
          offset += take;
          if (fill == bodyPartSize) await flushPart();
        }
        tell(() => options.onProgress?.call(size, null));
      }
      if (fill > 0) await flushPart();
      final crc32 = crc == null ? null : Crc32.text(crc.value);
      await _records.queue.run(key, () async {
        final found = await _records.find(key);
        final beforeSize = found.current?.size ?? found.old?.size ?? 0;
        _records.reports.changing(key, before: beforeSize);
        StandingRow? replaced;
        var committedBefore = beforeSize;
        try {
          final committed = await _commitRecord(
            key: key,
            token: token,
            size: size,
            partCount: partCount,
            crc32: crc32,
            contentType: options.contentType,
            metadata: options.metadata,
            agedFrom: options.agedFrom,
            options: options,
            noted: noted,
          );
          replaced = committed.replaced;
          committedBefore = committed.before;
          _records.reports.changed(key, before: committedBefore, after: size);
        } catch (error, stack) {
          _records.reports.changed(key, before: beforeSize, after: beforeSize);
          Error.throwWithStackTrace(error, stack);
        }
        if (replaced != null && globalLockManager() != null) {
          await _leases.sweepReplaced(key, replaced.generation);
        }
      });
    } catch (error, stack) {
      for (final index in put) {
        try {
          await _leases.deletePart(key, token, index);
        } catch (_) {
          // The sweep removes what could not be deleted now.
        }
      }
      Error.throwWithStackTrace(error, stack);
    } finally {
      await releaseWriter();
    }
  }

  /// Commits the record of [key] and answers what it replaced, with the size
  /// the transaction saw there (0 for no object), which the report closes with.
  Future<({StandingRow? replaced, int before})> _commitRecord({
    required String key,
    required String token,
    required int size,
    required int partCount,
    required String? crc32,
    required String? contentType,
    required Map<String, String> metadata,
    required DateTime? agedFrom,
    required WriteOptions options,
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
      key,
      (tx) => _host.partsKept(tx, key, token, partCount, noted, () {
        final objects = tx.store(indexedDbObjectsStore);
        tx.read(objects.get(key.toJS), (currentRaw) {
          final current = currentRaw == null
              ? null
              : _rows.standing(key, currentRaw);
          void place() {
            replaced = current;
            tx.put(
              indexedDbObjectsStore,
              _rows.build(
                size: size,
                rev: newRev(),
                contentType: contentType,
                metadata: metadata,
                writtenAt: _connection.clock.now(), // clock-ok: stamps a date
                agedFrom: agedFrom,
                generation: token,
                lease: token,
                partCount: partCount,
                crc32: crc32,
                carried: Carried.none,
              ),
              key.toJS,
            );
            if (bare && current != null) {
              _leases.removeUnnamedIn(tx, key, current.generation);
            }
          }

          if (current != null) {
            _rows.checkCondition(
              key,
              current,
              ifAbsent: options.ifAbsent,
              ifMatch: options.ifMatch,
            );
            before = current.size;
            place();
            if (rung != null) rung.reapIn(tx, key);
            return;
          }
          void whenOld(StandingOldObject? old) {
            if (old != null) {
              old.checkCondition(
                ifAbsent: options.ifAbsent,
                ifMatch: options.ifMatch,
              );
              before = old.size;
              place();
              rung!.removeIn(tx, key);
              overOld = true;
              return;
            }
            _rows.checkCondition(
              key,
              null,
              ifAbsent: options.ifAbsent,
              ifMatch: options.ifMatch,
            );
            _records.checkKeyRuleInTx(tx, key, () {
              place();
              if (rung != null) rung.reapIn(tx, key);
            });
          }

          if (rung == null) {
            whenOld(null);
          } else {
            rung.recordIn(tx, key, whenOld);
          }
        });
      }),
      counts: !isStateKey(key),
    );
    if (overOld) await _older.reapAfterChange(key);
    return (replaced: replaced, before: before);
  }
}
