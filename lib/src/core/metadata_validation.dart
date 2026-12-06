import 'package:cellar/src/core/reserved_metadata.dart';

/// Validate the metadata an application gives to a write.
///
/// Throws an [ArgumentError] naming the first key that is one of the names
/// cellar keeps in a stored record (`generation`, `chunkCount`, `totalSize`,
/// `encrypted`, `originalSize`) or that begins with `cellar.`, which is
/// reserved for names cellar adds (`cellar.encryptionChunkSize` is the first).
/// Rename the key: the check is the
/// same on every platform, so an app that passes it on one passes on all.
///
/// Called by `Cellar` and `StorageScope`, where the caller is the
/// application. A layer between them does not call it: what it receives
/// holds the names of the layers above it, so it refuses only its own (see
/// [refuseOwnMetadataNames]).
void validateMetadata(Map<String, String> metadata) {
  for (final name in metadata.keys) {
    if (reservedMetadataNames.contains(name)) {
      throw ArgumentError.value(
        name,
        'metadata',
        'is a name cellar keeps in a stored record; use another name',
      );
    }
    if (name.startsWith(reservedMetadataPrefix)) {
      throw ArgumentError.value(
        name,
        'metadata',
        'begins with "$reservedMetadataPrefix", which cellar reserves; '
            'use another name',
      );
    }
  }
}

/// Throws an [ArgumentError] when [metadata], given to [layer] for the object
/// [key], holds one of [names]: the names [layer] keeps in the record, which
/// a caller cannot replace.
void refuseOwnMetadataNames(
  Map<String, String> metadata,
  Set<String> names, {
  required String key,
  required String layer,
}) {
  for (final name in metadata.keys) {
    if (names.contains(name)) {
      throw ArgumentError.value(
        name,
        'metadata',
        'is a name $layer keeps in the record of "$key"; use another name',
      );
    }
  }
}
