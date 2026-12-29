// This file reads one released format. Its fixtures prove it; a change must
// keep every fixture of its format passing.
/// The frozen reader of the 1.0.0 IndexedDB layout: one row of `files` per
/// object, or a `<key>__manifest` row naming `<key>__g<G>__c<i>` chunk rows.
/// It only answers about that layout; the engine serves and moves.
///
/// Retirement: never (a store any released version wrote opens in every
/// later version).
library;

import 'dart:js_interop';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/format/from_1/indexed_db_from_1_records.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_ranges.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/contract/errors.dart'
    show CorruptedObjectError, ObjectNotFoundError;
import 'package:cellar/src/foundation/bytes_in_turns.dart';
import 'package:web/web.dart' as web;

import 'indexed_db_from_1_damaged.dart';
import 'indexed_db_from_1_names.dart';
import 'indexed_db_from_1_rows.dart';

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
  final match = chunkRowKey.firstMatch(key);
  if (match == null) {
    then(false);
    return;
  }
  final owner = match.group(1)!;
  final generation = int.parse(match.group(2)!);
  final index = int.parse(match.group(3)!);
  rowIn(tx, indexedDbFrom1FilesStore, manifestKey(owner), (manifest) {
    then(_namesLiveChunk(owner, manifest, generation, index));
  });
}

/// Whether [key] is a live chunk row, read in a transaction of its own.
Future<bool> _isLiveChunkOf(web.IDBDatabase db, String key) async {
  final match = chunkRowKey.firstMatch(key);
  if (match == null) return false;
  final owner = match.group(1)!;
  final manifest = await rowOf(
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
    final count = await replyOf(
      tx.objectStore(indexedDbFrom1FilesStore).count(),
      '',
    );
    final files =
        wholeNumberOf(count?.dartify()) ?? (count! as JSNumber).toDartInt;
    return files > 0;
  }

  @override
  void findIn(OldTx tx, String key, void Function(OldObject? object) then) {
    rowIn(tx, indexedDbFrom1FilesStore, manifestKey(key), (raw) {
      final manifest = standingManifestAt(key, raw);
      if (manifest != null) {
        then(manifest);
        return;
      }
      _isLiveChunkIn(tx, key, (live) {
        if (live) {
          then(null);
          return;
        }
        rowIn(tx, indexedDbFrom1FilesStore, key, (row) {
          then(row != null && isPlainShape(row) ? plainAt(key, row) : null);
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
      if (chunkRowKey.hasMatch(recordKey)) {
        c.continue_();
        return;
      }
      rowIn(tx, indexedDbFrom1FilesStore, recordKey, (value) {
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
  /// when it is none. A plain record's body is not parsed. A damaged record
  /// still stands at its key.
  String? _objectKeyAt(String recordKey, JSAny value) {
    final owner = _ownerOf(recordKey);
    if (owner != null && isManifestShape(value)) {
      return standingManifestAt(owner, value)?.key;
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
    await eachRecord(tx.objectStore(indexedDbFrom1FilesStore), range, (
      recordKey,
      value,
    ) {
      final found = _listedAt(recordKey, value);
      // One damaged record does not end the walk; unknownKeys names it.
      // A manifest's row can be under a prefix that its object is not.
      if (found == null ||
          found.damage != null ||
          !found.key.startsWith(prefix)) {
        return true;
      }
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
      if (chunkRowKey.hasMatch(recordKey)) {
        c.continue_();
        return;
      }
      rowIn(tx, indexedDbFrom1FilesStore, recordKey, (value) {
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

  /// The object a listing answers for the record [key] of [value], damaged or
  /// not, or null when the record is no object of this layout.
  OldObject? _listedAt(String key, JSAny? value) {
    if (value == null) return null;
    final owner = _ownerOf(key);
    if (owner != null && isManifestShape(value)) {
      return standingManifestAt(owner, value);
    }
    return isPlainShape(value) ? plainAt(key, value) : null;
  }

  /// The object a listing's probe finds at [key]: a manifest, or a plain
  /// record whose key is not chunk-shaped. The chunk-shaped rule is the scan's
  /// own, so a probe never answers for a record the scan skips (see
  /// [scanIn]). A read of such a key still answers from [findIn].
  @override
  void probeIn(OldTx tx, String key, void Function(OldObject? object) then) {
    rowIn(tx, indexedDbFrom1FilesStore, manifestKey(key), (raw) {
      final manifest = standingManifestAt(key, raw);
      if (manifest != null) {
        then(manifest);
        return;
      }
      if (chunkRowKey.hasMatch(key)) {
        then(null);
        return;
      }
      rowIn(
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
      final raw = await rowOf(db, indexedDbFrom1FilesStore, object.key);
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
        yield await _copyOf(bytes, 0, bytes.length);
        return;
      }
      if (start >= bytes.length || stop <= start) return;
      yield await _copyOf(bytes, start, min(stop, bytes.length));
      return;
    }

    final manifest = _manifestProof(object);
    // A count of nothing ends a whole read. A range goes by the size, and the
    // count can be a caller's own: it asks for the chunk when there are bytes.
    if (manifest.chunkCount == 0 && (whole || stop <= start)) return;
    final chunkZero = await _readChunk(db, object.key, manifest.generation, 0);
    final chunkSize = chunkZero.length;
    if (whole) {
      var i = 0;
      while (i < manifest.chunkCount) {
        final bytes = i == 0
            ? chunkZero
            : await _readChunk(db, object.key, manifest.generation, i);
        yield await _copyOf(bytes, 0, bytes.length);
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
      if (hi > lo) yield await _copyOf(bytes, lo, hi);
    }
  }

  @override
  Future<bool> holdsUncounted(web.IDBDatabase db, OldObject object) async {
    if (object.proof.startsWith('p|')) return false;
    final manifest = _manifestProof(object);
    final next = chunkKeyOf(
      object.key,
      manifest.generation,
      manifest.chunkCount,
    );
    return await rowOf(db, indexedDbFrom1FilesStore, next) != null;
  }

  @override
  Future<int> rangeSizeOf(web.IDBDatabase db, OldObject object) async {
    if (object.proof.startsWith('p|')) return object.size;
    final manifest = _manifestProof(object);
    final last = manifest.chunkCount - 1;
    var held = 0;
    if (last >= 0) {
      Future<int> lengthOf(int index) async =>
          (await _readChunk(db, object.key, manifest.generation, index)).length;
      try {
        final tail = await lengthOf(last);
        held = tail + (last == 0 ? 0 : last * await lengthOf(0));
      } on CorruptedObjectError {
        // A chunk is missing: a range of the others is still read, as before.
        return object.size;
      }
    }
    return held == object.size || await holdsUncounted(db, object)
        ? object.size
        : held;
  }

  @override
  void removeIn(OldTx tx, OldObject object, void Function(bool removed) then) {
    if (object.damage != null) {
      removeDamagedIn(tx, object.key, then);
      return;
    }
    rowIn(tx, indexedDbFrom1FilesStore, manifestKey(object.key), (raw) {
      final manifest = manifestAt(object.key, raw);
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
        rowIn(tx, indexedDbFrom1FilesStore, object.key, (row) {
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
    rowIn(tx, indexedDbFrom1FilesStore, manifestKey(object.key), (raw) {
      final standing = manifestAt(object.key, raw);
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
    rowIn(tx, indexedDbFrom1FilesStore, manifestKey(key), (raw) {
      final owner = _Owner.of(key, raw);
      // Which chunks a damaged manifest names is not known, so all stay.
      if (!owner.damaged) _dropChunksIn(tx, key, keep: owner.manifest);
    });
  }

  @override
  void reapNamedIn(OldTx tx, String key) {
    rowIn(tx, indexedDbFrom1FilesStore, manifestKey(key), (raw) {
      if (manifestAt(key, raw)?.removed ?? false) _dropRemovedIn(tx, key);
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
        final match = chunkRowKey.firstMatch(recordKey);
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
    final raw = await rowOf(db, indexedDbFrom1FilesStore, manifestKey(key));
    final manifest = manifestAt(key, raw);
    return manifest != null && manifest.removed ? manifest.object() : null;
  }

  @override
  Future<List<OldObject>> removedUnder(
    web.IDBDatabase db,
    String prefix,
  ) async {
    final tx = transactionOn(db, indexedDbFrom1FilesStore.toJS, 'readonly');
    final removed = <OldObject>[];
    await eachRecord(
      tx.objectStore(indexedDbFrom1FilesStore),
      keysUnder(prefix),
      wants: (recordKey) => _ownerOf(recordKey)?.startsWith(prefix) ?? false,
      (recordKey, value) {
        try {
          final manifest = manifestAt(_ownerOf(recordKey)!, value);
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
      rowIn(tx, indexedDbFrom1FilesStore, manifestKey(key), (raw) {
        then(known = _Owner.of(key, raw));
      });
    }

    final store = tx.store(indexedDbFrom1FilesStore);
    tx.read(store.openKeyCursor(keysUnder(prefix)), (cursor) {
      if (cursor == null) return;
      final c = cursor as web.IDBCursor;
      final recordKey = (c.key! as JSString).toDart;
      final row = recordKey.toJS;
      final chunk = chunkRowKey.firstMatch(recordKey);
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
    await eachRecord(tx.objectStore(indexedDbFrom1FilesStore), null, (
      recordKey,
      value,
    ) {
      final listed = _listedAt(recordKey, value);
      final known = listed != null
          ? listed.damage == null
          : _isRemovalAt(recordKey, value);
      if (!known) out.add(recordKey);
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
    final raw = await rowOf(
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

/// The bytes from [from] to [to] of a record's body. A copy: a view would keep the
/// browser's own buffer, and a stream of parts must hold one part of the browser's
/// values at a time.
Future<Uint8List> _copyOf(Uint8List body, int from, int to) =>
    copyInTurns(body, from, to, null);

/// The key whose manifest the record key [recordKey] is, or null when it ends
/// otherwise.
String? _ownerOf(String recordKey) =>
    recordKey.endsWith(indexedDbFrom1ManifestSuffix)
    ? recordKey.substring(
        0,
        recordKey.length - indexedDbFrom1ManifestSuffix.length,
      )
    : null;

/// What stands at the manifest key of [key]: a manifest or removal record, a
/// damaged one, or neither.
final class _Owner {
  const _Owner(this.key, this.manifest, {this.damaged = false});

  factory _Owner.of(String key, JSAny? raw) {
    try {
      return _Owner(key, manifestAt(key, raw));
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
  return owner != null && (manifestAt(owner, value)?.removed ?? false);
}

({int generation, int chunkCount}) _manifestProof(OldObject object) {
  final parts = object.proof.split('|');
  if (parts.length < 3) {
    throw StateError('manifest proof has no generation and chunk count');
  }
  return (generation: int.parse(parts[1]), chunkCount: int.parse(parts[2]));
}
