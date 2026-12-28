import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/old_object_reads.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart';
import 'package:cellar/src/backends/indexed_db/format/old_read.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_sizes.dart'
    show bodyPartSize;
import 'package:cellar/src/backends/indexed_db/store/generation_leases.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_requests.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_transactions.dart';
import 'package:cellar/src/backends/indexed_db/store/object_records.dart';
import 'package:cellar/src/backends/indexed_db/store/object_rows.dart';
import 'package:cellar/src/backends/indexed_db/store/older_objects.dart';
import 'package:cellar/src/backends/indexed_db/store/part_body.dart';
import 'package:cellar/src/backends/indexed_db/whole_number.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/bytes_in_turns.dart';
import 'package:meta/meta.dart';
import 'package:web/web.dart' as web;

/// Test hook: awaited after a verify has found an object with a checksum and
/// before it pins the version it reads. Null outside tests.
@visibleForTesting
Future<void> Function()? debugBeforeVerifyPin;

/// One pinned version of an object: its record, its parts and the shared
/// lease on its generation, which [release] lets go of.
final class ObjectVersion {
  /// A version that [release] lets go of. On a page with no Web Locks the last
  /// argument says whether the row of a part is still there; it is null where
  /// the version's lease keeps the rows.
  ObjectVersion(this.record, this.parts, this.release, {this._stillStored});

  /// The row the parts were read under.
  final ParsedRecord record;

  /// The parts of the body, in order.
  final List<PartBody> parts;

  /// Lets the generation go.
  final Future<void> Function() release;

  final Future<bool> Function(int index)? _stillStored;

  /// Whether the Blob of a part may be read at any time: the version's lease
  /// keeps its row. Without that, only [part] reads it.
  bool get blobsAreKept => _stillStored == null;

  /// The bytes of the part [index] from [start] to [end], or to its last one.
  ///
  /// A browser may keep a stored Blob as a file and read it by name, and give
  /// that name to the next Blob once the row is deleted. On a page with no Web
  /// Locks another instance deletes the row under this read, so the row is
  /// looked at after the bytes are here. One that is gone is a [ReadError], also
  /// when the read itself failed. A row's key is never used again, so one that
  /// is there is the part's own.
  Future<Uint8List> part(int index, [int start = 0, int? end]) async {
    final part = parts[index];
    final stillStored = _stillStored;
    if (stillStored == null || part.blob == null) return part.read(start, end);
    final Uint8List bytes;
    try {
      bytes = await part.read(start, end);
    } catch (error, stack) {
      if (!await stillStored(index)) throw _changed;
      Error.throwWithStackTrace(error, stack);
    }
    if (!await stillStored(index)) throw _changed;
    return bytes;
  }

  ReadError get _changed =>
      ReadError(record.key, cause: 'the object changed while it was read');

  /// The bytes from [start] to [end], which is not past the object's end: one
  /// piece from each part that holds some of them. The part size is the row's
  /// own, since another build may have cut the body.
  Future<List<Uint8List>> pieces(int start, int end) async {
    final out = <Uint8List>[];
    final partSize = record.partSize;
    for (var n = start ~/ partSize; n * partSize < end; n++) {
      if (n >= parts.length) {
        throw CorruptedObjectError(
          record.key,
          cause: 'missing part $n of generation ${record.generation}',
        );
      }
      final partStart = n * partSize;
      final lo = max(start, partStart) - partStart;
      final hi = min(end, partStart + partSize) - partStart;
      out.add(await part(n, lo, hi));
    }
    return out;
  }
}

/// Reads an object under the hold of its generation.
final class ObjectReads {
  /// Made once by the backend, after the parts it works with.
  ObjectReads({
    required this._connection,
    required this._leases,
    required this._older,
    required this._records,
    required this._rows,
    required this._transactions,
    required this._verifyReads,
  });
  final IdbConnection _connection;
  final GenerationLeases _leases;
  final OlderObjects _older;
  final ObjectRecords _records;
  final ObjectRows _rows;
  final IdbTransactions _transactions;

  final bool _verifyReads;

  /// What `IndexedDbStore.pin` does.
  Future<ObjectVersion> pin(String key) => _transactions.read(key, () async {
    await _older.ensure(key);
    while (true) {
      final first = await _records.read(key);
      if (first == null) throw ObjectNotFoundError(key);
      final lease = await _leases.acquire(first.lease);
      var keep = false;
      try {
        final snapshot = await _readUnderLease(key, first);
        final still = snapshot.record;
        final same =
            still != null &&
            still.lease == first.lease &&
            still.generation == first.generation;
        if (same) {
          if (!snapshot.complete) {
            throw CorruptedObjectError(
              key,
              cause: 'missing part of generation ${first.generation}',
            );
          }
          keep = true;
          return _version(still, snapshot.parts, lease);
        }
        if (snapshot.complete) {
          keep = true;
          return _version(first, snapshot.parts, lease);
        }
      } finally {
        if (!keep) await _leases.release(lease);
      }
    }
  });

  ObjectVersion _version(
    ParsedRecord record,
    List<PartBody> parts,
    LeaseHandle lease,
  ) => ObjectVersion(
    record,
    parts,
    () => _leases.release(lease),
    stillStored: globalLockManager() != null
        ? null
        : (index) => _partIsStored(record, index),
  );

  Future<bool> _partIsStored(ParsedRecord record, int index) async {
    final store = transactionOn(
      await _connection.open(record.key),
      indexedDbPartsStore.toJS,
      'readonly',
    ).objectStore(indexedDbPartsStore);
    final id = <JSAny>[
      record.key.toJS,
      record.generation.toJS,
      index.toJS,
    ].toJS;
    final count = await readRequest(store.count(id), record.key);
    return (count! as JSNumber).toDartInt > 0;
  }

  Future<({ParsedRecord? record, List<PartBody> parts, bool complete})>
  _readUnderLease(String key, ParsedRecord first) =>
      _transactions.read(key, () async {
        final db = await _connection.open(key);
        final tx = transactionOn(
          db,
          [indexedDbObjectsStore.toJS, indexedDbPartsStore.toJS].toJS,
          'readonly',
        );
        final objects = tx.objectStore(indexedDbObjectsStore);
        final parts = tx.objectStore(indexedDbPartsStore);
        final range = GenerationLeases.generationRange(key, first.generation);
        final recReq = objects.get(key.toJS);
        final valsReq = parts.getAll(range);
        final keysReq = parts.getAllKeys(range);
        final recRaw = await readRequest(recReq, key);
        final vals = (await readRequest(valsReq, key))! as JSArray<JSAny?>;
        final keys = (await readRequest(keysReq, key))! as JSArray<JSAny?>;
        final record = recRaw == null ? null : _rows.parse(key, recRaw);
        final indexed = <int, PartBody>{};
        final dartKeys = keys.toDart;
        final dartVals = vals.toDart;
        for (var i = 0; i < dartKeys.length; i++) {
          final cells = (dartKeys[i]!.dartify()! as List).cast<Object?>();
          final index = wholeNumberOf(cells[2]) ?? (cells[2]! as num).toInt();
          final value = dartVals[i];
          if (value == null) {
            // Believed only with a count of 0: a browser may answer no value
            // for a row that is there.
            final count = await readRequest(parts.count(dartKeys[i]), key);
            if ((count! as JSNumber).toDartInt == 0) continue;
            throw ReadError(key, cause: noValueCause);
          }
          final part = PartBody.stored(value);
          if (part == null) {
            throw CorruptedObjectError(
              key,
              cause: 'part $index is neither bytes nor a Blob',
            );
          }
          indexed[index] = part;
        }
        final list = <PartBody>[];
        var complete = indexed.length == first.partCount;
        for (var i = 0; i < first.partCount; i++) {
          final part = indexed[i];
          if (part == null) {
            complete = false;
            break;
          }
          list.add(part);
        }
        if (complete) _checkSizes(key, first, list);
        return (record: record, parts: list, complete: complete);
      });

  /// Every part but the last is a full one, and together they are the object:
  /// a range is found by these sizes alone.
  static void _checkSizes(
    String key,
    ParsedRecord record,
    List<PartBody> parts,
  ) {
    var size = 0;
    for (var i = 0; i < parts.length; i++) {
      size += parts[i].size;
      if (i < parts.length - 1 && parts[i].size != record.partSize) {
        throw CorruptedObjectError(
          key,
          cause: 'part $i has ${parts[i].size} bytes, not ${record.partSize}',
        );
      }
    }
    if (size != record.size) {
      throw CorruptedObjectError(
        key,
        cause: 'the parts hold $size bytes, the record says ${record.size}',
      );
    }
  }

  void _expectChecksum(String key, String kept, int actual) {
    if (Crc32.text(actual) == kept) return;
    throw CorruptedObjectError(key, cause: crcMismatchCause(actual, kept));
  }

  /// What `IndexedDbStore.read` does.
  Future<Uint8List> read(String key) async {
    _connection.checkNotDisposed();
    await _older.ensure(key);
    return _transactions.read(key, () async {
      for (var attempt = 0; attempt < 4; attempt++) {
        final found = await _records.find(key);
        final rec = found.current?.whole;
        final rung = _older.engine;
        if (rec == null) {
          final info = found.old?.whole;
          if (rung != null && info != null) {
            try {
              return await rung.readWhole(key);
            } on ObjectNotFoundError {
              continue;
            }
          }
          throw ObjectNotFoundError(key);
        }
        final v = await pin(key);
        try {
          final kept = _verifyReads ? v.record.crc32 : null;
          final crc = Crc32();
          final parts = <Uint8List>[];
          for (var i = 0; i < v.parts.length; i++) {
            final part = await v.part(i);
            if (kept != null) await addInTurns(crc, part);
            parts.add(part);
          }
          if (kept != null) _expectChecksum(key, kept, crc.value);
          return await joinInTurns(parts);
        } finally {
          await v.release();
        }
      }
      throw ObjectNotFoundError(key);
    });
  }

  /// What `IndexedDbStore.readStream` does.
  Stream<List<int>> readStream(String key) async* {
    _connection.checkNotDisposed();
    await _older.ensure(key);
    for (var attempt = 0; attempt < 4; attempt++) {
      final found = await _transactions.read(key, () => _records.find(key));
      final rec = found.current?.whole;
      final rung = _older.engine;
      if (rec == null) {
        final info = found.old?.whole;
        if (rung != null && info != null) {
          final OldRead read;
          try {
            read = await rung.openRead(key);
          } on ObjectNotFoundError {
            continue;
          }
          try {
            for (var offset = 0; ;) {
              final bytes = await read.part(offset, bodyPartSize);
              if (bytes.isEmpty) break;
              offset += bytes.length;
              yield bytes;
            }
          } finally {
            await read.close();
          }
          return;
        }
        throw ObjectNotFoundError(key);
      }
      final v = await pin(key);
      try {
        final crc = _verifyReads && v.record.crc32 != null ? Crc32() : null;
        for (var i = 0; i < v.parts.length; i++) {
          final blob = v.parts[i].blob;
          if (blob == null || !v.blobsAreKept) {
            final bytes = await _transactions.read(key, () => v.part(i));
            if (crc != null) await addInTurns(crc, bytes);
            yield bytes;
            continue;
          }
          final JSObject reader = blob.stream().getReader();
          while (true) {
            // A part's bytes may go with its database while the stream reads.
            final result = await _transactions.read(
              key,
              () => reader.callMethod<JSPromise<JSObject>>('read'.toJS).toDart,
            );
            if (result.getProperty<JSBoolean>('done'.toJS).toDart) break;
            final bytes =
                (result.getProperty<JSAny?>('value'.toJS)! as JSUint8Array)
                    .toDart;
            if (crc != null) await addInTurns(crc, bytes);
            yield bytes;
          }
        }
        if (crc != null) {
          _expectChecksum(key, v.record.crc32!, crc.value);
        }
      } finally {
        await v.release();
      }
      return;
    }
    throw ObjectNotFoundError(key);
  }

  /// What `IndexedDbStore.readRange` does.
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    _connection.checkNotDisposed();
    await _older.ensure(key);
    return _transactions.read(key, () async {
      for (var attempt = 0; attempt < 4; attempt++) {
        final found = await _records.find(key);
        final rec = found.current?.whole;
        final rung = _older.engine;
        if (rec == null) {
          if (rung != null && found.old?.whole != null) {
            if (length <= 0) return Uint8List(0);
            try {
              return await rung.readRange(key, start: start, length: length);
            } on ObjectNotFoundError {
              continue;
            }
          }
          throw ObjectNotFoundError(key);
        }
        final v = await pin(key);
        try {
          final size = v.record.size;
          final end = min(start + length, size);
          if (start >= size || end <= start) return Uint8List(0);
          final builder = BytesBuilder(copy: false);
          for (final piece in await v.pieces(start, end)) {
            builder.add(piece);
          }
          return builder.takeBytes();
        } finally {
          await v.release();
        }
      }
      throw ObjectNotFoundError(key);
    });
  }

  /// What `IndexedDbStore.head` does.
  Future<ObjectInfo?> head(String key) async {
    _connection.checkNotDisposed();
    await _older.ensure(key);
    return _transactions.read(key, () async {
      final found = await _records.find(key);
      final current = found.current;
      if (current != null) return _rows.infoOf(current.whole);
      return found.old?.whole;
    });
  }

  /// What `IndexedDbStore.exists` does.
  Future<bool> exists(String key) async {
    _connection.checkNotDisposed();
    await _older.ensure(key);
    return _transactions.read(key, () async {
      final db = await _connection.open(key);
      final store = transactionOn(
        db,
        indexedDbObjectsStore.toJS,
        'readonly',
      ).objectStore(indexedDbObjectsStore);
      final result = await readRequest(store.count(key.toJS), key);
      final found =
          wholeNumberOf(result?.dartify()) ?? (result! as JSNumber).toDartInt;
      if (found > 0) return true;
      final rung = _older.engine;
      if (rung == null) return false;
      if (await rung.recordOf(key) != null) return true;
      return (await _records.find(key)).current != null;
    });
  }

  /// What `IndexedDbStore.verify` does.
  Future<VerifyOutcome> verify(String key) async {
    _connection.checkNotDisposed();
    await _older.ensure(key);
    return _transactions.read(key, () async {
      final found = await _records.find(key);
      final rec = found.current?.whole;
      if (rec == null) {
        if (found.old?.whole != null) return VerifyOutcome.noChecksum;
        throw ObjectNotFoundError(key);
      }
      if (rec.crc32 == null) return VerifyOutcome.noChecksum;
      await debugBeforeVerifyPin?.call();
      final v = await pin(key);
      try {
        // The checksum of the version the parts are of: a write may have landed
        // since the lookup.
        final kept = v.record.crc32;
        if (kept == null) return VerifyOutcome.noChecksum;
        final crc = Crc32();
        for (var i = 0; i < v.parts.length; i++) {
          await addInTurns(crc, await v.part(i));
        }
        _expectChecksum(key, kept, crc.value);
        return VerifyOutcome.verified;
      } finally {
        await v.release();
      }
    });
  }

  Future<bool> _tryMoveNow(String key, OldObjectsEngine rung) async {
    try {
      return (await rung.moveNow(key, waitForLease: true)) == OldMove.moved;
    } on StorageFullError {
      return false;
    } on PreconditionFailedError {
      return false;
    }
  }

  /// What `IndexedDbStore.materializeKey` does.
  Future<MaterializedUri> materializeKey(String key) async {
    _connection.checkNotDisposed();
    await _older.ensure(key);
    return _transactions.read(key, () async {
      final rung = _older.engine;
      final rec = await _records.read(key);
      if (rec == null && rung != null) {
        final info = (await rung.recordOf(key))?.whole;
        if (info != null) {
          final moved = await _tryMoveNow(key, rung);
          if (!moved) {
            final Uint8List bytes;
            try {
              bytes = await rung.readWhole(key);
            } on ObjectNotFoundError {
              // Moved under the read: a new lookup finds it in the current
              // store.
              return materializeKey(key);
            }
            final blob = info.contentType != null
                ? web.Blob(
                    <web.BlobPart>[bytes.toJS].toJS,
                    web.BlobPropertyBag(type: info.contentType!),
                  )
                : web.Blob(<web.BlobPart>[bytes.toJS].toJS);
            final url = web.URL.createObjectURL(blob);
            return MaterializedUri(
              uri: Uri.parse(url),
              key: key,
              isSnapshot: true,
              dispose: () async {
                web.URL.revokeObjectURL(url);
              },
            );
          }
        }
      }
      final v = await pin(key);
      try {
        final blob = v.record.contentType != null
            ? web.Blob(
                <web.BlobPart>[for (final part in v.parts) part.blobPart].toJS,
                web.BlobPropertyBag(type: v.record.contentType!),
              )
            : web.Blob(
                <web.BlobPart>[for (final part in v.parts) part.blobPart].toJS,
              );
        final url = web.URL.createObjectURL(blob);
        var released = false;
        return MaterializedUri(
          uri: Uri.parse(url),
          key: key,
          isSnapshot: true,
          dispose: () async {
            if (released) return;
            released = true;
            web.URL.revokeObjectURL(url);
            await v.release();
          },
        );
      } catch (error, stack) {
        await v.release();
        Error.throwWithStackTrace(error, stack);
      }
    });
  }
}
