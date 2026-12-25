import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/backends/part_store/spec_checked_part_store.dart';
import 'package:cellar/src/backends/part_store/store/generation_holds.dart';
import 'package:cellar/src/backends/part_store/store/part_records.dart';
import 'package:cellar/src/backends/part_store/store/store_mark.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/rules/error_rekeying.dart';

/// The bytes part [index] of [rec] must hold: a full part, or the rest of the
/// body in the last part.
int _partLength(StoredPartRecord rec, int index) {
  final rest = rec.size - index * rec.partSize;
  return rest < rec.partSize ? rest : rec.partSize;
}

/// Reads an object under a hold of its generation.
final class PartReads {
  /// Made once by the backend, after the parts it works with.
  PartReads({
    required this._holds,
    required this._mark,
    required this._records,
    required this._store,
    required this.checkNotDisposed,
    required this.verifyReads,
  });
  final GenerationHolds _holds;
  final StoreMark _mark;
  final PartRecords _records;
  final SpecCheckedPartStore _store;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;

  /// Whether a whole read is checked against the checksum of the object.
  final bool verifyReads;

  /// One part of the body of a record, checked against its size.
  Future<Uint8List> readPart(
    String key,
    StoredPartRecord rec,
    int index,
  ) async {
    final Uint8List? bytes;
    try {
      bytes = await _store.readPart(rec.generation, index);
    } on StorageError catch (error) {
      throw rekeyed(error, key);
    }
    if (bytes != null) {
      final expected = _partLength(rec, index);
      if (bytes.length != expected) {
        throw CorruptedObjectError(
          key,
          cause:
              'part $index has ${bytes.length} bytes, the record says $expected',
        );
      }
      return bytes;
    }
    final now = await _records.read(key);
    if (now == null || now.generation != rec.generation) {
      throw ObjectNotFoundError(key);
    }
    throw CorruptedObjectError(
      key,
      cause: 'Missing part $index referenced by record',
    );
  }

  void _expectChecksum(String key, int kept, int actual) {
    if (actual == kept) return;
    throw CorruptedObjectError(
      key,
      cause:
          'the stored bytes have CRC-32 ${Crc32.text(actual)}, but the '
          'checksum kept with the object is ${Crc32.text(kept)}',
    );
  }

  /// What `PartStoreBackend.read` does.
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    await _mark.checkRead();
    final held = await _holds.holdRecord(key);
    try {
      final rec = held.rec;
      final builder = BytesBuilder(copy: false);
      for (var i = 0; i < rec.partCount; i++) {
        builder.add(await readPart(key, rec, i));
      }
      final bytes = builder.takeBytes();
      final kept = rec.crc32;
      if (verifyReads && kept != null) {
        _expectChecksum(key, kept, Crc32.of(bytes));
      }
      return bytes;
    } finally {
      await held.release();
    }
  }

  /// What `PartStoreBackend.readStream` does.
  Stream<List<int>> readStream(String key) async* {
    checkNotDisposed();
    await _mark.checkRead();
    final held = await _holds.holdRecord(key);
    try {
      final rec = held.rec;
      final kept = verifyReads ? rec.crc32 : null;
      final crc = kept == null ? null : Crc32();
      for (var i = 0; i < rec.partCount; i++) {
        final part = await readPart(key, rec, i);
        crc?.add(part);
        yield part;
      }
      if (kept != null) _expectChecksum(key, kept, crc!.value);
    } finally {
      await held.release();
    }
  }

  /// What `PartStoreBackend.readRange` does.
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    await _mark.checkRead();
    final held = await _holds.holdRecord(key);
    try {
      final rec = held.rec;
      final end = (start + length).clamp(0, rec.size);
      if (end <= start) return Uint8List(0);
      final firstPart = start ~/ rec.partSize;
      final lastPart = (end - 1) ~/ rec.partSize;
      final builder = BytesBuilder(copy: false);
      for (var i = firstPart; i <= lastPart; i++) {
        final part = await readPart(key, rec, i);
        final partStart = i * rec.partSize;
        final sliceStart = start > partStart ? start - partStart : 0;
        final sliceEnd = end < partStart + part.length
            ? end - partStart
            : part.length;
        if (sliceEnd > sliceStart) {
          builder.add(part.sublist(sliceStart, sliceEnd));
        }
      }
      return builder.takeBytes();
    } finally {
      await held.release();
    }
  }

  /// What `PartStoreBackend.verify` does.
  Future<VerifyOutcome> verify(String key) async {
    checkNotDisposed();
    await _mark.checkRead();
    final held = await _holds.holdRecord(key);
    try {
      final rec = held.rec;
      final kept = rec.crc32;
      if (kept == null) return VerifyOutcome.noChecksum;
      final crc = Crc32();
      for (var i = 0; i < rec.partCount; i++) {
        crc.add(await readPart(key, rec, i));
      }
      _expectChecksum(key, kept, crc.value);
      return VerifyOutcome.verified;
    } finally {
      await held.release();
    }
  }

  /// What `PartStoreBackend.head` does.
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    await _mark.checkRead();
    final rec = await _records.read(key);
    if (rec == null) return null;
    return _records.info(key, rec);
  }

  /// What `PartStoreBackend.exists` does.
  Future<bool> exists(String key) async {
    checkNotDisposed();
    await _mark.checkRead();
    try {
      return await _store.readRecord(key) != null;
    } on StorageError catch (error) {
      throw rekeyed(error, key);
    }
  }
}
