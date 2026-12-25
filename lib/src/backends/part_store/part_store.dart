import 'dart:async';
import 'dart:typed_data';

/// One record of a [PartStore]: the bytes of its value, and the revision the
/// store gave that value.
final class PartRecord {
  /// A record whose value is [value] and whose store etag is [etag].
  const PartRecord({required this.value, this.etag});

  /// The record's bytes, as the engine wrote them.
  final Uint8List value;

  /// The store's opaque etag for this value, or null when the store keeps
  /// none. It is the token a conditional write or delete names.
  final String? etag;
}

/// One page of keys or generations a [PartStore] lists.
final class PartKeyPage {
  /// A page of [keys] and the [cursor] that continues the listing, or null
  /// when the listing is complete.
  const PartKeyPage({required this.keys, this.cursor});

  /// The keys (or generations) of this page.
  final List<String> keys;

  /// The cursor for the next page, or null when there is none.
  final String? cursor;
}

/// Who reads a generation and who fills it, across every instance on one
/// store.
///
/// A reader holds its generation shared while it reads. A writer holds the
/// generation it fills exclusively. A caller that removes the parts of a
/// generation takes it exclusively only when it is free; a busy generation is
/// left to the sweep. Without a [PartHolds] an engine sees no other instance:
/// its own readers are still protected inside the instance, and another
/// instance's read ends with a clean error or starts again, never wrong bytes.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class PartHolds {
  /// Holds [generation] shared until the returned function is called. Waits
  /// only while an exclusive hold of that generation is in progress. The
  /// returned function may be called more than once; each call returns the
  /// future that completes once the hold is released.
  Future<Future<void> Function()> holdRead(String generation);

  /// Holds [generation] exclusively only when it is free, and answers the
  /// release, or null when a reader or another exclusive hold has it. Never
  /// waits.
  Future<Future<void> Function()?> tryExclusive(String generation);
}

/// The two spaces of a store that caps the size of one value: a record space
/// and a part space.
///
/// The author maps them onto the store's own structure (a sort key, a
/// subcollection, a second table, or a prefix the engine never sees). The store
/// names the largest value it takes in [maxValueBytes], and the engine never
/// sends a record or a part above it. A record is read, conditionally written
/// and conditionally deleted by its key. A part is put and read by its
/// generation and index, and the parts of a generation are deleted together,
/// all unconditionally. The only atomicity asked of the store is that one
/// conditional write or delete of one record takes effect whole.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class PartStore {
  /// The largest value, in bytes, this store accepts for one record or one
  /// part. The engine never exceeds it.
  ///
  /// The content type and the metadata of an object are in its one record, and
  /// each record keeps 256 bytes free for the fields of a later 2.x version. So
  /// a store needs at least 545 bytes to take an object that has neither. Under
  /// the encryption layer an object of 100 bytes needs 598, and each further
  /// digit of the size needs one more. An object whose record does not fit is
  /// refused with a `WriteError` before anything is stored.
  int get maxValueBytes;

  /// Whether the store checks the revision of a record in its own write and
  /// delete. When false, a plain write is last-writer-wins and the backend
  /// answers `conditions: false`.
  bool get conditions;

  /// The record at [key], or null when the key holds none.
  Future<PartRecord?> readRecord(String key);

  /// Writes [value] as the record at [key] and answers its new etag.
  ///
  /// With [ifAbsent] the write takes effect only when the key holds no record.
  /// With [ifRev] it takes effect only when the record's revision is [ifRev].
  /// A condition that does not hold throws `PreconditionFailedError` naming
  /// [key] and changes nothing.
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifRev,
    bool ifAbsent = false,
  });

  /// Deletes the record at [key]. With [ifRev] it takes effect only when the
  /// record's revision is [ifRev]; a missing record or another revision
  /// throws `PreconditionFailedError` naming [key] and changes nothing.
  Future<void> deleteRecord(String key, {String? ifRev});

  /// Up to [limit] record keys that begin with [prefix], after [cursor], and
  /// the cursor for the next page. Each record that exists for the whole
  /// listing is returned once; no order is promised.
  Future<PartKeyPage> listRecords(
    String prefix, {
    String? cursor,
    required int limit,
  });

  /// Stores [bytes] as part [index] of [generation], replacing any part there.
  Future<void> putPart(String generation, int index, Uint8List bytes);

  /// The bytes of part [index] of [generation], or null when it is absent.
  Future<Uint8List?> readPart(String generation, int index);

  /// Removes every part of [generation]. A generation with no part is not an
  /// error. It may be called again after a failure.
  Future<void> deleteParts(String generation);

  /// Up to [limit] generations that hold at least one part, after [cursor],
  /// and the cursor for the next page.
  Future<PartKeyPage> listGenerations({String? cursor, required int limit});

  /// The holds that make readers and fillers of one store visible to every
  /// instance, or null when this instance sees no other.
  PartHolds? get holds;
}
