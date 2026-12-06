import 'package:cellar/src/core/errors.dart';

/// [error] as the same kind of error, naming [key].
///
/// A decorator uses it when a [StorageError] from the store below names a
/// key the caller never used (one of the records the decorator keeps an
/// object in). Nothing is lost: an error that carries a `cause` keeps it,
/// and one that has none gets [error] itself as its cause, so the original
/// key stays readable there.
StorageError rekeyed(StorageError error, String key) => switch (error) {
  FileNotFoundError() => FileNotFoundError(key),
  EncryptionKeyMissingError() => EncryptionKeyMissingError(key),
  CorruptedFileError() => CorruptedFileError(key, cause: error.cause ?? error),
  CorruptedMetadataError() => CorruptedMetadataError(
    key,
    cause: error.cause ?? error,
  ),
  ChunkVerificationError() => ChunkVerificationError(key, error.chunkIndex),
  InvalidHeaderError() => InvalidHeaderError(key, cause: error.cause ?? error),
  InvalidKeyError() => InvalidKeyError(key, error.message),
  KeyConflictError() => KeyConflictError(
    key,
    conflictsWith: error.conflictsWith,
  ),
  StorageFullError() => StorageFullError(key, cause: error.cause ?? error),
  WriteError() => WriteError(key, cause: error.cause ?? error),
  ReadError() => ReadError(key, cause: error.cause ?? error),
  PreconditionFailedError() => PreconditionFailedError(
    key,
    expected: error.expected,
    actual: error.actual,
  ),
  ConditionsUnsupportedError() => ConditionsUnsupportedError(key),
  VolumesUnsupportedError() => VolumesUnsupportedError(
    key: key,
    backend: error.backend,
  ),
  VolumeInUseError() => VolumeInUseError([
    key,
    ...error.keys.where((other) => other != error.key),
  ]),
};
