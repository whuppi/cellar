/// The seal of an object: what the record that cellar stores beside an encrypted
/// object says about its encryption.
///
/// That record holds the header, the wrapped data key, and which cipher and
/// wrapping key were used. It has nothing to do with Dart's `sealed` classes.
///
/// Nothing has proven it: `head` and a listing read the record alone, with no
/// key, and a person who can change the store can change it. Remember the
/// [id], and trust it only for an object that was then read: a read fails
/// when the record is not the one the object was sealed with.
final class ObjectSeal {
  /// The seal a record describes.
  const ObjectSeal({
    required this.id,
    required this.wrappingKeyId,
    required this.cipherId,
    required this.wrappingCipherId,
    required this.chunkSize,
  });

  /// The name of the object's content, as 64 hexadecimal digits.
  ///
  /// Every write gives a new one, also of the same bytes. A copy, a move, a
  /// change of the metadata and a change of the wrapping key keep it.
  final String id;

  /// The id of the wrapping key that this object's data key is wrapped under.
  final String wrappingKeyId;

  /// The number of the cipher the object's content is sealed in.
  final int cipherId;

  /// The number of the cipher the object's data key is sealed in, which a copy
  /// or a move under other settings changes and the content's does not.
  final int wrappingCipherId;

  /// The plaintext bytes in one full chunk of the content.
  final int chunkSize;

  /// Equal when every field is equal.
  @override
  bool operator ==(Object other) =>
      other is ObjectSeal &&
      id == other.id &&
      wrappingKeyId == other.wrappingKeyId &&
      cipherId == other.cipherId &&
      wrappingCipherId == other.wrappingCipherId &&
      chunkSize == other.chunkSize;

  @override
  int get hashCode =>
      Object.hash(id, wrappingKeyId, cipherId, wrappingCipherId, chunkSize);

  @override
  String toString() =>
      'ObjectSeal($id, wrapping key: $wrappingKeyId, cipher: $cipherId)';
}
