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

import 'package:cellar/src/backends/indexed_db/format/indexed_db_ranges.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/contract/errors.dart'
    show CorruptedObjectError, ObjectNotFoundError;
import 'package:web/web.dart' as web;

import 'indexed_db_from_1_names.dart';

final RegExp _chunkKey = RegExp(indexedDbFrom1ChunkKeyPattern);
final RegExp _crcText = RegExp(indexedDbFrom1CrcPattern);

const Set<String> _layerNames = {
  indexedDbFrom1GenerationField,
  indexedDbFrom1ChunkCountField,
  indexedDbFrom1TotalSizeField,
  indexedDbFrom1CrcField,
};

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
        _wholeNumberOf(count?.dartify()) ?? (count! as JSNumber).toDartInt;
    return files > 0;
  }

  @override
  void findIn(OldTx tx, String key, void Function(OldObject? object) then) {
    final store = tx.store(indexedDbFrom1FilesStore);
    tx.read(store.get(_manifestKey(key).toJS), (raw) {
      if (raw != null && _isManifestShape(raw)) {
        then(_parseOld(key, raw).object());
        return;
      }
      tx.read(store.get(key.toJS), (row) {
        if (row != null && _isPlainShape(row)) {
          then(_parsePlain(key, row).object());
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
        if (_isManifestShape(value) &&
            recordKey.endsWith(indexedDbFrom1ManifestSuffix)) {
          then(
            recordKey.substring(
              0,
              recordKey.length - indexedDbFrom1ManifestSuffix.length,
            ),
          );
          return;
        }
        if (_isPlainShape(value)) {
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
        if (_isManifestShape(value) &&
            recordKey.endsWith(indexedDbFrom1ManifestSuffix)) {
          final objectKey = recordKey.substring(
            0,
            recordKey.length - indexedDbFrom1ManifestSuffix.length,
          );
          found = _parseOld(objectKey, value).object();
        } else if (_isPlainShape(value)) {
          found = _parsePlain(recordKey, value).object();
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
    if (_isManifestShape(value) && key.endsWith(indexedDbFrom1ManifestSuffix)) {
      return _parseOld(
        key.substring(0, key.length - indexedDbFrom1ManifestSuffix.length),
        value,
      ).object();
    }
    if (_isPlainShape(value)) return _parsePlain(key, value).object();
    return null;
  }

  /// The object a listing's probe finds at [key]: a manifest, or a plain
  /// record whose key is not chunk-shaped. The chunk-shaped rule is the scan's
  /// own, so a probe never answers for a record the scan skips (see
  /// [scanIn]). A read of such a key still answers from [findIn].
  @override
  void probeIn(OldTx tx, String key, void Function(OldObject? object) then) {
    final store = tx.store(indexedDbFrom1FilesStore);
    tx.read(store.get(_manifestKey(key).toJS), (raw) {
      if (raw != null && _isManifestShape(raw)) {
        then(_parseOld(key, raw).object());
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
      if (raw == null || !_isPlainShape(raw)) {
        throw ObjectNotFoundError(object.key);
      }
      final rec = _parsePlain(object.key, raw);
      if (rec.signature != object.proof) {
        throw ObjectNotFoundError(object.key);
      }
      final bytes = rec.body!;
      if (whole) {
        _checkCrc(object.key, rec.crc32, _Crc32.of(bytes));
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
      final crc = _Crc32();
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
    tx.read(store.get(_manifestKey(object.key).toJS), (raw) {
      if (raw != null && _isManifestShape(raw)) {
        final rec = _parseOld(object.key, raw);
        if (rec.signature != object.proof) {
          then(false);
          return;
        }
        tx.delete(indexedDbFrom1FilesStore, _manifestKey(object.key).toJS);
        then(true);
        return;
      }
      tx.read(store.get(object.key.toJS), (row) {
        if (row != null && _isPlainShape(row)) {
          final rec = _parsePlain(object.key, row);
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
    tx.read(store.get(_manifestKey(key).toJS), (manifestRaw) {
      final manifest = manifestRaw != null && _isManifestShape(manifestRaw)
          ? _parseOld(key, manifestRaw)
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
          (_isManifestShape(value) &&
              recordKey.endsWith(indexedDbFrom1ManifestSuffix)) ||
          _isPlainShape(value);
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
          .get(_chunkKeyOf(key, generation, index).toJS),
    );
    if (raw == null) {
      throw CorruptedObjectError(
        key,
        cause: 'Missing chunk $index referenced by manifest',
      );
    }
    return _bodyOf(key, raw);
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
    crc32: crc.isNotEmpty && _crcText.hasMatch(crc) ? crc : null,
  );
}

void _checkCrc(String key, String? kept, int actual) {
  if (kept == null || _Crc32.text(actual) == kept) return;
  throw CorruptedObjectError(
    key,
    cause:
        'the stored bytes have CRC-32 ${_Crc32.text(actual)}, but the checksum '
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

final class _From1Record {
  _From1Record({
    required this.key,
    required this.generation,
    required this.chunkCount,
    required this.size,
    required this.contentType,
    required this.metadata,
    required this.writtenAt,
    required this.signature,
    this.crc32,
    this.body,
  });

  final String key;
  final int generation;
  final int chunkCount;
  final int size;
  final String? contentType;
  final Map<String, String> metadata;
  final DateTime writtenAt;
  final String signature;
  final String? crc32;
  final Uint8List? body;

  String get etag => 't${writtenAt.millisecondsSinceEpoch}';

  OldObject object() => OldObject(
    key: key,
    size: size,
    contentType: contentType,
    metadata: metadata,
    writtenAt: writtenAt,
    etag: etag,
    proof: signature,
    lease: '$indexedDbFrom1LeasePrefix$generation:$key',
  );
}

@JS()
extension type _V1Record._(JSObject _) implements JSObject {
  external JSAny? get body;
  external JSAny? get contentType;
  external JSObject? get metadata;
  external JSAny? get writtenAt;
}

Uint8List _bodyOf(String key, JSAny record) {
  final body = (record as _V1Record).body;
  if (body.isA<JSUint8Array>()) return (body! as JSUint8Array).toDart;
  if (body.isA<JSArrayBuffer>()) {
    return (body! as JSArrayBuffer).toDart.asUint8List();
  }
  throw CorruptedObjectError(key, cause: 'Unexpected record body format');
}

_From1Record _parseOld(String key, JSAny raw) {
  final rec = raw as _V1Record;
  final written = rec.writtenAt;
  if (!written.isA<JSNumber>()) {
    throw CorruptedObjectError(
      key,
      cause: 'IndexedDB record missing writtenAt — clear and rewrite.',
    );
  }
  var metadata = const <String, String>{};
  final meta = rec.metadata;
  if (meta != null) {
    final dartMap = meta.dartify();
    if (dartMap is Map) metadata = dartMap.cast<String, String>();
  }
  final generation =
      int.tryParse(metadata[indexedDbFrom1GenerationField] ?? '') ?? 0;
  final chunkCount =
      int.tryParse(metadata[indexedDbFrom1ChunkCountField] ?? '') ?? 0;
  final size = int.tryParse(metadata[indexedDbFrom1TotalSizeField] ?? '') ?? 0;
  final crcRaw = metadata[indexedDbFrom1CrcField];
  final crc32 = crcRaw != null && _crcText.hasMatch(crcRaw) ? crcRaw : null;
  final userMetadata = {
    for (final entry in metadata.entries)
      if (!_layerNames.contains(entry.key)) entry.key: entry.value,
  };
  String? contentType;
  final ct = rec.contentType;
  if (ct.isA<JSString>()) contentType = (ct! as JSString).toDart;
  final writtenMs =
      _wholeNumberOf(written.dartify()) ?? (written! as JSNumber).toDartInt;
  final metaKey = [
    for (final entry in userMetadata.entries)
      '${entry.key}\u0001${entry.value}',
  ]..sort();
  final signature =
      '$writtenMs|$generation|$chunkCount|$size|${crc32 ?? ''}|'
      '${contentType ?? '\u0000'}|${metaKey.join('\u0002')}';
  return _From1Record(
    key: key,
    generation: generation,
    chunkCount: chunkCount,
    size: size,
    contentType: contentType,
    metadata: userMetadata,
    writtenAt: DateTime.fromMillisecondsSinceEpoch(writtenMs, isUtc: true),
    signature: signature,
    crc32: crc32,
  );
}

String _manifestKey(String key) => '$key$indexedDbFrom1ManifestSuffix';
String _chunkKeyOf(String key, int generation, int index) =>
    '${key}__g${generation}__c$index';

Map<String, String> _metadataOf(_V1Record rec) {
  final meta = rec.metadata;
  if (meta == null) return const {};
  final dartMap = meta.dartify();
  return dartMap is Map ? dartMap.cast<String, String>() : const {};
}

bool _isManifestShape(JSAny raw) =>
    raw.isA<JSObject>() &&
    _metadataOf(raw as _V1Record).containsKey(indexedDbFrom1ChunkCountField);

bool _isPlainShape(JSAny raw) {
  if (!raw.isA<JSObject>()) return false;
  final rec = raw as _V1Record;
  if (!rec.writtenAt.isA<JSNumber>()) return false;
  return !_metadataOf(rec).containsKey(indexedDbFrom1ChunkCountField);
}

_From1Record _parsePlain(String key, JSAny raw) {
  final rec = raw as _V1Record;
  final bytes = _bodyOf(key, raw);
  final rawMeta = _metadataOf(rec);
  final crcRaw = rawMeta[indexedDbFrom1CrcField];
  final crc32 = crcRaw != null && _crcText.hasMatch(crcRaw) ? crcRaw : null;
  final metadata = {
    for (final entry in rawMeta.entries)
      if (!_layerNames.contains(entry.key)) entry.key: entry.value,
  };
  String? contentType;
  final ct = rec.contentType;
  if (ct.isA<JSString>()) contentType = (ct! as JSString).toDart;
  final writtenMs =
      _wholeNumberOf(rec.writtenAt.dartify()) ??
      (rec.writtenAt! as JSNumber).toDartInt;
  final metaKey = [
    for (final entry in metadata.entries) '${entry.key}\u0001${entry.value}',
  ]..sort();
  return _From1Record(
    key: key,
    generation: 0,
    chunkCount: 0,
    size: bytes.length,
    contentType: contentType,
    metadata: metadata,
    writtenAt: DateTime.fromMillisecondsSinceEpoch(writtenMs, isUtc: true),
    signature:
        'p|$writtenMs|${bytes.length}|${crc32 ?? ''}|'
        '${contentType ?? '\u0000'}|${metaKey.join('\u0002')}',
    crc32: crc32,
    body: bytes,
  );
}

int? _wholeNumberOf(Object? value) {
  if (value is double) {
    if (!value.isFinite) return null;
    if (value != value.truncateToDouble()) return null;
    if (value.abs() > 9007199254740992.0) return null;
    return value.toInt();
  }
  if (value is int) return value;
  return null;
}

final class _Crc32 {
  static final Uint32List _table = _buildTable();

  static Uint32List _buildTable() {
    final table = Uint32List(256);
    for (var n = 0; n < 256; n++) {
      var c = n;
      for (var k = 0; k < 8; k++) {
        c = c & 1 == 1 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
      }
      table[n] = c;
    }
    return table;
  }

  static String text(int value) => value.toRadixString(16).padLeft(8, '0');

  static int of(List<int> bytes) => (_Crc32()..add(bytes)).value;

  int _state = 0xFFFFFFFF;

  void add(List<int> bytes) {
    var c = _state;
    for (final byte in bytes) {
      c = _table[(c ^ byte) & 0xFF] ^ (c >> 8);
    }
    _state = c;
  }

  int get value => (_state ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
