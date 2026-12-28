/// What a bucket of a cellar with encryption may hold.
///
/// It is not a cipher's mode of operation. A minor version may add a
/// value; switch with a default.
enum EncryptionMode {
  /// Every object is encrypted. An unencrypted object found in the store is
  /// refused, and a write that passes `encrypt: false` throws an
  /// [ArgumentError].
  required,

  /// A write is encrypted unless it passes `encrypt: false`; unencrypted
  /// objects are read.
  byDefault,

  /// A write is encrypted only when it passes `encrypt: true`; unencrypted
  /// objects are read.
  onRequest,

  /// The bucket has no encryption layer. A write that passes `encrypt: true`
  /// throws a `CapabilityMissingError`.
  none,
}
