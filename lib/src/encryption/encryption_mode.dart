/// What a bucket of a cellar with encryption may hold.
///
/// It is not a cipher's mode of operation. A minor version may add a
/// value; switch with a default.
enum EncryptionMode {
  /// Every object is encrypted. A plain object found in the store is refused.
  required,

  /// A write is encrypted unless it asks for plain; plain objects are read.
  byDefault,

  /// A write is plain unless it asks for encryption; plain objects are read.
  onRequest,

  /// The bucket has no encryption layer.
  none,
}
