/// A backend that can move an object to another key without copying it.
///
/// Deliberately NOT part of `StorageBackend`: a backend whose store has no
/// rename (IndexedDB, a remote object store) can only copy and delete, which
/// `StorageScope.move` does for it. A backend that can rename offers itself
/// as `BackendCapabilities.move`; a caller never asks what type a backend is,
/// it reads `backend.capabilities.move`, which is the mover to call or null.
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
  /// Throws `FileNotFoundError` naming [sourceKey] when there is no such
  /// object, and changes nothing. The key rule of a write applies to
  /// [destKey]: a move that would make it both an object and a folder of
  /// objects throws `KeyConflictError`, and leaves the source as it was.
  Future<void> move(String sourceKey, String destKey);
}
