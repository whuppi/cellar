/// Writes the time an object ages from, without changing the object.
///
/// `BackendCapabilities.ageStamps`, offered by the backends that keep an age
/// stamp beside each object — the filesystem, IndexedDB and the chunk layer —
/// and passed through by the decorators that change neither the keys nor the
/// bytes. A backend that offers none keeps no stamps: its objects have no
/// `ObjectInfo.agedFrom`, and an age rule counts them from
/// `ObjectInfo.lastModified`.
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
