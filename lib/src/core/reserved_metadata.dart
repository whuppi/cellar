/// The metadata names cellar keeps in a stored record.
///
/// A layer stores its own facts in the metadata map of the layer below, next
/// to what the application wrote. These names are written to storage and
/// never change; every other place that needs one imports it from here.
library;

/// The chunk layer's write generation.
const String metaGeneration = 'generation';

/// The chunk layer's number of chunk records.
const String metaChunkCount = 'chunkCount';

/// The chunk layer's logical size.
const String metaTotalSize = 'totalSize';

/// The chunk layer's CRC-32 of the whole object: eight lower-case hex digits.
/// The name carries the algorithm, so a stronger checksum is another name and
/// an old object is never misread.
const String metaCrc32 = 'cellar.crc32';

/// The encryption layer's marker for an object it stored encrypted.
const String metaEncrypted = 'encrypted';

/// The encryption layer's plaintext size.
const String metaOriginalSize = 'originalSize';

/// The encryption layer's plaintext chunk size of a streamed object: the
/// size its header carries, from which the plaintext size follows exactly.
const String metaEncryptionChunkSize = 'cellar.encryptionChunkSize';

/// The names `ChunkedBackend` keeps in a manifest.
const Set<String> chunkedMetadataNames = {
  metaGeneration,
  metaChunkCount,
  metaTotalSize,
  metaCrc32,
};

/// The names `EncryptedBackend` keeps in an object's metadata.
const Set<String> encryptedMetadataNames = {
  metaEncrypted,
  metaOriginalSize,
  metaEncryptionChunkSize,
};

/// Every name a layer keeps. The application cannot use any of them.
const Set<String> reservedMetadataNames = {
  ...chunkedMetadataNames,
  ...encryptedMetadataNames,
};

/// A prefix reserved for names cellar adds in later versions. The
/// application cannot use a name that begins with it.
const String reservedMetadataPrefix = 'cellar.';
