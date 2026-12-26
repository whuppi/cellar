/// The numbers and labels of the seal format, version 1.
library;

/// The first four bytes of a seal header.
const List<int> sealMark = [0x63, 0x6C, 0x72, 0x53];

/// The version a header names.
const int sealVersion = 1;

/// The length of a seal header.
const int sealHeaderLength = 56;

/// The length of the part of the header that the key schedule reads.
const int sealHead8Length = 8;

/// The length of a cipher's tag.
const int sealTagLength = 16;

/// The length of every key, and of the commitment and the seal id.
const int sealKeyLength = 32;

/// The length of a header's salt and of a run's salt.
const int sealSaltLength = 16;

/// The length of a grant's salt.
const int sealGrantSaltLength = 32;

/// The least chunk exponent: chunks of 4 KiB.
const int sealMinChunkExponent = 12;

/// The greatest chunk exponent: chunks of 16 MiB.
const int sealMaxChunkExponent = 24;

/// The chunk exponent of a new object: chunks of 64 KiB.
const int sealDefaultChunkExponent = 16;

/// The stored length of an empty object: the end mark alone.
const int sealLeastBody = 16;

/// The most plaintext one object holds, 2^48 bytes.
const int sealMaxPlaintext = 281474976710656;

/// The greatest stored length a reader considers, 2^49 bytes.
const int sealMaxStoredLength = 562949953421312;

/// The most runs an object has after its first.
const int sealMaxRuns = 32;

/// The most characters of a wrapping key's id.
const int sealMaxWrappingKeyId = 40;

/// The most hint names a carry keeps.
const int sealMaxHintNames = 8;

/// The most bytes of hint names and values together a carry keeps.
const int sealMaxHintBytes = 1024;

/// The layout a grant names.
const int sealGrantLayout = 1;

/// The layout a seal entry names in its first field.
const int sealEntryLayout = 1;

/// The label of the commitment.
const String sealCommitLabel = 'cellar seal 1 commit';

/// The label of the first run's chunk key.
const String sealChunkLabel = 'cellar seal 1 chunk';

/// The label of a later run's chunk key.
const String sealRunLabel = 'cellar seal 1 run';

/// The label of a grant key.
const String sealWrapLabel = 'cellar seal 1 wrap';

/// The label that begins a grant's associated data.
const String sealGrantLabel = 'cellar seal 1 grant';

/// The label of a seal id.
const String sealIdLabel = 'cellar seal 1 id';

/// The nonce length of cipher [id] when cellar names the cipher, else null.
int? sealNonceLengthOf(int id) => switch (id) {
  1 || 2 => 12,
  3 => 24,
  _ => null,
};

/// Whether [id] is a cipher number a reader may meet: 1 to 3, or 128 to 255.
bool sealCipherIsAssigned(int id) =>
    (id >= 1 && id <= 3) || (id >= 128 && id <= 255);
