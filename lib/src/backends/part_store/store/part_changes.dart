import 'dart:async';

import 'package:cellar/src/backends/part_store/format/part_store_format.dart';
import 'package:cellar/src/backends/part_store/spec_checked_part_store.dart';
import 'package:cellar/src/backends/part_store/store/generation_holds.dart';
import 'package:cellar/src/backends/part_store/store/part_reads.dart';
import 'package:cellar/src/backends/part_store/store/part_records.dart';
import 'package:cellar/src/backends/part_store/store/part_sweep.dart';
import 'package:cellar/src/backends/part_store/store/part_writes.dart';
import 'package:cellar/src/backends/part_store/store/store_mark.dart';
import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/rules/error_rekeying.dart';
import 'package:cellar/src/rules/key_validation.dart';
import 'package:cellar/src/rules/reserved_metadata.dart'
    show withoutCellarNames;
import 'package:cellar/src/rules/write_conditions.dart';

/// Copies, moves and deletes objects, and changes what a record says.
final class PartChanges {
  /// Made once by the backend, after the parts it works with.
  PartChanges({
    required this._holds,
    required this._mark,
    required this._reader,
    required this._records,
    required this._sweeper,
    required this._writes,
    required this.checkNotDisposed,
    required this._conditional,
    required this._queue,
    required this._store,
    required this._reports,
  });
  final GenerationHolds _holds;
  final StoreMark _mark;
  final PartReads _reader;
  final PartRecords _records;
  final PartSweep _sweeper;
  final PartWrites _writes;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;
  final bool _conditional;
  final KeyQueue _queue;
  final SpecCheckedPartStore _store;
  final StoredBytesEmitter _reports;

  /// What `PartStoreBackend.replaceMetadata` does.
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    if (!_conditional) {
      refuseMatchCondition(key, ifMatch, runtimeType.toString());
    }
    _records.checkProjectedRecord(key, contentType, metadata);
    final leave = await _mark.mayChange(create: false);
    await _queue.run(key, () async {
      for (var round = 0; round < 32; round++) {
        final standing = await _records.standing(key);
        _records.checkCaller(key, standing, ifAbsent: false, ifMatch: ifMatch);
        if (standing == null) throw ObjectNotFoundError(key);
        final rec = standing.whole;
        final rev = PartRecords.newRev();
        final bytes = _records.rewritten(rec, {
          fRev: rev,
          fContentType: contentType,
          fMetadata: metadata,
        });
        _records.checkRecordSize(key, bytes.length);
        try {
          if (_conditional) {
            await _store.writeRecord(leave, key, bytes, ifMatch: rec.storeRev);
          } else {
            await _store.writeRecord(leave, key, bytes);
          }
          return;
        } on StorageError catch (error, stack) {
          // The change landed when the record has the revision made for it.
          if ((await _recordNow(key)).rec?.rev == rev) return;
          if (error is! PreconditionFailedError) throw rekeyed(error, key);
          if (error.key != key) Error.throwWithStackTrace(error, stack);
        }
      }
      throw WriteBusyError(key, cause: 'the object kept changing');
    });
  }

  /// What stands at [key] now, a damaged record included; `known` is false when
  /// the store does not tell.
  Future<({bool known, StandingPartRecord? rec})> _recordNow(String key) async {
    try {
      return (known: true, rec: await _records.standing(key));
    } on Object {
      return (known: false, rec: null);
    }
  }

  /// Closes the notice of a change of [rec]'s key that failed, with what the
  /// store holds there now. Answers whether the record is gone; a record that
  /// cannot be read is not.
  Future<bool> _goneAfterFailure(StandingPartRecord rec) async {
    final now = await _recordNow(rec.key);
    if (now.known && now.rec == null) {
      _reports.changed(rec.key, before: rec.size, after: 0);
      return true;
    }
    final same = rec.generation == null
        ? now.rec?.rev == rec.rev
        : now.rec?.generation == rec.generation;
    if (same) {
      _reports.changed(rec.key, before: rec.size, after: rec.size);
    } else {
      _reports.unknown(rec.key);
    }
    return false;
  }

  /// What `PartStoreBackend.delete` does.
  ///
  /// A delete that failed is read again: when the record is gone, the delete
  /// returns. Its parts are then left to the sweep, since another writer may
  /// have moved the object, and a record elsewhere would name them.
  Future<void> delete(String key, {String? ifMatch}) async {
    checkNotDisposed();
    if (!_conditional) {
      refuseMatchCondition(key, ifMatch, runtimeType.toString());
    }
    final leave = await _mark.mayChange(create: false);
    await _queue.run(key, () async {
      for (var round = 0; round < 32; round++) {
        final rec = await _records.standing(key);
        _records.checkCaller(key, rec, ifAbsent: false, ifMatch: ifMatch);
        if (rec == null) return;
        final before = rec.size;
        _reports.changing(key, before: before);
        try {
          if (_conditional) {
            await _store.deleteRecord(leave, key, ifMatch: rec.storeRev);
          } else {
            await _store.deleteRecord(leave, key);
          }
        } on Object catch (error, stack) {
          final gone = await _goneAfterFailure(rec);
          if (error is PreconditionFailedError && error.key == key) continue;
          if (gone) return;
          if (error is StorageError) throw rekeyed(error, key);
          Error.throwWithStackTrace(error, stack);
        }
        _reports.changed(key, before: before, after: 0);
        await _holds.afterSwapRemove(leave, key, rec.readable);
        return;
      }
      throw WriteBusyError(key, cause: 'the object kept changing');
    });
  }

  /// What `PartStoreBackend.deletePrefix` does.
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    final leave = await _mark.mayChange(create: false);
    _reports.unknown(prefix);
    try {
      await _queue.runPrefix(prefix, () async {
        final keys = await _records.listAllKeys(prefix);
        for (final key in keys) {
          if (isReservedRecordName(key)) continue;
          final rec = await _records.standing(key);
          if (rec == null) continue;
          try {
            if (_conditional) {
              await _store.deleteRecord(leave, key, ifMatch: rec.storeRev);
            } else {
              await _store.deleteRecord(leave, key);
            }
          } on StorageError catch (error) {
            throw rekeyed(error, prefix);
          }
          await _holds.afterSwapRemove(leave, key, rec.readable);
        }
      });
    } finally {
      _reports.unknown(prefix);
    }
  }

  /// What `clear` of the clearer of `PartStoreBackend` does.
  ///
  /// A write that is filling holds its generation, and its parts stay: it
  /// commits after the clear, as any later write does. Parts under a read go
  /// when the read ends, or with the sweep.
  Future<void> clear() async {
    checkNotDisposed();
    final leave = await _mark.mayChange(create: false);
    _reports.unknown('');
    try {
      await _queue.runPrefix('', () async {
        String? cursor;
        do {
          final page = await _store.listRecords('', cursor: cursor, limit: 256);
          for (final key in page.keys) {
            if (key == partStoreFormatMarkKey) continue;
            // A read of this instance removes the parts it holds as it ends.
            final read = _holds.states.containsKey(key)
                ? (await _recordNow(key)).rec?.readable
                : null;
            try {
              await _store.deleteRecord(leave, key, reserved: true);
            } on StorageError catch (error) {
              throw rekeyed(error, '');
            }
            await _holds.afterSwapRemove(leave, key, read);
          }
          cursor = page.cursor;
        } while (cursor != null);
        await _sweeper.removeUnnamed(leave);
      });
    } finally {
      _reports.unknown('');
    }
  }

  /// What `PartStoreBackend.copy` does.
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    final leave = await _mark.mayChange(create: true);
    final held = await _holds.holdRecord(sourceKey, toWrite: true);
    try {
      final rec = held.rec;
      _records.checkProjectedRecord(destKey, rec.contentType, rec.metadata);
      await _writes.writeChunkedStream(
        leave,
        destKey,
        contentType: rec.contentType,
        metadata: rec.metadata,
        recordPartSize: rec.partSize,
        fill: (token, put) async {
          for (var i = 0; i < rec.partCount; i++) {
            await put(i, await _reader.readPart(sourceKey, rec, i));
          }
          return (partCount: rec.partCount, size: rec.size, crc32: rec.crc32);
        },
      );
    } finally {
      await held.release();
    }
  }

  /// What `move` of the mover of `PartStoreBackend` does: the destination's
  /// record holds what [rewrite] answers for the source's metadata. A rewrite
  /// that throws, or whose record the store could not take, changes nothing: it
  /// runs before the source is marked shared.
  Future<void> move(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) async {
    checkNotDisposed();
    if (sourceKey == destKey) {
      // Nothing changes, so a record that cannot be read stays as it is too.
      if (await _reader.exists(sourceKey)) return;
      throw ObjectNotFoundError(sourceKey);
    }
    final leave = await _mark.mayChange(create: true);
    await _queue.runAll([sourceKey, destKey], () async {
      for (var round = 0; round < 8; round++) {
        final source = await _records.read(sourceKey);
        if (source == null) throw ObjectNotFoundError(sourceKey);
        await _records.requireFreeKey(destKey);
        final metadata = rewrite(Map.of(source.metadata));
        _records.checkProjectedRecord(destKey, source.contentType, metadata);
        if (!source.shared) {
          // The source's parts are about to be named by two records, so the
          // source is marked shared before the destination is written.
          final marked = _records.rewritten(source, {
            fRev: PartRecords.newRev(),
            fShared: true,
          });
          _records.checkRecordSize(sourceKey, marked.length);
          try {
            if (_conditional) {
              await _store.writeRecord(
                leave,
                sourceKey,
                marked,
                ifMatch: source.storeRev,
              );
            } else {
              await _store.writeRecord(leave, sourceKey, marked);
            }
          } on PreconditionFailedError catch (error, stack) {
            if (error.key != sourceKey) Error.throwWithStackTrace(error, stack);
          } on StorageError catch (error) {
            throw rekeyed(error, sourceKey);
          }
          continue;
        }
        final destOld = await _records.standing(destKey);
        final rev = PartRecords.newRev();
        final bytes = _records.rewritten(source, {
          fRev: rev,
          fMetadata: metadata,
        });
        _records.checkRecordSize(destKey, bytes.length);
        final destBefore = destOld?.size ?? 0;
        _reports.changing(sourceKey, before: source.size);
        _reports.changing(destKey, before: destBefore);
        try {
          if (_conditional) {
            await _store.writeRecord(
              leave,
              destKey,
              bytes,
              ifMatch: destOld?.storeRev,
              ifAbsent: destOld == null,
            );
          } else {
            await _store.writeRecord(leave, destKey, bytes);
          }
        } on Object catch (error, stack) {
          // The write landed when the record has the revision made for it.
          final now = await _recordNow(destKey);
          if (now.rec?.rev != rev) {
            _reports.changed(
              sourceKey,
              before: source.size,
              after: source.size,
            );
            if (now.known && now.rec?.rev == destOld?.rev) {
              _reports.changed(destKey, before: destBefore, after: destBefore);
            } else {
              _reports.unknown(destKey);
            }
            if (error is! StorageError) {
              Error.throwWithStackTrace(error, stack);
            }
            if (error is! PreconditionFailedError) {
              throw rekeyed(error, destKey);
            }
            if (error.key != destKey) Error.throwWithStackTrace(error, stack);
            continue;
          }
        }
        _reports.changed(destKey, before: destBefore, after: source.size);
        try {
          if (_conditional) {
            await _store.deleteRecord(
              leave,
              sourceKey,
              ifMatch: source.storeRev,
            );
          } else {
            await _store.deleteRecord(leave, sourceKey);
          }
          _reports.changed(sourceKey, before: source.size, after: 0);
        } on Object catch (error, stack) {
          // The destination has the object, so with the source gone the move is
          // complete, whoever deleted it.
          if (!await _goneAfterFailure(StandingPartRecord.of(source))) {
            if (error is! StorageError) {
              Error.throwWithStackTrace(error, stack);
            }
            if (error is! PreconditionFailedError) {
              throw rekeyed(error, sourceKey);
            }
            await _holds.afterSwapRemove(
              leave,
              destKey,
              destOld?.readable,
              keep: source.generation,
            );
            continue;
          }
        }
        await _holds.afterSwapRemove(
          leave,
          destKey,
          destOld?.readable,
          keep: source.generation,
        );
        return;
      }
      throw WriteBusyError(sourceKey, cause: 'the object kept changing');
    });
  }

  /// Rewrites cellar's own names in the metadata of [key] and keeps the record's
  /// rev, so the object keeps its etag, and every other field. Reports nothing:
  /// no stored bytes change.
  Future<void> stampCellarNames(
    String key,
    Map<String, String> Function(Map<String, String> metadata) rewrite, {
    String? ifMatch,
  }) async {
    checkNotDisposed();
    if (!_conditional) {
      refuseMatchCondition(key, ifMatch, 'PartStoreBackend');
    }
    final leave = await _mark.mayChange(create: false);
    await _queue.run(key, () async {
      for (var round = 0; round < 32; round++) {
        final rec = await _records.read(key);
        _records.checkCaller(
          key,
          rec == null ? null : StandingPartRecord.of(rec),
          ifAbsent: false,
          ifMatch: ifMatch,
        );
        if (rec == null) throw ObjectNotFoundError(key);
        final metadata = rewrite(Map.of(rec.metadata));
        if (!_sameNames(
          withoutCellarNames(metadata),
          withoutCellarNames(rec.metadata),
        )) {
          throw StateError(
            "a rewrite of cellar's own metadata names changed another name",
          );
        }
        _records.checkProjectedRecord(key, rec.contentType, metadata);
        final bytes = _records.rewritten(rec, {fMetadata: metadata});
        try {
          if (_conditional) {
            await _store.writeRecord(leave, key, bytes, ifMatch: rec.storeRev);
          } else {
            await _store.writeRecord(leave, key, bytes);
          }
          return;
        } on StorageError catch (error, stack) {
          // The rev stays, so the change landed when the record of that rev has
          // the names written for it.
          final now = (await _recordNow(key)).rec?.readable;
          if (now != null &&
              now.rev == rec.rev &&
              _sameNames(now.metadata, metadata)) {
            return;
          }
          if (error is! PreconditionFailedError) throw rekeyed(error, key);
          if (error.key != key) Error.throwWithStackTrace(error, stack);
        }
      }
      throw WriteBusyError(key, cause: 'the object kept changing');
    });
  }

  static bool _sameNames(Map<String, String> one, Map<String, String> other) =>
      one.length == other.length &&
      one.entries.every((entry) => other[entry.key] == entry.value);

  /// What `stamp` of the stamper of `PartStoreBackend` does.
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) async {
    checkNotDisposed();
    final leave = await _mark.mayChange(create: false);
    await _queue.run(key, () async {
      for (var round = 0; round < 32; round++) {
        final rec = await _records.read(key);
        if (rec == null || rec.etag != ifMatch) {
          throw PreconditionFailedError(
            key,
            expected: ifMatch,
            actual: rec?.etag,
          );
        }
        final bytes = _records.rewritten(rec, {
          fAgedFrom: agedFrom.toUtc().microsecondsSinceEpoch,
        });
        _records.checkRecordSize(key, bytes.length);
        try {
          await _store.writeRecord(leave, key, bytes, ifMatch: rec.storeRev);
          return;
        } on PreconditionFailedError catch (error, stack) {
          if (error.key != key) Error.throwWithStackTrace(error, stack);
        } on StorageError catch (error) {
          throw rekeyed(error, key);
        }
      }
      throw WriteBusyError(key, cause: 'the object kept changing');
    });
  }
}
