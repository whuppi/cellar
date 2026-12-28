import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/backends/part_store/spec_checked_part_store.dart';
import 'package:cellar/src/backends/part_store/store/generation_holds.dart';
import 'package:cellar/src/backends/part_store/store/part_records.dart';
import 'package:cellar/src/backends/part_store/store/store_mark.dart';
import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/foundation/bytes_in_turns.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/rules/error_rekeying.dart';

/// Writes an object: its parts, then the record that names them.
final class PartWrites {
  /// Made once by the backend, after the parts it works with.
  PartWrites({
    required this._holds,
    required this._mark,
    required this._records,
    required this.checkNotDisposed,
    required this.checksum,
    required this.partSize,
    required this._queue,
    required this._store,
    required this._reports,
    required this._conditional,
  });
  final GenerationHolds _holds;
  final StoreMark _mark;
  final PartRecords _records;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;

  /// Whether every object is stored with the CRC-32 of its body.
  final bool checksum;

  /// The bytes of one part.
  final int partSize;
  final KeyQueue _queue;
  final SpecCheckedPartStore _store;
  final StoredBytesEmitter _reports;
  final bool _conditional;

  /// What `PartStoreBackend.write` does.
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    _records.checkWriteConditions(key, options);
    _records.checkProjectedRecord(key, options.contentType, options.metadata);
    final leave = await _mark.mayChange(create: true);
    final crc = checksum ? Crc32() : null;
    await writeChunkedStream(
      leave,
      key,
      contentType: options.contentType,
      metadata: options.metadata,
      agedFrom: options.agedFrom,
      ifAbsent: options.ifAbsent,
      ifMatch: options.ifMatch,
      fill: (token, put) async {
        var count = 0;
        for (var offset = 0; offset < bytes.length; offset += partSize) {
          final end = offset + partSize > bytes.length
              ? bytes.length
              : offset + partSize;
          // The sum has to be of what the store is given, and the caller may
          // change its own list meanwhile: a part that is summed is a copy.
          await put(
            count,
            crc == null
                ? Uint8List.sublistView(bytes, offset, end)
                : await copyInTurns(bytes, offset, end, crc),
          );
          count++;
        }
        return (partCount: count, size: bytes.length, crc32: crc?.value);
      },
    );
  }

  /// What `PartStoreBackend.writeStream` does.
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    _records.checkWriteConditions(key, options);
    _records.checkProjectedRecord(key, options.contentType, options.metadata);
    final leave = await _mark.mayChange(create: true);
    await writeChunkedStream(
      leave,
      key,
      contentType: options.contentType,
      metadata: options.metadata,
      agedFrom: options.agedFrom,
      ifAbsent: options.ifAbsent,
      ifMatch: options.ifMatch,
      fill: (token, put) async {
        var index = 0;
        var totalSize = 0;
        final crc = checksum ? Crc32() : null;
        var pieces = <Uint8List>[];
        var fill = 0;

        Future<void> flush() async {
          if (fill == 0) return;
          await put(index, await joinInTurns(pieces));
          index++;
          pieces = [];
          fill = 0;
        }

        await for (final chunk in byteStream) {
          var offset = 0;
          while (offset < chunk.length) {
            final remaining = partSize - fill;
            final take = (chunk.length - offset) < remaining
                ? chunk.length - offset
                : remaining;
            pieces.add(await copyInTurns(chunk, offset, offset + take, crc));
            fill += take;
            offset += take;
            totalSize += take;
            if (fill == partSize) await flush();
          }
          tell(() => options.onProgress?.call(totalSize, null));
        }
        await flush();
        return (partCount: index, size: totalSize, crc32: crc?.value);
      },
    );
  }

  /// Writes a body part by part under a new generation, then the record.
  ///
  /// A store can fail a record write that took effect: the answer was lost, or
  /// the store's own retry met what its first attempt wrote. So the record is
  /// read again after every failure. A generation belongs to one fill, so a
  /// record that names this one is this write's commit. The parts are deleted
  /// only when the write did not land; when that cannot be told they are left
  /// to the sweep, which never removes a generation that a record names.
  Future<void> writeChunkedStream(
    MayChange leave,
    String key, {
    required Future<({int partCount, int size, int? crc32})> Function(
      String token,
      Future<void> Function(int index, Uint8List bytes) put,
    )
    fill,
    required String? contentType,
    required Map<String, String> metadata,
    DateTime? agedFrom,
    bool ifAbsent = false,
    String? ifMatch,
    int? recordPartSize,
  }) async {
    if (ifAbsent || ifMatch != null) {
      _records.checkCaller(
        key,
        await _records.standing(key),
        ifAbsent: ifAbsent,
        ifMatch: ifMatch,
      );
    }
    await _records.requireFreeKey(key);
    final (token: token, release: release) = await _queue.run(
      key,
      () => _holds.holdFill(key),
    );
    var keepParts = false;
    try {
      final written = await fill(token, (index, bytes) async {
        try {
          await _store.putPart(leave, token, index, bytes);
        } on StorageError catch (error) {
          throw rekeyed(error, key);
        }
      });
      await _queue.run(key, () async {
        var replaced = await _records.standing(key);
        for (var round = 0; round < 32; round++) {
          _records.checkCaller(
            key,
            replaced,
            ifAbsent: ifAbsent,
            ifMatch: ifMatch,
          );
          final bytes = _records.newRecord(
            key,
            generation: token,
            partCount: written.partCount,
            recordPartSize: recordPartSize ?? partSize,
            size: written.size,
            contentType: contentType,
            metadata: metadata,
            writtenAt: systemClock.now().toUtc(),
            agedFrom: agedFrom,
            crc32: written.crc32,
          );
          await _requireParts(key, token, written.partCount);
          final before = replaced?.size ?? 0;
          _reports.changing(key, before: before);
          try {
            if (_conditional) {
              await _store.writeRecord(
                leave,
                key,
                bytes,
                ifMatch: replaced?.storeRev,
                ifAbsent: replaced == null,
              );
            } else {
              await _store.writeRecord(leave, key, bytes);
            }
          } on Object catch (error, stack) {
            final StandingPartRecord? now;
            try {
              now = await _records.standing(key);
            } on Object {
              keepParts = true;
              _reports.unknown(key);
              Error.throwWithStackTrace(_named(error, key), stack);
            }
            if (now?.generation != token) {
              final lostRace =
                  error is PreconditionFailedError && error.key == key;
              if (lostRace || now?.rev == replaced?.rev) {
                _reports.changed(key, before: before, after: before);
              } else {
                // Another writer has changed the key since, perhaps after this
                // write landed: a move of it would name these parts elsewhere.
                keepParts = true;
                _reports.unknown(key);
              }
              if (!lostRace) {
                Error.throwWithStackTrace(_named(error, key), stack);
              }
              replaced = now;
              continue;
            }
          }
          keepParts = true;
          _reports.changed(key, before: before, after: written.size);
          await _holds.afterSwapRemove(
            leave,
            key,
            replaced?.readable,
            keep: token,
          );
          return;
        }
        throw WriteBusyError(key, cause: 'the object kept changing');
      });
    } finally {
      if (!keepParts) {
        try {
          await _store.deleteParts(leave, token);
        } on Object {
          // Garbage, removed by the sweep.
        }
      }
      await release();
    }
  }

  /// Refuses to commit [generation] once its parts were removed. Over a store
  /// without holds, another instance's clear, or its sweep by another clock, can
  /// remove them. A removal takes every part, so one byte of the first answers for
  /// all that were there. An object of one part puts it just before the commit, so a
  /// read of it would prove nothing more.
  Future<void> _requireParts(
    String key,
    String generation,
    int partCount,
  ) async {
    if (partCount < 2 || _store.capabilities.holds != null) return;
    try {
      if (await _store.readPart(generation, 0, length: 1) != null) return;
    } on StorageError catch (error) {
      throw rekeyed(error, key);
    }
    throw WriteError(
      key,
      cause: 'the parts of the object were removed before it was committed',
    );
  }

  /// [error] under [key] when it is a store's error, else [error] itself.
  static Object _named(Object error, String key) =>
      error is StorageError ? rekeyed(error, key) : error;
}
