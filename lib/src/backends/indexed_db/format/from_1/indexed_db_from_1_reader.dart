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
    show CorruptedObjectError, ObjectNotFoundError, ReadError;
import 'package:web/web.dart' as web;

import 'indexed_db_from_1_names.dart';

final RegExp _chunkKey = RegExp(indexedDbFrom1ChunkKeyPattern);

/// Whether [manifest], the manifest row of [owner], makes the chunk at
/// [generation] and [index] a live chunk of that object: the same generation,
/// and more chunks than its index. A live chunk row is no object of its own.
/// A removal record names its chunks as a manifest does: they stay chunks
/// until they are reaped.
bool _namesLiveChunk(String owner, JSAny? manifest, int generation, int index) {
  if (manifest == null || !isManifestShape(manifest)) return false;
  final rec = parseOld(owner, manifest);
  return rec.generation == generation && index < rec.chunkCount;
}

/// Calls [then] with whether [key] is a live chunk row (see [_namesLiveChunk]).
void _isLiveChunkIn(OldTx tx, String key, void Function(bool live) then) {
  final match = _chunkKey.firstMatch(key);
  if (match == null) {
    then(false);
    return;
  }
  final owner = match.group(1)!;
  final generation = int.parse(match.group(2)!);
  final index = int.parse(match.group(3)!);
  _rowIn(tx, indexedDbFrom1FilesStore, manifestKey(owner), (manifest) {
    then(_namesLiveChunk(owner, manifest, generation, index));
  });
}

/// Whether [key] is a live chunk row, read in a transaction of its own.
Future<bool> _isLiveChunkOf(web.IDBDatabase db, String key) async {
  final match = _chunkKey.firstMatch(key);
  if (match == null) return false;
  final owner = match.group(1)!;
  final manifest = await _rowOf(
    db,
    indexedDbFrom1FilesStore,
    manifestKey(owner),
  );
  return _namesLiveChunk(
    owner,
    manifest,
    int.parse(match.group(2)!),
    int.parse(match.group(3)!),
  );
}

/// The rule of the 1.0.0 reader (part 20): a `get` that answers nothing is
/// believed only with a `count` of the same key that answers 0 in the same
/// transaction. A count of 1 asks one more `get`; if that answers nothing too,
/// the read failed and the transaction fails with a [ReadError], so nothing is
/// changed or deleted.
void _rowIn(
  OldTx tx,
  String store,
  String key,
  void Function(JSAny? row) then,
) {
  tx.read(tx.store(store).get(key.toJS), (row) {
    if (row != null) {
      then(row);
      return;
    }
    tx.read(tx.store(store).count(key.toJS), (count) {
      if (_countOf(count) == 0) {
        then(null);
        return;
      }
      tx.read(tx.store(store).get(key.toJS), (again) {
        if (again != null) {
          then(again);
          return;
        }
        tx.fail(_noValue(key));
      });
    });
  });
}

/// The rule of [_rowIn], for a read in a transaction of its own.
Future<JSAny?> _rowOf(web.IDBDatabase db, String store, String key) async {
  final tx = transactionOn(db, store.toJS, 'readonly');
  return _rowFrom(tx.objectStore(store), key);
}

/// The rule of [_rowIn], for a read of [objects], a store of a transaction that
/// only reads.
Future<JSAny?> _rowFrom(web.IDBObjectStore objects, String key) async {
  final row = await _one(objects.get(key.toJS));
  if (row != null) return row;
  if (_countOf(await _one(objects.count(key.toJS))) == 0) return null;
  final again = await _one(objects.get(key.toJS));
  if (again != null) return again;
  throw _noValue(key);
}

int _countOf(JSAny? count) =>
    wholeNumberOf(count?.dartify()) ?? (count! as JSNumber).toDartInt;

ReadError _noValue(String key) =>
    ReadError(key, cause: 'the browser returned no value for a stored row');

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
    _rowIn(tx, indexedDbFrom1FilesStore, manifestKey(key), (raw) {
      final manifest = _manifestAt(key, raw);
      if (manifest != null && !manifest.removed) {
        then(manifest.object());
        return;
      }
      _isLiveChunkIn(tx, key, (live) {
        if (live) {
          then(null);
          return;
        }
        _rowIn(tx, indexedDbFrom1FilesStore, key, (row) {
          if (row != null && isPlainShape(row)) {
            then(parsePlain(key, row).object());
            return;
          }
          then(null);
        });
      });
    });
  }

  @override
  void firstUnderIn(OldTx tx, String prefix, void Function(String? key) then) {
    final store = tx.store(indexedDbFrom1FilesStore);
    tx.read(store.openKeyCursor(keysUnder(prefix)), (cursor) {
      if (cursor == null) {
        then(null);
        return;
      }
      final c = cursor as web.IDBCursor;
      final recordKey = (c.key! as JSString).toDart;
      if (_chunkKey.hasMatch(recordKey)) {
        c.continue_();
        return;
      }
      _rowIn(tx, indexedDbFrom1FilesStore, recordKey, (value) {
        final found = value == null ? null : _objectKeyAt(recordKey, value);
        if (found != null && found.startsWith(prefix)) {
          then(found);
          return;
        }
        c.continue_();
      });
    });
  }

  /// The key of the object that the record [value] at [recordKey] is, or null
  /// when it is none. A plain record's body is not parsed: a damaged one still
  /// stands at its key.
  String? _objectKeyAt(String recordKey, JSAny value) {
    final owner = _ownerOf(recordKey);
    if (owner != null && isManifestShape(value)) {
      return parseOld(owner, value).removed ? null : owner;
    }
    return isPlainShape(value) ? recordKey : null;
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
    final objects = <OldObject>[];
    String? next;
    await _eachRecord(tx.objectStore(indexedDbFrom1FilesStore), range, (
      recordKey,
      value,
    ) {
      final OldObject? found;
      try {
        found = _listedAt(recordKey, value);
      } on CorruptedObjectError {
        // One damaged record does not end the walk; unknownKeys names it.
        return true;
      }
      // A manifest's row can be under a prefix that its object is not.
      if (found == null || !found.key.startsWith(prefix)) return true;
      objects.add(found);
      if (objects.length < limit) return true;
      next = recordKey;
      return false;
    });
    return (objects: objects, next: next);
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
      _rowIn(tx, indexedDbFrom1FilesStore, recordKey, (value) {
        final found = _listedAt(recordKey, value);
        // A manifest's row can be under a prefix that its object is not.
        if (found != null &&
            found.key.startsWith(prefix) &&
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
    final owner = _ownerOf(key);
    if (owner != null && isManifestShape(value)) {
      final manifest = parseOld(owner, value);
      return manifest.removed ? null : manifest.object();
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
    _rowIn(tx, indexedDbFrom1FilesStore, manifestKey(key), (raw) {
      final manifest = _manifestAt(key, raw);
      if (manifest != null && !manifest.removed) {
        then(manifest.object());
        return;
      }
      if (_chunkKey.hasMatch(key)) {
        then(null);
        return;
      }
      _rowIn(
        tx,
        indexedDbFrom1FilesStore,
        key,
        (row) => then(_listedAt(key, row)),
      );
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
      final raw = await _rowOf(db, indexedDbFrom1FilesStore, object.key);
      if (raw == null ||
          !isPlainShape(raw) ||
          await _isLiveChunkOf(db, object.key)) {
        throw ObjectNotFoundError(object.key);
      }
      final rec = parsePlain(object.key, raw);
      if (rec.signature != object.proof) {
        throw ObjectNotFoundError(object.key);
      }
      final bytes = rec.body!;
      if (whole) {
        yield bytes;
        return;
      }
      if (start >= bytes.length || stop <= start) return;
      yield Uint8List.sublistView(bytes, start, min(stop, bytes.length));
      return;
    }

    final manifest = _manifestProof(object);
    if (manifest.chunkCount == 0) return;
    final chunkZero = await _readChunk(db, object.key, manifest.generation, 0);
    final chunkSize = chunkZero.length;
    if (whole) {
      var i = 0;
      while (i < manifest.chunkCount) {
        final bytes = i == 0
            ? chunkZero
            : await _readChunk(db, object.key, manifest.generation, i);
        yield bytes;
        if (chunkSize == 0) break;
        i++;
      }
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
    _rowIn(tx, indexedDbFrom1FilesStore, manifestKey(object.key), (raw) {
      final manifest = _manifestAt(object.key, raw);
      if (manifest != null && !manifest.removed) {
        if (manifest.signature != object.proof) {
          then(false);
          return;
        }
        _removeManifestIn(tx, manifest);
        then(true);
        return;
      }
      _isLiveChunkIn(tx, object.key, (live) {
        if (live) {
          then(false);
          return;
        }
        _rowIn(tx, indexedDbFrom1FilesStore, object.key, (row) {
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
    });
  }

  @override
  void reclaim(OldTx tx, OldObject object) {
    _rowIn(tx, indexedDbFrom1FilesStore, manifestKey(object.key), (raw) {
      final standing = _manifestAt(object.key, raw);
      // The caller holds the lease of the object it moved. A removal record of
      // another generation (the moved object was the plain record at a key
      // whose chunked object is gone) still has its own readers.
      if (standing != null &&
          standing.removed &&
          !object.proof.startsWith('p|') &&
          _manifestProof(object).generation == standing.generation) {
        _dropRemovedIn(tx, object.key);
        return;
      }
      _dropChunksIn(tx, object.key, keep: standing);
    });
  }

  @override
  void reapIn(OldTx tx, String key) {
    _rowIn(tx, indexedDbFrom1FilesStore, manifestKey(key), (raw) {
      _dropChunksIn(tx, key, keep: _manifestAt(key, raw));
    });
  }

  @override
  void reapNamedIn(OldTx tx, String key) {
    _rowIn(tx, indexedDbFrom1FilesStore, manifestKey(key), (raw) {
      if (_manifestAt(key, raw)?.removed ?? false) _dropRemovedIn(tx, key);
    });
  }

  /// Deletes the removal record of [key] and every chunk row under the key.
  void _dropRemovedIn(OldTx tx, String key) {
    _dropChunksIn(tx, key, keep: null);
    tx.delete(indexedDbFrom1FilesStore, manifestKey(key).toJS);
  }

  /// Deletes the chunk rows under [key] that [keep], its manifest or removal
  /// record, does not name: 1.0.0 treated every one of them as the chunk space
  /// of the key.
  void _dropChunksIn(OldTx tx, String key, {required From1Record? keep}) {
    final store = tx.store(indexedDbFrom1FilesStore);
    tx.read(store.getAllKeys(keysUnder('${key}__g')), (rawKeys) {
      if (rawKeys == null) return;
      for (final entry in (rawKeys as JSArray<JSAny?>).toDart) {
        final recordKey = (entry! as JSString).toDart;
        final match = _chunkKey.firstMatch(recordKey);
        if (match == null || match.group(1) != key) continue;
        if (keep != null &&
            int.parse(match.group(2)!) == keep.generation &&
            int.parse(match.group(3)!) < keep.chunkCount) {
          continue;
        }
        tx.delete(indexedDbFrom1FilesStore, recordKey.toJS);
      }
    });
  }

  @override
  Future<OldObject?> removedAt(web.IDBDatabase db, String key) async {
    final raw = await _rowOf(db, indexedDbFrom1FilesStore, manifestKey(key));
    final manifest = _manifestAt(key, raw);
    return manifest != null && manifest.removed ? manifest.object() : null;
  }

  @override
  Future<List<OldObject>> removedUnder(
    web.IDBDatabase db,
    String prefix,
  ) async {
    final tx = transactionOn(db, indexedDbFrom1FilesStore.toJS, 'readonly');
    final removed = <OldObject>[];
    await _eachRecord(
      tx.objectStore(indexedDbFrom1FilesStore),
      keysUnder(prefix),
      wants: (recordKey) => _ownerOf(recordKey)?.startsWith(prefix) ?? false,
      (recordKey, value) {
        try {
          final manifest = _manifestAt(_ownerOf(recordKey)!, value);
          if (manifest != null && manifest.removed) {
            removed.add(manifest.object());
          }
        } on CorruptedObjectError {
          // A damaged row is no removal record; unknownKeys names it.
        }
        return true;
      },
    );
    return removed;
  }

  @override
  void removeUnderIn(OldTx tx, String prefix) {
    // The manifest of the chunk rows the walk is among, read once: the rows of
    // one owner stand together in key order.
    _Owner? known;
    void withOwner(String key, void Function(_Owner owner) then) {
      final last = known;
      if (last != null && last.key == key) {
        then(last);
        return;
      }
      _rowIn(tx, indexedDbFrom1FilesStore, manifestKey(key), (raw) {
        then(known = _Owner.of(key, raw));
      });
    }

    final store = tx.store(indexedDbFrom1FilesStore);
    tx.read(store.openKeyCursor(keysUnder(prefix)), (cursor) {
      if (cursor == null) return;
      final c = cursor as web.IDBCursor;
      final recordKey = (c.key! as JSString).toDart;
      final row = recordKey.toJS;
      final chunk = _chunkKey.firstMatch(recordKey);
      final owner = chunk?.group(1) ?? _ownerOf(recordKey);
      if (owner == null) {
        tx.delete(indexedDbFrom1FilesStore, row);
        c.continue_();
        return;
      }
      withOwner(owner, (at) {
        final manifest = at.manifest;
        final covered = owner.startsWith(prefix);
        if (chunk != null) {
          final named =
              manifest != null &&
              int.parse(chunk.group(2)!) == manifest.generation &&
              int.parse(chunk.group(3)!) < manifest.chunkCount;
          final kept = named || (at.damaged && !covered);
          if (!kept) tx.delete(indexedDbFrom1FilesStore, row);
        } else if (manifest == null) {
          // A plain record, or a damaged manifest of an object under [prefix].
          if (!at.damaged || covered) {
            tx.delete(indexedDbFrom1FilesStore, row);
          }
        } else if (covered && !manifest.removed) {
          _removeManifestIn(tx, manifest);
        }
        c.continue_();
      });
    });
  }

  /// Takes the object of [manifest] away in [tx]: a removal record over its
  /// manifest while it has chunks, and no row when it has none.
  void _removeManifestIn(OldTx tx, From1Record manifest) {
    final row = manifestKey(manifest.key).toJS;
    if (manifest.chunkCount == 0) {
      tx.delete(indexedDbFrom1FilesStore, row);
    } else {
      tx.put(indexedDbFrom1FilesStore, removalRecordOf(manifest), row);
    }
  }

  @override
  Future<List<String>> unknownKeys(web.IDBDatabase db) async {
    final tx = transactionOn(db, indexedDbFrom1FilesStore.toJS, 'readonly');
    final out = <String>[];
    await _eachRecord(tx.objectStore(indexedDbFrom1FilesStore), null, (
      recordKey,
      value,
    ) {
      try {
        if (!_isRemovalAt(recordKey, value) &&
            _listedAt(recordKey, value) == null) {
          out.add(recordKey);
        }
      } on CorruptedObjectError {
        out.add(recordKey);
      }
      return true;
    });
    return out;
  }

  Future<Uint8List> _readChunk(
    web.IDBDatabase db,
    String key,
    int generation,
    int index,
  ) async {
    final raw = await _rowOf(
      db,
      indexedDbFrom1FilesStore,
      chunkKeyOf(key, generation, index),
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

/// The key whose manifest the record key [recordKey] is, or null when it ends
/// otherwise.
String? _ownerOf(String recordKey) =>
    recordKey.endsWith(indexedDbFrom1ManifestSuffix)
    ? recordKey.substring(
        0,
        recordKey.length - indexedDbFrom1ManifestSuffix.length,
      )
    : null;

/// What [raw], the row at the manifest key of [key], says, or null when it is
/// absent or no manifest.
From1Record? _manifestAt(String key, JSAny? raw) =>
    raw != null && isManifestShape(raw) ? parseOld(key, raw) : null;

/// What stands at the manifest key of [key]: a manifest or removal record, a
/// damaged one, or neither.
final class _Owner {
  const _Owner(this.key, this.manifest, {this.damaged = false});

  factory _Owner.of(String key, JSAny? raw) {
    try {
      return _Owner(key, _manifestAt(key, raw));
    } on CorruptedObjectError {
      return _Owner(key, null, damaged: true);
    }
  }

  final String key;
  final From1Record? manifest;
  final bool damaged;
}

/// Whether the record [value] at [recordKey] is a removal record.
bool _isRemovalAt(String recordKey, JSAny value) {
  final owner = _ownerOf(recordKey);
  return owner != null && (_manifestAt(owner, value)?.removed ?? false);
}

({int generation, int chunkCount}) _manifestProof(OldObject object) {
  final parts = object.proof.split('|');
  if (parts.length < 3) {
    throw StateError('manifest proof has no generation and chunk count');
  }
  return (generation: int.parse(parts[1]), chunkCount: int.parse(parts[2]));
}

/// Calls [step] with each record of [store] in [range], in key order, until it
/// answers false. A key cursor walks the keys: a chunk row's value is never
/// read, nor that of a key [wants] refuses, and one value is held at a time. A
/// row the browser gives no value for ends the walk with a [ReadError] (see
/// [_rowFrom]), so no step takes it for an absent or an unknown record. An error
/// of [step] is the error of the walk.
Future<void> _eachRecord(
  web.IDBObjectStore store,
  web.IDBKeyRange? range,
  bool Function(String recordKey, JSAny value) step, {
  bool Function(String recordKey)? wants,
}) async {
  final request = store.openKeyCursor(range);
  while (true) {
    final cursor = await _one(request) as web.IDBCursor?;
    if (cursor == null) return;
    final recordKey = (cursor.key! as JSString).toDart;
    if (!_chunkKey.hasMatch(recordKey) && (wants?.call(recordKey) ?? true)) {
      final value = await _rowFrom(store, recordKey);
      if (value != null && !step(recordKey, value)) return;
    }
    cursor.continue_();
  }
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
