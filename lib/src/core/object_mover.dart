/// A backend that moves an object to another key as one operation of its
/// store, and keeps the time the object was written.
///
/// Where the store has a rename, the move costs no copy of the bytes. Where it
/// has none (a record store such as IndexedDB), the mover copies the records
/// and commits the move in one step. A backend that can do neither offers no
/// mover, and `StorageScope.move` copies and deletes for it.
///
/// Deliberately NOT part of `StorageBackend`: a backend offers its mover as
/// `BackendCapabilities.move`; a caller never asks what type a backend is,
/// it reads `backend.capabilities.mover`, which is the mover to call or null.
/// A decorator offers its inner backend's mover only when moving through the
/// decorator gives the same result as moving through the inner backend.
abstract interface class ObjectMover {
  /// Moves the object at [sourceKey] to [destKey], which is a different key:
  /// the caller handles a move onto the same key.
  ///
  /// Afterwards [destKey] holds the object with its bytes, content type,
  /// metadata and last-modified time, and [sourceKey] holds none: a move
  /// writes no bytes, so the time the object was written stays, as it does
  /// when only its metadata changes. A crash leaves the source whole, or
  /// the destination whole, or both; never neither, and never a destination
  /// that holds one object's bytes with another object's content type or
  /// metadata. A destination that holds an object is replaced.
  ///
  /// Throws `ObjectNotFoundError` naming [sourceKey] when there is no such
  /// object, and changes nothing. The key rule of a write applies to
  /// [destKey]: a move that would make it both an object and a folder of
  /// objects throws `KeyConflictError`, and leaves the source as it was.
  Future<void> move(String sourceKey, String destKey);
}
