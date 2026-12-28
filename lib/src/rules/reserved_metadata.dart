/// The metadata names cellar keeps in a stored record.
///
/// A layer stores its own facts in the metadata map of the layer below, next
/// to what the application wrote. These names are written to storage and
/// never change; every other place that needs one imports it from here.
library;

import 'package:cellar/src/format/specs/encryption/format_2_0.dart'
    show
        encryptedName,
        encryptionChunkSizeName,
        encryptionFamilyPrefix,
        encryptionHintPrefix,
        originalSizeName,
        sealName;

/// A name kept for the checksum of an object's whole stored body. This build
/// writes no metadata under it: each store keeps the checksum in a field of the
/// object's own record.
const String metaCrc32 = 'cellar.crc32';

/// The name a removal record keeps in an old chunk manifest's place.
const String metaRemoved = 'cellar.removed';

/// The metadata name that carries an object's etag through a drain of the old
/// layout. Its value is the etag the object had before the drain, which the
/// upgrade reports as the object's etag until the application changes the
/// object, since an etag changes only with a change the application makes.
const String metaCarriedEtag = 'cellar.carriedEtag';

/// The encryption layer's marker for an object it stored encrypted.
const String metaEncrypted = encryptedName;

/// The encryption layer's plaintext size.
const String metaOriginalSize = originalSizeName;

/// The encryption layer's plaintext chunk size of a streamed object: the
/// size its header carries, from which the plaintext size follows exactly.
const String metaEncryptionChunkSize = encryptionChunkSizeName;

/// The encryption layer's seal entry on a sealed object.
const String metaSeal = sealName;

/// The most characters the value of [metaSeal] has when it holds no run table.
const int metaSealLongestValue = 244;

/// Whether [name] is one the encryption layer may add to an object.
bool isEncryptionFamilyName(String name) =>
    name.startsWith(encryptionFamilyPrefix);

/// Whether [name] is a name of the encryption family that is carried and
/// never believed.
bool isEncryptionHintName(String name) => name.startsWith(encryptionHintPrefix);

/// The names `EncryptedBackend` keeps in an object's metadata.
const Set<String> encryptedMetadataNames = {
  metaEncrypted,
  metaOriginalSize,
  metaEncryptionChunkSize,
  metaSeal,
};

/// A prefix reserved for names cellar adds. The application cannot use a name
/// that begins with it; the bare names an older build's layer wrote are the
/// application's own now.
const String reservedMetadataPrefix = 'cellar.';

/// Whether [name] is one cellar keeps: it begins with [reservedMetadataPrefix],
/// including a name a later version adds that this build does not list.
bool isCellarName(String name) => name.startsWith(reservedMetadataPrefix);

/// The names cellar keeps that this build knows and that a layer passes on: the
/// layer above can find its own facts under them.
const Set<String> _knownCellarNames = {metaCrc32, metaRemoved, metaCarriedEtag};

/// Whether [name] is one cellar keeps that this build does not know: a later
/// build wrote it. A layer hides it from its caller and carries it. A name this
/// build knows is never hidden by a layer, since the layer above may be the one
/// that keeps it.
bool isLaterCellarName(String name) =>
    isCellarName(name) && !_knownCellarNames.contains(name);

/// The entries of [metadata] whose names cellar keeps (see [isCellarName]).
Map<String, String> cellarNamesOf(Map<String, String> metadata) => {
  for (final entry in metadata.entries)
    if (isCellarName(entry.key)) entry.key: entry.value,
};

/// [metadata] without the names cellar keeps (see [isCellarName]).
Map<String, String> withoutCellarNames(Map<String, String> metadata) => {
  for (final entry in metadata.entries)
    if (!isCellarName(entry.key)) entry.key: entry.value,
};
