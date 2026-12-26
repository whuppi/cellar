/// What a bucket of a cellar with encryption may hold.
///
/// It is not a cipher's mode of operation. A minor version may add a
/// value; switch with a default.
enum EncryptionMode {
  /// Every object is encrypted. An unencrypted object found in the store is
  /// refused.
  required,

  /// A write is encrypted unless it asks for plain; unencrypted objects are
  /// read.
  byDefault,

  /// A write is plain unless it asks for encryption; unencrypted objects are
  /// read.
  onRequest,

  /// The bucket has no encryption layer.
  none,
}
