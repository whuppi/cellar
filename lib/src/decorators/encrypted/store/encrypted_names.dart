/// What the stored names of an object say about its encryption, read by one rule.
///
/// 2.0.0 writes `cellar.encrypted` on every object it writes. An object without
/// it is encrypted only in a store born at 1.0.0, and only when its bare
/// `encrypted` is `'true'`, as 1.0.0 wrote it. No object is rewritten to change
/// this: a name the application sets is its own, and the layer's names are read
/// where they are.
library;

import 'package:cellar/src/format/specs/encryption/format_1_0.dart'
    show encryptedName1_0, originalSizeName1_0;
import 'package:cellar/src/rules/reserved_metadata.dart'
    show
        encryptedMetadataNames,
        isCellarName,
        isLaterCellarName,
        metaEncrypted,
        metaEncryptionChunkSize,
        metaOriginalSize;

/// Whether [metadata] is an old encrypted object: no `cellar.encrypted`, a
/// store born at 1.0.0, and the bare `encrypted` of 1.0.0 set to `'true'`.
bool isLegacyEncryptedRecord(Map<String, String> metadata, int storeBorn) =>
    metadata[metaEncrypted] == null &&
    storeBorn == 1 &&
    metadata[encryptedName1_0] == 'true';

/// Whether the record [metadata] says its object is encrypted. `cellar.encrypted`
/// decides when it is present; otherwise the store's birth and the bare name do.
bool isEncryptedRecord(Map<String, String> metadata, int storeBorn) {
  final named = metadata[metaEncrypted];
  if (named != null) return named == 'true';
  return isLegacyEncryptedRecord(metadata, storeBorn);
}

/// The plaintext size [metadata] names: `cellar.originalSize`, else the bare
/// `originalSize` of an old encrypted object. Null when it names none.
String? namedOriginalSize(Map<String, String> metadata, int storeBorn) {
  final named = metadata[metaOriginalSize];
  if (named != null) return named;
  if (isLegacyEncryptedRecord(metadata, storeBorn)) {
    return metadata[originalSizeName1_0];
  }
  return null;
}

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

/// [metadata] without what the layer keeps for itself: its own names, and the
/// bare names of an old encrypted object, which were the layer's. With
/// [allCellarNames], every name that begins with `cellar.` goes too: a copy of
/// the bytes starts with none. Otherwise the names of a later build go, and the
/// names this build knows stay for the layer above.
Map<String, String> callerMetadata(
  Map<String, String> metadata,
  int storeBorn, {
  required bool allCellarNames,
}) {
  final legacy = isLegacyEncryptedRecord(metadata, storeBorn);
  return {
    for (final entry in metadata.entries)
      if (!encryptedMetadataNames.contains(entry.key) &&
          !(legacy &&
              (entry.key == encryptedName1_0 ||
                  entry.key == originalSizeName1_0)) &&
          !(allCellarNames
              ? isCellarName(entry.key)
              : isLaterCellarName(entry.key)))
        entry.key: entry.value,
  };
}
