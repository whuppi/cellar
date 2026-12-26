import 'package:cellar/src/contract/errors.dart';

/// [error] naming [key], with the same capability, backend and reason.
///
/// A [CapabilityMissingError] is not a [StorageError], so [rekeyed] does not
/// take it; a layer that turns a record's key back into the caller's key
/// calls this for it beside [rekeyed].
CapabilityMissingError rekeyedCapability(
  CapabilityMissingError error,
  String key,
) => CapabilityMissingError(
  key: key,
  capability: error.capability,
  backend: error.backend,
  needed: error.needed,
);

/// [error] as the same kind of error, naming [key].
///
/// A decorator uses it when a [StorageError] from the store below names a
/// key the caller never used (one of the records the decorator keeps an
/// object in). An error keeps its own fields. In a type that has a `cause`, an
/// error that carries one keeps it, and one that has none gets [error] itself
/// as its cause, so the original key stays readable there. In a type without a
/// `cause` the original key is not kept.
StorageError rekeyed(StorageError error, String key) => switch (error) {
  ObjectNotFoundError() => ObjectNotFoundError(key),
  EncryptionKeyMissingError() => EncryptionKeyMissingError(key),
  CorruptedObjectError() => CorruptedObjectError(
    key,
    cause: error.cause ?? error,
  ),
  CorruptedMetadataError() => CorruptedMetadataError(
    key,
    cause: error.cause ?? error,
  ),
  ChunkVerificationError() => ChunkVerificationError(key, error.chunkIndex),
  InvalidHeaderError() => InvalidHeaderError(key, cause: error.cause ?? error),
  KeyTooLongError() => KeyTooLongError(
    key,
    length: error.length,
    limit: error.limit,
    prefixed: error.prefixed,
  ),
  InvalidKeyError() => InvalidKeyError(key, error.message),
  KeyConflictError() => KeyConflictError(
    key,
    conflictsWith: error.conflictsWith,
  ),
  StorageFullError() => StorageFullError(key, cause: error.cause ?? error),
  WriteBusyError() => WriteBusyError(key, cause: error.cause ?? error),
  WriteError() => WriteError(key, cause: error.cause ?? error),
  ReadError() => ReadError(key, cause: error.cause ?? error),
  StoreOpenError() => StoreOpenError(
    key: key,
    causeName: error.causeName,
    causeMessage: error.causeMessage,
    cause: error.cause,
  ),
  StoreHeldError() => StoreHeldError(key: key, waited: error.waited),
  IncompatibleStoreError() => IncompatibleStoreError(
    key: key,
    found: error.found,
    opensOldest: error.opensOldest,
    opensNewest: error.opensNewest,
    readable: error.readable,
    requiredMinor: error.requiredMinor,
    buildMinor: error.buildMinor,
  ),
  PreconditionFailedError() => PreconditionFailedError(
    key,
    expected: error.expected,
    actual: error.actual,
  ),
  VolumeInUseError() => VolumeInUseError([
    key,
    ...error.keys.where((other) => other != error.key),
  ]),
  // A lifecycle stop names a bucket, not a key: there is no key to rename.
  LifecycleStopTimeoutError() => error,
  _ => throw StateError('rekeyed has no case for ${error.runtimeType}'),
};

/// Runs [opening], the one opening step that every call of a store waits for,
/// for a call on [key]. The step serves all calls, so its failure names the
/// empty key; the caller gets it naming [key]. An error that names a record of
/// the store, such as the format mark, passes as it is.
Future<T> namingFailedOpening<T>(
  String key,
  Future<T> Function() opening,
) async {
  try {
    return await opening();
  } on StorageError catch (error, stack) {
    Error.throwWithStackTrace(
      error.key == '' ? rekeyed(error, key) : error,
      stack,
    );
  }
}
