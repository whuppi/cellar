/// Metadata about a stored object.
///
/// Returned by `StorageBackend.head` and `StorageBackend.list`. Contains
/// everything needed to decide what to do with an object without reading
/// its body.
///
/// ## Field guarantees (do NOT loosen these casually)
///
/// Every field below has a contract that holds **on every backend cellar
/// ships with** (Local, IndexedDB, Cellar.atPath). If you add a backend
/// that can't honor a field, you have two choices:
///
/// 1. Change the backend so it CAN honor the field (preferred — usually
///    means cellar-side bookkeeping, e.g. IndexedDB stores [lastModified]
///    in its own record because IDB has no native timestamp).
/// 2. Reject the backend. If a substrate genuinely cannot deliver one of
///    these fields, it is not eligible to be a cellar backend.
///
/// **Do NOT make a field nullable to "support" a backend that can't deliver
/// it.** Nullable fields here have a real reason (see per-field notes
/// below); adding more nullable fields silently breaks the cross-backend
/// contract callers depend on.
///
/// If you find yourself wanting to add an optional field "for one
/// backend," stop and re-read the architecture doc — the answer is
/// almost always "the backend stores it itself" not "the contract bends."
class ObjectInfo {
  /// All fields are required except the nullable [contentType].
  ///
  /// A backend states [encrypted] on purpose: `false` unless it is the
  /// encryption layer, or a layer that passes the answer of the one below.
  const ObjectInfo({
    required this.key,
    required this.size,
    required this.lastModified,
    required this.encrypted,
    this.contentType,
    this.metadata = const {},
    this.version,
  });

  /// The storage key (e.g. `"user/u1/photos/sunset"`).
  ///
  /// **Always non-null.** Universal across all backends — every storage
  /// substrate has the concept of a key.
  final String key;

  /// Size of the object body in bytes.
  ///
  /// **Always non-null.** Universal — every backend reports byte counts.
  /// For chunked objects, this is the logical (assembled) size, not the
  /// sum of chunk record sizes.
  final int size;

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
  /// (chunking, encryption) are removed before an object is returned. All
  /// values are strings (no nesting, no typed values — keep it simple,
  /// portable across substrates).
  ///
  /// Empty map means "no metadata," not "metadata unavailable" — every
  /// backend can store and retrieve metadata.
  final Map<String, String> metadata;

  /// Last modification timestamp (UTC).
  ///
  /// **Always non-null. No exceptions, no fallbacks.**
  ///
  /// Per-backend source:
  ///   - Local: filesystem `stat.modified`
  ///   - IndexedDB: `writtenAt` field cellar writes on every put
  ///     (IDB has no native timestamp; cellar maintains it)
  ///
  /// If a backend cannot deliver this, the backend is broken — fix it.
  /// Don't make this nullable to "support" the broken backend.
  final DateTime lastModified;

  /// Whether the object is stored encrypted.
  ///
  /// **Always non-null.** Set by the encryption layer for an object it
  /// stored encrypted; `false` for every object a stack without that layer
  /// returns, and for an object written as plaintext.
  final bool encrypted;

  /// An opaque tag of the object's current state, for `ifMatch`.
  ///
  /// Two reads give equal versions exactly when the object's bytes and
  /// metadata are the same commit: any write, metadata change or content type
  /// change gives a new one, an overwrite with the same bytes included. Never
  /// parse or order it. Null from a backend that keeps no versions (its
  /// `capabilities.conditions` is false).
  ///
  /// One case repeats a version, and it is correct: an object that has no
  /// metadata, given metadata and then cleared of it, has the version it had
  /// at first, and it is the same object as at first (same bytes, no
  /// metadata). Equal versions mean an equal object.
  ///
  /// A change made while the object is being read can give a version older
  /// than the content read with it, never a newer one: a write that uses it
  /// as `ifMatch` then fails and the caller reads again.
  final String? version;

  /// Create a copy with some fields replaced.
  ObjectInfo copyWith({
    String? key,
    int? size,
    String? contentType,
    Map<String, String>? metadata,
    DateTime? lastModified,
    bool? encrypted,
    String? version,
  }) => ObjectInfo(
    key: key ?? this.key,
    size: size ?? this.size,
    contentType: contentType ?? this.contentType,
    metadata: metadata ?? this.metadata,
    lastModified: lastModified ?? this.lastModified,
    encrypted: encrypted ?? this.encrypted,
    version: version ?? this.version,
  );

  /// Identity equality: key + size + contentType + encrypted only.
  /// [metadata], [lastModified] and [version] are deliberately excluded — a
  /// metadata edit or a timestamp refresh describes the SAME object, and
  /// set/dedup logic relies on that. Compare those fields explicitly when they
  /// matter.
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ObjectInfo &&
          runtimeType == other.runtimeType &&
          key == other.key &&
          size == other.size &&
          contentType == other.contentType &&
          encrypted == other.encrypted;

  @override
  int get hashCode => Object.hash(key, size, contentType, encrypted);

  @override
  String toString() =>
      'ObjectInfo($key, ${size}B${contentType != null ? ', $contentType' : ''}'
      '${encrypted ? ', encrypted' : ''}'
      '${version != null ? ', version: $version' : ''})';
}
