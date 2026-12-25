/// What the record of a sealed object says about its encryption.
///
/// Nothing has proven it: `head` and a listing read the record alone, with no
/// key, and a person who can change the store can change it. Remember a
/// [sealId], and trust it only for an object that was then read: a read fails
/// when the record is not the one the object was sealed with.
final class ObjectSeal {
  /// The seal a record describes.
  const ObjectSeal({
    required this.sealId,
    required this.wrappingKeyId,
    required this.suiteId,
    required this.grantSuiteId,
    required this.chunkSize,
  });

  /// The name of the object's content, as 64 hexadecimal digits.
  ///
  /// Every write gives a new one, also of the same bytes. A copy, a move, a
  /// change of the metadata and a change of the wrapping key keep it.
  final String sealId;

  /// The id of the wrapping key that opens this object.
  final String wrappingKeyId;

  /// The number of the suite the object's content is sealed in.
  final int suiteId;

  /// The number of the suite the object's data key is sealed in, which a copy
  /// or a move under other settings changes and the content's does not.
  final int grantSuiteId;

  /// The plaintext bytes in one full chunk of the content.
  final int chunkSize;

  /// Equal when every field is equal.
  @override
  bool operator ==(Object other) =>
      other is ObjectSeal &&
      sealId == other.sealId &&
      wrappingKeyId == other.wrappingKeyId &&
      suiteId == other.suiteId &&
      grantSuiteId == other.grantSuiteId &&
      chunkSize == other.chunkSize;

  @override
  int get hashCode =>
      Object.hash(sealId, wrappingKeyId, suiteId, grantSuiteId, chunkSize);

  @override
  String toString() =>
      'ObjectSeal($sealId, wrapping key: $wrappingKeyId, suite: $suiteId)';
}
