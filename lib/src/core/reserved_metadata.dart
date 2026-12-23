/// The metadata names cellar keeps in a stored record.
///
/// A layer stores its own facts in the metadata map of the layer below, next
/// to what the application wrote. These names are written to storage and
/// never change; every other place that needs one imports it from here.
library;

import 'package:cellar/src/format/specs/encryption/format_2_0.dart'
    show encryptedName, encryptionChunkSizeName, originalSizeName;

/// The checksum of an object's whole stored body: eight lower-case hex
/// digits. The name carries the algorithm, so a stronger checksum is another
/// name and an old object is never misread.
const String metaCrc32 = 'cellar.crc32';

/// The name a removal record keeps in an old chunk manifest's place.
const String metaRemoved = 'cellar.removed';

/// The encryption layer's marker for an object it stored encrypted.
const String metaEncrypted = encryptedName;

/// The encryption layer's plaintext size.
const String metaOriginalSize = originalSizeName;

/// The encryption layer's plaintext chunk size of a streamed object: the
/// size its header carries, from which the plaintext size follows exactly.
const String metaEncryptionChunkSize = encryptionChunkSizeName;

/// The names `EncryptedBackend` keeps in an object's metadata.
const Set<String> encryptedMetadataNames = {
  metaEncrypted,
  metaOriginalSize,
  metaEncryptionChunkSize,
};

/// Every name a layer keeps. The application cannot use any of them.
const Set<String> reservedMetadataNames = {...encryptedMetadataNames};

/// A prefix reserved for names cellar adds in later versions. The
/// application cannot use a name that begins with it.
const String reservedMetadataPrefix = 'cellar.';
