import 'package:cellar/src/contract/object_seal.dart';
import 'package:meta/meta.dart';

/// Metadata about a stored object.
///
/// Returned by `StorageBackend.head` and, with `withInfo`, by
/// `StorageBackend.listPage`. Contains
/// everything needed to decide what to do with an object without reading
/// its body.
///
final class ObjectInfo {
  // Field guarantees (do NOT loosen these casually).
  //
  // Every field below has a contract that holds on every backend cellar
  // ships with (the filesystem, IndexedDB, the part store). If you add a
  // backend that can't honor a field, you have two choices:
  //
  // 1. Change the backend so it CAN honor the field (preferred — usually
  //    means cellar-side bookkeeping, e.g. a database stores [lastModified]
  //    in its own record because it has no date of its own).
  // 2. Reject the backend. If a substrate genuinely cannot deliver one of
  //    these fields, it is not eligible to be a cellar backend.
  //
  // Do NOT make a field nullable to "support" a backend that can't deliver
  // it. Nullable fields here have a real reason (see per-field notes
  // below); adding more nullable fields silently breaks the cross-backend
  // contract callers depend on.
  //
  // If you find yourself wanting to add an optional field "for one
  // backend," stop and re-read the architecture doc: the answer is almost
  // always "the backend stores it itself", not "the contract bends".
  /// All fields are required except the nullable [contentType].
  ///
  /// A backend states [encrypted] on purpose: `false` unless it is the
  /// encryption layer, or a layer that passes the answer of the one below.
  const ObjectInfo({
    required this.key,
    required this.size,
    required this.storedBytes,
    required this.lastModified,
    required this.encrypted,
    this.contentType,
    this.metadata = const {},
    this.etag,
    this.agedFrom,
    this.seal,
  });

  /// The storage key (e.g. `"user/u1/photos/sunset"`).
  ///
  /// **Always non-null.** Universal across all backends — every storage
  /// substrate has the concept of a key.
  final String key;

  /// Size of the object body in bytes.
  ///
  /// **Always non-null.** Universal — every backend reports byte counts.
  /// It is the size the caller wrote: for an encrypted object the plain
  /// size, not what its ciphertext takes. That size follows from the stored
  /// length and the record, and nothing is decrypted for it, so a person who can
  /// change the store can make it wrong. A read of the object is what verifies
  /// it, and fails when it is wrong.
  final int size;

  /// The bytes the store holds for the object: what `ObjectEntry.storedBytes`
  /// reports for it in a listing. It is carried here so that a listing entry
  /// rebuilt from this info describes the same version in every field.
  final int storedBytes;

  /// MIME type (e.g. `"audio/mpeg"`, `"image/png"`).
  ///
  /// Null only when the writer didn't set one — cellar never strips it.
  /// Per-backend storage:
  ///   - Local: `.meta.json` sidecar
  ///   - IndexedDB: record field
  /// All backends round-trip this faithfully.
  final String? contentType;

  /// Custom key-value metadata.
  ///
  /// Exactly what the caller wrote: the names a layer keeps for itself
  /// (chunking, encryption) are deleted before an object is returned. All
  /// values are strings (no nesting, no typed values — keep it simple,
  /// portable across substrates).
  ///
  /// Empty map means "no metadata," not "metadata unavailable" — every
  /// backend can store and retrieve metadata.
  final Map<String, String> metadata;

  /// Last modification date (UTC), as the store holds it.
  ///
  /// **Always non-null. No exceptions, no fallbacks.**
  ///
  /// It is the store's date for the object, for display and for the caller's
  /// own use, and never a fact cellar vouches for: a store keeps it as the
  /// device's clock read it at the write, so it is only as right as that
  /// clock. Age deletions count from [agedFrom] where the object has one, and
  /// from this date only as [agedFrom] says.
  ///
  /// Per-backend source:
  ///   - Local: filesystem `stat.modified`
  ///   - IndexedDB: `writtenAt` field cellar writes on every put
  ///     (the database has no date of its own; cellar maintains it)
  ///
  /// If a backend cannot deliver this, the backend is broken — fix it.
  /// Don't make this nullable to "support" the broken backend.
  final DateTime lastModified;

  /// The time cellar counts the object's age from, in UTC, or null when the
  /// store keeps no stamp for it: an object a backend wrote without one (a
  /// body with no stamp, or one another program wrote) or one whose backend
  /// offers no `AgeStamper`. An object with no stamp is aged from
  /// [lastModified]. A cellar with a `trustedNow` source never uses that date:
  /// a pass gives the object a stamp first and ages it from there.
  ///
  /// It is cellar's own age stamp, written when a `Cellar` writes the object
  /// and, for an object without one, at a pass that can vouch for the time; it
  /// is never a date to show a caller. A backend stores it beside the object —
  /// in the filesystem's sidecar, in the record of IndexedDB or of a
  /// part store — and writes it with `AgeStamper.stamp` without changing the
  /// object's etag or [lastModified].
  final DateTime? agedFrom;

  /// Whether the object is stored encrypted.
  ///
  /// **Always non-null.** Set by the encryption layer for an object it
  /// stored encrypted; `false` for every object a stack without that layer
  /// returns, and for an object written as plaintext.
  final bool encrypted;

  /// What the record says about the encryption of a sealed object, or null: for
  /// an unencrypted object, and for an encrypted one that `EncryptorFormat`
  /// reads.
  ///
  /// So in a bucket with encryption, an object with [encrypted] true and no seal
  /// still needs that setting. A bucket without encryption also shows no seal for
  /// a record this version cannot read. No key is asked for a seal, and it is
  /// there while the keys are locked. Nothing has proven it: see [ObjectSeal].
  final ObjectSeal? seal;

  /// An opaque tag of the object's current state, for `ifMatch`.
  ///
  /// Two reads give equal etags exactly when the object's bytes and
  /// metadata are the same commit: any write, metadata change or content type
  /// change gives a new one, an overwrite with the same bytes included. Never
  /// parse or order it. Null from a backend that keeps no etags (its
  /// `capabilities.conditions` is false).
  ///
  /// An earlier etag does not come back: an object that is given metadata and
  /// then has it taken away looks as it did at first, and has a new etag. Equal
  /// etags mean an equal object.
  ///
  /// A change made while the object is being read can give an etag older
  /// than the content read with it, never a newer one: a write that uses it
  /// as `ifMatch` then fails and the caller reads again.
  final String? etag;

  /// Create a copy with some fields replaced.
  ObjectInfo copyWith({
    String? key,
    int? size,
    int? storedBytes,
    String? contentType,
    Map<String, String>? metadata,
    DateTime? lastModified,
    bool? encrypted,
    String? etag,
    DateTime? agedFrom,
    ObjectSeal? seal,
  }) => ObjectInfo(
    key: key ?? this.key,
    size: size ?? this.size,
    storedBytes: storedBytes ?? this.storedBytes,
    contentType: contentType ?? this.contentType,
    metadata: metadata ?? this.metadata,
    lastModified: lastModified ?? this.lastModified,
    encrypted: encrypted ?? this.encrypted,
    etag: etag ?? this.etag,
    agedFrom: agedFrom ?? this.agedFrom,
    seal: seal ?? this.seal,
  );

  /// Equal when every field is equal, the etag and [metadata] included.
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ObjectInfo &&
          key == other.key &&
          size == other.size &&
          storedBytes == other.storedBytes &&
          contentType == other.contentType &&
          lastModified == other.lastModified &&
          encrypted == other.encrypted &&
          etag == other.etag &&
          agedFrom == other.agedFrom &&
          seal == other.seal &&
          _sameMetadata(other.metadata);

  bool _sameMetadata(Map<String, String> other) =>
      metadata.length == other.length &&
      metadata.entries.every((entry) => other[entry.key] == entry.value);

  @override
  int get hashCode => Object.hash(key, size, etag, lastModified);

  @override
  String toString() =>
      'ObjectInfo($key, ${size}B${contentType != null ? ', $contentType' : ''}'
      '${encrypted ? ', encrypted' : ''}'
      '${etag != null ? ', etag: $etag' : ''})';
}

/// What a store answers for an object whose record does not describe its body:
/// the store keeps the two apart, and the record is missing, cannot be read, was
/// written by a build that did not join them, or names a body of another size.
/// The record's words are then a claim about the bytes, and a layer that must
/// know what the bytes are looks at them.
///
/// It reaches the layers above through every [ObjectInfo.copyWith]; a caller
/// sees an ordinary [ObjectInfo].
@internal
final class UnboundObjectInfo extends ObjectInfo {
  /// As [ObjectInfo], for a record that does not describe the body.
  const UnboundObjectInfo({
    required super.key,
    required super.size,
    required super.storedBytes,
    required super.lastModified,
    required super.encrypted,
    super.contentType,
    super.metadata,
    super.etag,
    super.agedFrom,
    super.seal,
    this.damaged = false,
    this.namesAnotherBody = false,
    this.recordStands = false,
    this.tellStale,
  });

  /// Whether the record is there and cannot be read: what it said is lost.
  final bool damaged;

  /// Whether the record was joined to a body, and that body had another size:
  /// this object's own bytes may have been cut, or an earlier build may have
  /// written others in their place.
  final bool namesAnotherBody;

  /// Whether a layer that looked at the bytes found that the record says the
  /// same of them, so a copy or a move may carry the record as it is.
  final bool recordStands;

  /// Tells the application, once per store, that the record is an earlier
  /// object's. A layer that finds the record proven wrong calls it.
  final void Function()? tellStale;

  @override
  UnboundObjectInfo copyWith({
    String? key,
    int? size,
    int? storedBytes,
    String? contentType,
    Map<String, String>? metadata,
    DateTime? lastModified,
    bool? encrypted,
    String? etag,
    DateTime? agedFrom,
    ObjectSeal? seal,
    bool? recordStands,
  }) => UnboundObjectInfo(
    key: key ?? this.key,
    size: size ?? this.size,
    storedBytes: storedBytes ?? this.storedBytes,
    contentType: contentType ?? this.contentType,
    metadata: metadata ?? this.metadata,
    lastModified: lastModified ?? this.lastModified,
    encrypted: encrypted ?? this.encrypted,
    etag: etag ?? this.etag,
    agedFrom: agedFrom ?? this.agedFrom,
    seal: seal ?? this.seal,
    damaged: damaged,
    namesAnotherBody: namesAnotherBody,
    recordStands: recordStands ?? this.recordStands,
    tellStale: tellStale,
  );
}
