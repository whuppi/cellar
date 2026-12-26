/// What the stored names of an object say about its encryption, read by one rule.
///
/// 2.0.0 writes `cellar.encrypted` on every object it encrypts, and on an
/// unencrypted object whose caller sets the bare name `encrypted`. An object
/// without it is decided by the store's birth: an object of a store born before
/// 2.0.0 is encrypted when its bare name says so (the frozen rule in
/// format/from_1). No object is rewritten to change this: a name the
/// application sets is its own, and the layer's names are read where they are.
library;

import 'package:cellar/src/decorators/encrypted/format/encrypted_ladder.dart'
    show bareOriginalSize, isBareEncrypted, isBareName;
import 'package:cellar/src/rules/reserved_metadata.dart'
    show
        encryptedMetadataNames,
        isCellarName,
        isLaterCellarName,
        metaEncrypted,
        metaEncryptionChunkSize,
        metaOriginalSize;

/// Whether the record [metadata] says its object is encrypted. `cellar.encrypted`
/// decides when it is present; otherwise the store's birth and the bare name do.
bool isEncryptedRecord(Map<String, String> metadata, int storeBorn) {
  final named = metadata[metaEncrypted];
  if (named != null) return named == 'true';
  return isBareEncrypted(metadata, storeBorn);
}

/// The plaintext size [metadata] names: `cellar.originalSize`, else the bare
/// size of an object the bare name marks as encrypted. Null when it names none.
String? namedOriginalSize(Map<String, String> metadata, int storeBorn) =>
    metadata[metaOriginalSize] ?? bareOriginalSize(metadata, storeBorn);

/// The names [metadata] holds for the layer's own use, as a record: the
/// encryption marker, the plaintext size and the chunk size it names.
Map<String, String> encryptedLayerNames(
  Map<String, String> metadata,
  int storeBorn,
) {
  final size = namedOriginalSize(metadata, storeBorn);
  final chunk = metadata[metaEncryptionChunkSize];
  return {
    metaEncrypted: 'true',
    if (size != null) metaOriginalSize: size,
    if (chunk != null) metaEncryptionChunkSize: chunk,
  };
}

/// The entries of [metadata] that a later build wrote: a change of an object
/// that is no new write keeps them, and no caller sees them.
Map<String, String> laterNamesOf(Map<String, String> metadata) => {
  for (final MapEntry(:key, :value) in metadata.entries)
    if (isLaterCellarName(key) && !encryptedMetadataNames.contains(key))
      key: value,
};

/// [metadata] without what the layer keeps for itself: its own names, and the
/// bare names of an object the bare name marks as encrypted, which were the
/// layer's. With [allCellarNames], every name that begins with `cellar.` goes
/// too: a copy of the bytes starts with none. Otherwise the names of a later
/// build go, and the names this build knows stay for the layer above.
Map<String, String> callerMetadata(
  Map<String, String> metadata,
  int storeBorn, {
  required bool allCellarNames,
}) {
  final bare = isBareEncrypted(metadata, storeBorn);
  return {
    for (final entry in metadata.entries)
      if (!encryptedMetadataNames.contains(entry.key) &&
          !(bare && isBareName(entry.key)) &&
          !(allCellarNames
              ? isCellarName(entry.key)
              : isLaterCellarName(entry.key)))
        entry.key: entry.value,
  };
}
