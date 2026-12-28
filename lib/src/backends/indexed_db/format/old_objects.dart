/// The seam between an old-object reader and the engine that serves it.
///
/// A reader reads one old layout and answers about it; it never writes the
/// current layout. This file is add-only: a member is never changed or
/// removed, and wall 9 keeps its member list in a locked snapshot. It holds
/// no current-layout word (wall 10).
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart' show CorruptedObjectError;
import 'package:web/web.dart' as web;

/// A transaction of the engine's, limited to one reader's spaces.
abstract interface class OldTx {
  /// The object store [name] of this transaction, for reads.
  web.IDBObjectStore store(String name);

  /// Writes [value] at [key] of [store]; the name must be one the IndexedDB
  /// spec lists.
  void put(String store, JSAny? value, JSAny key);

  /// Deletes the row at [key] of [store].
  void delete(String store, JSAny key);

  /// Deletes the rows of [store] under [prefix], which are the keys in [range].
  void deletePrefix(String store, String prefix, web.IDBKeyRange range);

  /// Deletes every row of [store].
  void clear(String store);

  /// Deletes the row [cursor] stands on in [store].
  void deleteAt(String store, web.IDBCursorWithValue cursor);

  /// Places [request] and calls [then] with its result; a throw fails the
  /// transaction.
  void read(web.IDBRequest request, void Function(JSAny? value) then);

  /// Aborts the transaction with [error].
  void fail(Object error);
}

/// One object as an old layout holds it. No current word.
final class OldObject {
  /// Builds one old object with its reader's proof and opaque lease name.
  const OldObject({
    required this.key,
    required this.size,
    required this.contentType,
    required this.metadata,
    required this.writtenAt,
    required this.etag,
    required this.proof,
    required this.lease,
  }) : damage = null;

  /// The object at [key] whose record stands and cannot be read, as [damage]
  /// says. [size] is 0 and [writtenAt] the start of 1970 where the record does
  /// not tell them. It has no proof and no lease: it is never read or moved,
  /// only listed, removed or replaced.
  const OldObject.damaged({
    required this.key,
    required this.size,
    required this.writtenAt,
    required CorruptedObjectError this.damage,
  }) : contentType = null,
       metadata = const {},
       etag = '',
       proof = '',
       lease = '';

  /// This object with another [size].
  OldObject sized(int size) => OldObject(
    key: key,
    size: size,
    contentType: contentType,
    metadata: metadata,
    writtenAt: writtenAt,
    etag: etag,
    proof: proof,
    lease: lease,
  );

  /// The object's key.
  final String key;

  /// The object's body size in bytes.
  final int size;

  /// The MIME type the object was written with, or null.
  final String? contentType;

  /// Every metadata name the old layer did not own.
  final Map<String, String> metadata;

  /// The time the object was written.
  final DateTime writtenAt;

  /// The etag the old layout gave the object.
  final String etag;

  /// What the reader compares before it removes the record.
  final String proof;

  /// The opaque name of the lock that guards this record while it is read
  /// or moved.
  final String lease;

  /// Why the record cannot be read, or null for one that was read.
  final CorruptedObjectError? damage;
}

/// Frozen code that reads one old layout and never writes the current one.
abstract interface class OldObjectReader {
  /// The old format number this reader reads.
  int get format;

  /// The spaces this layout owns; the engine opens no other for it.
  List<String> get spaces;

  /// Whether the database holds any record of this format.
  Future<bool> holdsAny(web.IDBDatabase db);

  /// The record held for [key], placed in [tx].
  void findIn(OldTx tx, String key, void Function(OldObject? object) then);

  /// Places a search for the first object below [prefix] in [tx]; [then]
  /// gets its key, or null.
  void firstUnderIn(OldTx tx, String prefix, void Function(String? key) then);

  /// Up to [limit] objects below [prefix], after the cursor [after], and the
  /// cursor to continue from, or null when done.
  Future<({List<OldObject> objects, String? next})> listUnder(
    web.IDBDatabase db,
    String prefix, {
    String? after,
    required int limit,
  });

  /// Places in [tx] a scan of the objects below [prefix] with a key after
  /// [after], in record order: up to [limit] of them, then [then]. A record
  /// whose key is chunk-shaped is no object of the scan, so its value is not
  /// read; a chunk row's body is never read by a scan.
  void scanIn(
    OldTx tx,
    String prefix, {
    String? after,
    required int limit,
    required void Function(List<OldObject> objects) then,
  });

  /// Places in [tx] a search for the object at [key] that a [scanIn] would
  /// list, and [then] gets it, or null. A read of [key] by [findIn] may answer
  /// a record a scan skips; this answer never does.
  void probeIn(OldTx tx, String key, void Function(OldObject? object) then);

  /// The bytes `[start, end)` of [object], or the whole object when [end] is
  /// null.
  Stream<Uint8List> body(
    web.IDBDatabase db,
    OldObject object, {
    int start = 0,
    int? end,
  });

  /// Removes the record in [tx] only when its proof still matches
  /// [object]'s, and answers whether it was removed. The object is gone at the
  /// commit; the rows it pointed at stay, named by a removal record, until
  /// [reapNamedIn] or [reclaim] takes them under the object's exclusive lease.
  void removeIn(OldTx tx, OldObject object, void Function(bool removed) then);

  /// Whether the layout holds rows of [object] after the ones its record
  /// counts, since a caller's metadata replaced the count: a move would delete
  /// them.
  Future<bool> holdsUncounted(web.IDBDatabase db, OldObject object);

  /// The size a range of [object] goes by: the one its record states, unless
  /// a caller's metadata replaced it and the counted rows hold another.
  Future<int> rangeSizeOf(web.IDBDatabase db, OldObject object);

  /// Removes what [object] pointed at, by exact key, in [tx], right after
  /// [removeIn] reported it removed the record. The caller holds the object's
  /// exclusive lease.
  void reclaim(OldTx tx, OldObject object);

  /// Removes records under [key] that no manifest and no removal record names,
  /// in [tx]. No reader holds one of them.
  void reapIn(OldTx tx, String key);

  /// Removes in [tx] the rows of the removed object at [key] and its removal
  /// record; nothing when no removal record stands there. The caller holds the
  /// exclusive lease that [removedAt] named.
  void reapNamedIn(OldTx tx, String key);

  /// The removed object whose rows still stand at [key], or null. Its lease
  /// guards those rows.
  Future<OldObject?> removedAt(web.IDBDatabase db, String key);

  /// The removed objects below [prefix] whose rows still stand.
  Future<List<OldObject>> removedUnder(web.IDBDatabase db, String prefix);

  /// Removes every object below [prefix], in [tx], and every record below it
  /// that belongs to no object. The rows of a removed object stay, named by its
  /// removal record, as after [removeIn]; a row of an object that is not below
  /// [prefix] stays with it.
  void removeUnderIn(OldTx tx, String prefix);

  /// The raw keys in this reader's spaces that are not an object of this
  /// format and not part of one.
  Future<List<String>> unknownKeys(web.IDBDatabase db);
}
