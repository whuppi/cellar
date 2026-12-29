import 'dart:async';
import 'dart:typed_data';

/// One record of a [PartStore]: the bytes of its value, and the etag the store
/// gave that value.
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
  const PartKeyPage({required this.keys, required this.cursor});

  /// The keys (or generations) of this page.
  final List<String> keys;

  /// The cursor for the next page, or null when there is none.
  final String? cursor;
}

/// What a [PartStore] can do beyond its reads and writes.
///
/// A later minor version may add a field. Its default will say that the store
/// lacks that ability, so a store written today keeps its meaning.
final class PartStoreCapabilities {
  /// The abilities of one store. Each is required, so a store says about each
  /// one whether it has it.
  const PartStoreCapabilities({required this.conditions, required this.holds});

  /// Whether the store checks the etag of a record in its own write and
  /// delete. When false, a plain write is last-writer-wins and the backend
  /// answers `conditions: false`.
  final bool conditions;

  /// The holds that make readers and fillers of one store visible to every
  /// instance, or null when this instance sees no other.
  ///
  /// Without holds, a clear or a sweep by one instance can remove the parts of a
  /// write that another is still filling. So the engine reads one byte of the
  /// first part of an object of more than one part just before it writes the
  /// record, and the write fails with `WriteError` when that part is gone. Parts
  /// that go between that read and the record write are not seen: the record then
  /// names parts that are missing, and a read of the object throws
  /// `CorruptedObjectError`. For an object of one part, that time runs from the
  /// put of the part.
  ///
  /// A sweep without holds removes parts that no record names once their write
  /// began more than a day ago, by the clock of the device that began it. So keep
  /// the clocks of two devices on one store within a day of each other, and let
  /// no write last a day.
  final PartHolds? holds;
}

/// One hold of a generation, taken through [PartHolds].
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class PartHold {
  /// Ends the hold, and completes when it has ended. It may be called more than
  /// once: a later call ends nothing else.
  Future<void> release();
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
/// A hold ends when its holder's process ends, however it ends. One that
/// outlives it keeps the parts of its generation for good: the sweep leaves a
/// held generation alone.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class PartHolds {
  /// Holds [generation] shared until the answered hold is released. Waits only
  /// while an exclusive hold of that generation is in progress.
  Future<PartHold> holdShared(String generation);

  /// Holds [generation] exclusively only when it is free, and answers the hold,
  /// or null when a reader or another exclusive hold has it. Never waits.
  Future<PartHold?> tryHoldExclusive(String generation);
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
/// [readRecord], [readPart], [listRecords] and [listGenerations] see every write
/// and delete that has returned, from any instance. The sweep deletes the parts
/// of each generation that no listed record names, so a listing that misses a
/// record loses that object's bytes.
///
/// A record key is any string cellar accepts as a key, or a name of cellar's own
/// that begins with `.cellar/`. Keys are compared exactly: letter case counts,
/// and a key that begins with another key is a record of its own.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class PartStore {
  /// The largest value, in bytes, this store accepts for one record or one
  /// part. The engine never exceeds it.
  ///
  /// It is the room for the value's bytes alone. Take off what your store counts
  /// beside them: the key, the names of attributes, and what an encoding such as
  /// base64 adds. By default the engine fills a part to exactly this number.
  ///
  /// The content type and the metadata of an object are in its one record, and
  /// each record keeps 256 bytes free for the fields of a later 2.x version. So
  /// a store needs at least 545 bytes to take an object that has neither, and at
  /// least 809 to take one that the encryption layer seals: its seal entry is
  /// counted at its longest, so that a later move or change of the wrapping key
  /// always fits. An object whose record does not fit is refused with a
  /// `WriteError` before anything is stored.
  ///
  /// For a remote store it is the largest value you can store for one record, as
  /// a small object of its own for example. Do not keep a record in the metadata
  /// a provider offers beside an object: that room is often only 2 KB.
  int get maxValueBytes;

  /// What this store can do beyond this interface. Fixed for the life of the
  /// store.
  PartStoreCapabilities get capabilities;

  /// The record at [key], or null when the key holds none.
  ///
  /// With [PartStoreCapabilities.conditions] true its etag is never null, and every write of the key
  /// changes it. A null etag there is a [StateError] of the engine: without one a
  /// conditional write would have no condition.
  Future<PartRecord?> readRecord(String key);

  /// Writes [value] as the record at [key] and answers its new etag.
  ///
  /// With [ifAbsent] the write takes effect only when the key holds no record.
  /// With [ifMatch] it takes effect only when the record's etag is [ifMatch].
  /// A condition that does not hold throws `PreconditionFailedError` naming
  /// [key] and changes nothing.
  ///
  /// A call that throws anything other than `PreconditionFailedError` may or
  /// may not have taken effect, and one that throws it may have met the result
  /// of its own first attempt; the engine reads the record again before it
  /// removes a part.
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  });

  /// Deletes the record at [key]. With [ifMatch] it takes effect only when the
  /// record's etag is [ifMatch]; a missing record or another etag throws `PreconditionFailedError` naming [key] and changes nothing.
  ///
  /// A call that throws anything other than `PreconditionFailedError` may or
  /// may not have taken effect, and one that throws it may have met the result
  /// of its own first attempt; the engine reads the record again before it
  /// removes a part.
  Future<void> deleteRecord(String key, {String? ifMatch});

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

  /// The bytes of part [index] of [generation] from [start], [length] of them or
  /// all that follow when it is null, or null when the part is absent. The list
  /// belongs to the caller: the store keeps no hold of it.
  ///
  /// A range is answered as far as the part goes: a part that ends inside it gives
  /// the bytes there are, and one that ends before it gives none, which is an
  /// empty list and never null. Neither number is ever negative. A store that
  /// cannot read a range reads the part and cuts it; one that can saves the caller
  /// the rest of the part, since the engine asks only for the bytes a call needs.
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  });

  /// Removes every part of [generation]. A generation with no part is not an
  /// error. It may be called again after a failure.
  Future<void> deleteParts(String generation);

  /// Up to [limit] generations that hold at least one part, after [cursor],
  /// and the cursor for the next page.
  Future<PartKeyPage> listGenerations({String? cursor, required int limit});
}
