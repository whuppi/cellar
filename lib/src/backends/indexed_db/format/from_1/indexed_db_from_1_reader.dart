// This file reads one released format. Its fixtures prove it; a change must
// keep every fixture of its format passing.
/// The frozen reader of the 1.0.0 IndexedDB layout: one row of `files` per
/// object, or a `<key>__manifest` row naming `<key>__g<G>__c<i>` chunk rows.
/// It only answers about that layout; the engine serves and moves.
///
/// Retirement: never (a store any released version wrote opens in every
/// later version).
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/format/from_1/indexed_db_from_1_records.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_ranges.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/contract/errors.dart'
    show CorruptedObjectError, ObjectNotFoundError;
import 'package:web/web.dart' as web;

import 'indexed_db_from_1_names.dart';

final RegExp _chunkKey = RegExp(indexedDbFrom1ChunkKeyPattern);

/// The frozen reader of the 1.0.0 `files` layout.
final class IndexedDbFrom1Reader implements OldObjectReader {
  /// The reader is stateless; one instance serves every open.
  const IndexedDbFrom1Reader();

  @override
  int get format => 1;

  @override
  List<String> get spaces => const [indexedDbFrom1FilesStore];

  @override
  Future<bool> holdsAny(web.IDBDatabase db) async {
    final tx = transactionOn(db, indexedDbFrom1FilesStore.toJS, 'readonly');
    final count = await _one(tx.objectStore(indexedDbFrom1FilesStore).count());
    final files =
        wholeNumberOf(count?.dartify()) ?? (count! as JSNumber).toDartInt;
    return files > 0;
  }

  @override
  void findIn(OldTx tx, String key, void Function(OldObject? object) then) {
    final store = tx.store(indexedDbFrom1FilesStore);
    tx.read(store.get(manifestKey(key).toJS), (raw) {
      if (raw != null && isManifestShape(raw)) {
        then(parseOld(key, raw).object());
        return;
      }
      tx.read(store.get(key.toJS), (row) {
        if (row != null && isPlainShape(row)) {
          then(parsePlain(key, row).object());
          return;
        }
        then(null);
      });
    });
  }

  @override
  void firstUnderIn(OldTx tx, String prefix, void Function(String? key) then) {
    final range = keysUnder(prefix);
    tx.read(tx.store(indexedDbFrom1FilesStore).openCursor(range), (cursor) {
      if (cursor == null) {
        then(null);
        return;
      }
      final c = cursor as web.IDBCursorWithValue;
      final recordKey = (c.key! as JSString).toDart;
      final value = c.value!;
      if (!_chunkKey.hasMatch(recordKey)) {
        if (isManifestShape(value) &&
            recordKey.endsWith(indexedDbFrom1ManifestSuffix)) {
          then(
            recordKey.substring(
              0,
              recordKey.length - indexedDbFrom1ManifestSuffix.length,
            ),
          );
          return;
        }
        if (isPlainShape(value)) {
          then(recordKey);
          return;
        }
      }
      c.continue_();
    });
  }

  @override
  Future<({List<OldObject> objects, String? next})> listUnder(
    web.IDBDatabase db,
    String prefix, {
    String? after,
    required int limit,
  }) async {
    final tx = transactionOn(db, indexedDbFrom1FilesStore.toJS, 'readonly');
    final range = keysUnder(prefix, after: after);
    final request = tx.objectStore(indexedDbFrom1FilesStore).openCursor(range);
    final done = Completer<({List<OldObject> objects, String? next})>();
    final objects = <OldObject>[];
    request.onsuccess = ((web.Event _) {
      final cursor = request.result;
      if (cursor == null) {
        if (!done.isCompleted) done.complete((objects: objects, next: null));
        return;
      }
      final c = cursor as web.IDBCursorWithValue;
      final recordKey = (c.key! as JSString).toDart;
      final value = c.value!;
      if (!_chunkKey.hasMatch(recordKey)) {
        OldObject? found;
        if (isManifestShape(value) &&
            recordKey.endsWith(indexedDbFrom1ManifestSuffix)) {
          final objectKey = recordKey.substring(
            0,
            recordKey.length - indexedDbFrom1ManifestSuffix.length,
          );
          found = parseOld(objectKey, value).object();
        } else if (isPlainShape(value)) {
          found = parsePlain(recordKey, value).object();
        }
        if (found != null) {
          objects.add(found);
          if (objects.length >= limit) {
            if (!done.isCompleted) {
              done.complete((objects: objects, next: recordKey));
            }
            return;
          }
        }
      }
      c.continue_();
    }).toJS;
    request.onerror = ((web.Event _) {
      if (!done.isCompleted) {
        done.completeError(StateError('the old listing failed'));
      }
    }).toJS;
    return done.future;
  }

  /// A listing's scan: the key cursor walks the record keys, a chunk-shaped
  /// key is skipped without its value, and every other record is read once.
  /// The objects are kept in record order, and only those whose key sorts
  /// after [after] count toward [limit].
  @override
  void scanIn(
    OldTx tx,
    String prefix, {
    String? after,
    required int limit,
    required void Function(List<OldObject> objects) then,
  }) {
    final store = tx.store(indexedDbFrom1FilesStore);
    final objects = <OldObject>[];
    tx.read(store.openKeyCursor(keysUnder(prefix, after: after)), (cursor) {
      if (cursor == null) {
        then(objects);
        return;
      }
      final c = cursor as web.IDBCursor;
      final recordKey = (c.key! as JSString).toDart;
      if (_chunkKey.hasMatch(recordKey)) {
        c.continue_();
        return;
      }
      tx.read(store.get(recordKey.toJS), (value) {
        final found = _listedAt(recordKey, value);
        if (found != null &&
            (after == null || found.key.compareTo(after) > 0)) {
          objects.add(found);
          if (objects.length == limit) {
            then(objects);
            return;
          }
        }
        c.continue_();
      });
    });
  }

  /// The object a listing answers for the record [key] of [value], or null
  /// when the record is no object of this layout.
  OldObject? _listedAt(String key, JSAny? value) {
    if (value == null) return null;
    if (isManifestShape(value) && key.endsWith(indexedDbFrom1ManifestSuffix)) {
      return parseOld(
        key.substring(0, key.length - indexedDbFrom1ManifestSuffix.length),
        value,
      ).object();
    }
    if (isPlainShape(value)) return parsePlain(key, value).object();
    return null;
  }

  /// The object a listing's probe finds at [key]: a manifest, or a plain
  /// record whose key is not chunk-shaped. The chunk-shaped rule is the scan's
  /// own, so a probe never answers for a record the scan skips (see
  /// [scanIn]). A read of such a key still answers from [findIn].
  @override
  void probeIn(OldTx tx, String key, void Function(OldObject? object) then) {
    final store = tx.store(indexedDbFrom1FilesStore);
    tx.read(store.get(manifestKey(key).toJS), (raw) {
      if (raw != null && isManifestShape(raw)) {
        then(parseOld(key, raw).object());
        return;
      }
      if (_chunkKey.hasMatch(key)) {
        then(null);
        return;
      }
      tx.read(store.get(key.toJS), (row) => then(_listedAt(key, row)));
    });
  }

  @override
  Stream<Uint8List> body(
    web.IDBDatabase db,
    OldObject object, {
    int start = 0,
    int? end,
  }) async* {
    final whole = start == 0 && end == null;
    final stop = min(end ?? object.size, object.size);
    if (object.proof.startsWith('p|')) {
      final tx = transactionOn(db, indexedDbFrom1FilesStore.toJS, 'readonly');
      final raw = await _one(
        tx.objectStore(indexedDbFrom1FilesStore).get(object.key.toJS),
      );
      if (raw == null || !isPlainShape(raw)) {
        throw ObjectNotFoundError(object.key);
      }
      final rec = parsePlain(object.key, raw);
      if (rec.signature != object.proof) {
        throw ObjectNotFoundError(object.key);
      }
      final bytes = rec.body!;
      if (whole) {
        _checkCrc(object.key, rec.crc32, From1Crc32.of(bytes));
        yield bytes;
        return;
      }
      if (start >= bytes.length || stop <= start) return;
      yield Uint8List.sublistView(bytes, start, min(stop, bytes.length));
      return;
    }

    final manifest = _manifestProof(object);
    if (manifest.chunkCount == 0) {
      if (whole) _checkCrc(object.key, manifest.crc32, 0);
      return;
    }
    final chunkZero = await _readChunk(db, object.key, manifest.generation, 0);
    final chunkSize = chunkZero.length;
    if (whole) {
      final crc = From1Crc32();
      var i = 0;
      while (i < manifest.chunkCount) {
        final bytes = i == 0
            ? chunkZero
            : await _readChunk(db, object.key, manifest.generation, i);
        crc.add(bytes);
        yield bytes;
        if (chunkSize == 0) break;
        i++;
      }
      _checkCrc(object.key, manifest.crc32, crc.value);
      return;
    }
    if (chunkSize == 0 || start >= object.size || stop <= start) return;
    final firstChunk = start ~/ chunkSize;
    final lastChunk = (stop - 1) ~/ chunkSize;
    for (var i = firstChunk; i <= lastChunk; i++) {
      final bytes = i == 0
          ? chunkZero
          : await _readChunk(db, object.key, manifest.generation, i);
      final chunkStart = i * chunkSize;
      final lo = (start > chunkStart ? start : chunkStart) - chunkStart;
      final hi =
          (stop < chunkStart + bytes.length
              ? stop
              : chunkStart + bytes.length) -
          chunkStart;
      if (hi > lo) yield Uint8List.sublistView(bytes, lo, hi);
    }
  }

  @override
  void removeIn(OldTx tx, OldObject object, void Function(bool removed) then) {
    final store = tx.store(indexedDbFrom1FilesStore);
    tx.read(store.get(manifestKey(object.key).toJS), (raw) {
      if (raw != null && isManifestShape(raw)) {
        final rec = parseOld(object.key, raw);
        if (rec.signature != object.proof) {
          then(false);
          return;
        }
        tx.delete(indexedDbFrom1FilesStore, manifestKey(object.key).toJS);
        then(true);
        return;
      }
      tx.read(store.get(object.key.toJS), (row) {
        if (row != null && isPlainShape(row)) {
          final rec = parsePlain(object.key, row);
          if (rec.signature != object.proof) {
            then(false);
            return;
          }
          tx.delete(indexedDbFrom1FilesStore, object.key.toJS);
          then(true);
          return;
        }
        then(false);
      });
    });
  }

  @override
  void reclaim(OldTx tx, OldObject object) {
    _reapChunksIn(tx, object.key, keepNamed: false);
  }

  @override
  void reapIn(OldTx tx, String key) {
    _reapChunksIn(tx, key, keepNamed: true);
  }

  void _reapChunksIn(OldTx tx, String key, {required bool keepNamed}) {
    final store = tx.store(indexedDbFrom1FilesStore);
    tx.read(store.get(manifestKey(key).toJS), (manifestRaw) {
      final manifest = manifestRaw != null && isManifestShape(manifestRaw)
          ? parseOld(key, manifestRaw)
          : null;
      final range = keysUnder('${key}__g');
      tx.read(store.getAllKeys(range), (rawKeys) {
        if (rawKeys == null) return;
        for (final entry in (rawKeys as JSArray<JSAny?>).toDart) {
          final recordKey = (entry! as JSString).toDart;
          final match = _chunkKey.firstMatch(recordKey);
          if (match == null || match.group(1) != key) continue;
          if (keepNamed &&
              manifest != null &&
              int.parse(match.group(2)!) == manifest.generation &&
              int.parse(match.group(3)!) < manifest.chunkCount) {
            continue;
          }
          tx.delete(indexedDbFrom1FilesStore, recordKey.toJS);
        }
      });
    });
  }

  @override
  void removeUnderIn(OldTx tx, String prefix) {
    final range = keysUnder(prefix);
    tx.read(tx.store(indexedDbFrom1FilesStore).openCursor(range), (cursor) {
      if (cursor == null) return;
      final c = cursor as web.IDBCursorWithValue;
      tx.deleteAt(indexedDbFrom1FilesStore, c);
      c.continue_();
    });
  }

  @override
  Future<List<String>> unknownKeys(web.IDBDatabase db) async {
    final tx = transactionOn(db, indexedDbFrom1FilesStore.toJS, 'readonly');
    final request = tx.objectStore(indexedDbFrom1FilesStore).openCursor();
    final done = Completer<List<String>>();
    final out = <String>[];
    request.onsuccess = ((web.Event _) {
      final cursor = request.result;
      if (cursor == null) {
        if (!done.isCompleted) done.complete(out);
        return;
      }
      final c = cursor as web.IDBCursorWithValue;
      final recordKey = (c.key! as JSString).toDart;
      final value = c.value!;
      final known =
          _chunkKey.hasMatch(recordKey) ||
          (isManifestShape(value) &&
              recordKey.endsWith(indexedDbFrom1ManifestSuffix)) ||
          isPlainShape(value);
      if (!known) out.add(recordKey);
      c.continue_();
    }).toJS;
    request.onerror = ((web.Event _) {
      if (!done.isCompleted) {
        done.completeError(StateError('the old listing failed'));
      }
    }).toJS;
    return done.future;
  }

  Future<Uint8List> _readChunk(
    web.IDBDatabase db,
    String key,
    int generation,
    int index,
  ) async {
    final tx = transactionOn(db, indexedDbFrom1FilesStore.toJS, 'readonly');
    final raw = await _one(
      tx
          .objectStore(indexedDbFrom1FilesStore)
          .get(chunkKeyOf(key, generation, index).toJS),
    );
    if (raw == null) {
      throw CorruptedObjectError(
        key,
        cause: 'Missing chunk $index referenced by manifest',
      );
    }
    return bodyOf(key, raw);
  }
}

({int generation, int chunkCount, String? crc32}) _manifestProof(
  OldObject object,
) {
  final parts = object.proof.split('|');
  if (parts.length < 5) {
    throw StateError('manifest proof has no generation and chunk count');
  }
  final crc = parts[4];
  return (
    generation: int.parse(parts[1]),
    chunkCount: int.parse(parts[2]),
    crc32: crc.isNotEmpty && from1CrcText.hasMatch(crc) ? crc : null,
  );
}

void _checkCrc(String key, String? kept, int actual) {
  if (kept == null || From1Crc32.text(actual) == kept) return;
  throw CorruptedObjectError(
    key,
    cause:
        'the stored bytes have CRC-32 ${From1Crc32.text(actual)}, but the checksum '
        'kept with the object is $kept',
  );
}

Future<JSAny?> _one(web.IDBRequest request) {
  final done = Completer<JSAny?>();
  request.onsuccess = ((web.Event _) {
    if (!done.isCompleted) done.complete(request.result);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(StateError('request failed'));
  }).toJS;
  return done.future;
}
