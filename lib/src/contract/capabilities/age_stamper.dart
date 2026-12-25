/// Writes the time an object ages from, without changing the object.
///
/// `BackendCapabilities.ageStamps`, offered by the backends that keep an age
/// stamp beside each object — the filesystem, IndexedDB, and the part store
/// when its store checks conditions — passed through by the encryption layer,
/// which changes neither the keys nor the etags, and offered by
/// `ChunkedBackendUpgrade` when its current store does. An object of a backend
/// that offers none gets no stamp after its write. An age rule counts an object
/// without a stamp from `ObjectInfo.lastModified`, and with a `trustedNow` it
/// leaves such an object alone.
///
/// The stamp changes no fact of the object it is written on:
///
/// - it changes neither the etag nor the rev: a read before and after stamps
///   yields the same `ObjectInfo.etag`, and the same `ifMatch` still holds;
/// - it changes not `lastModified`, the store's own date for the object;
/// - it changes neither the bytes, the content type nor the metadata;
/// - it reports nothing to `capabilities.storedBytes` and gives no other
///   change notification.
///
/// It is conditional on the object's etag: a missing object or another etag
/// throws `PreconditionFailedError` and changes nothing.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class AgeStamper {
  /// Sets [agedFrom], in UTC, as the time the object at [key] ages from, only
  /// when the object's `ObjectInfo.etag` is [ifMatch].
  ///
  /// A missing object or another etag throws `PreconditionFailedError` and
  /// changes nothing. The promises of [AgeStamper] hold: etag, rev,
  /// `lastModified`, bytes, content type, metadata, stored-bytes reports and
  /// change notifications are all unchanged.
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  });
}
