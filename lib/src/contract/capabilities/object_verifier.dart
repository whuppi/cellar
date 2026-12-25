/// What a check of one object's stored bytes found.
///
/// A minor version may add a value; switch with a default.
enum VerifyOutcome {
  /// The stored bytes match the checksum kept with the object.
  verified,

  /// The object has no checksum: nothing was checked. On the filesystem this
  /// is also the answer for a file another program rewrote, which has another
  /// modification time than the one the checksum was kept for.
  noChecksum,
}

/// Checks the stored bytes of one object against the checksum kept with it,
/// offered as `BackendCapabilities.verifier`.
///
/// The checksum is a CRC-32 of the bytes as the layer stores them, so under
/// encryption it is of the ciphertext. It notices damage; it does not say who
/// wrote the bytes or whether two objects are equal. On the filesystem only
/// damage that leaves the body's size and modification time as they were is
/// noticed, since the checksum is kept for the body they name.
abstract interface class ObjectVerifier {
  /// Reads the stored bytes of [key] once and compares them with the
  /// checksum kept with the object. Throws `ObjectNotFoundError` when there is
  /// no object and `CorruptedObjectError` when the bytes do not match.
  Future<VerifyOutcome> verify(String key);
}
