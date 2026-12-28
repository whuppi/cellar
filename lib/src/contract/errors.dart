/// Typed error hierarchy for storage operations.
///
/// Every storage error is one of the final subtypes of [StorageError] and
/// carries the storage [key] that caused it (when applicable). Pattern-match on
/// the concrete type for granular handling; catch [StorageError] as a
/// final fallback.
///
/// A situation that cellar can recover from is recovered without an error. A
/// failed backup-exclusion change is named to `onNotice`, is retried at the
/// next open, and never fails a write: the bucket stays backed up when the
/// exclusion could not be set, and stays excluded when cellar's own exclusion
/// could not be deleted.
///
/// ```dart
/// try {
///   await cellar.read('missing/key');
/// } on ObjectNotFoundError catch (e) {
///   print('Not found: ${e.key}');
/// } on CorruptedObjectError catch (e) {
///   print('Corrupted: ${e.key}, cause: ${e.cause}');
/// } on StorageError catch (e) {
///   print('Storage error: ${e.message}');
/// }
/// ```
abstract final class StorageError implements Exception {
  const StorageError(this.message, {this.key});

  /// Human-readable error description.
  final String message;

  /// The storage key involved in the error (null for non-key-specific errors).
  final String? key;

  @override
  String toString() =>
      key != null ? 'StorageError($key): $message' : 'StorageError: $message';
}

/// No object at the given key.
final class ObjectNotFoundError extends StorageError {
  /// [key] is the missing object's key.
  const ObjectNotFoundError(String key) : super('Object not found', key: key);

  @override
  String toString() => 'ObjectNotFoundError($key)';
}

/// The application gave no encryption key for an object that must be encrypted
/// or decrypted.
///
/// Thrown by a write that encrypts, by a read of an encrypted object, and by a
/// copy or a move of one, when the application answers no wrapping key for a
/// place. A cellar with no encryption throws it for a read, a copy
/// or a move of an object that a cellar with encryption stored encrypted.
final class EncryptionKeyMissingError extends StorageError {
  /// [key] is the storage key of the object, never an encryption key.
  const EncryptionKeyMissingError(String key)
    : super('Encryption requested but no key available', key: key);

  @override
  String toString() => 'EncryptionKeyMissingError($key)';
}

/// Object is corrupted — cannot be read or decrypted.
final class CorruptedObjectError extends StorageError {
  /// [key] is the unreadable object; [cause] the underlying evidence.
  const CorruptedObjectError(String key, {this.cause})
    : super('Object corrupted or unreadable', key: key);

  /// The underlying error that revealed the corruption.
  final Object? cause;

  @override
  String toString() =>
      'CorruptedObjectError($key${cause != null ? ', cause: $cause' : ''})';
}

/// A record cellar keeps about a store or a volume cannot be read: the store's
/// format mark, or the record that names a volume.
///
/// The bytes of the objects may still be intact. On the filesystem, an object
/// whose metadata file cannot be parsed is answered with no content type and no
/// metadata, and `onNotice` hears of it. Such an object throws this error where
/// it may be encrypted and nothing can say so: in a bucket with encryption, from
/// a head, a read, a copy and a move; and in a bucket that this cellar does not
/// encrypt and that a cellar with encryption opened, from a read, a copy, a
/// move and a metadata change. An object that an `EncryptorFormat` reads is known
/// by its header, and is read. [cause] then says what to do.
final class CorruptedRecordError extends StorageError {
  /// [key] names the record that failed to parse: the format mark, the volume,
  /// or the object.
  const CorruptedRecordError(String key, {this.cause})
    : super('Record corrupted', key: key);

  /// The parse failure that revealed the corruption.
  final Object? cause;

  @override
  String toString() =>
      'CorruptedRecordError($key${cause != null ? ', cause: $cause' : ''})';
}

/// A chunk of an encrypted object does not open: it was changed, moved or
/// damaged. For an object that the application's own encryptor wrote, it can also
/// mean another encryption key.
final class ChunkVerificationError extends StorageError {
  /// [key] is the object; [chunkIndex] the chunk that failed its MAC.
  const ChunkVerificationError(String key, this.chunkIndex)
    : super('Chunk MAC verification failed', key: key);

  /// The 0-based index of the chunk that failed verification.
  final int chunkIndex;

  @override
  String toString() => 'ChunkVerificationError($key, chunk $chunkIndex)';
}

/// The encrypted object's header is invalid or from an unsupported version.
final class InvalidHeaderError extends StorageError {
  /// [key] is the object with the bad header (or a placeholder when the
  /// key isn't known at parse time).
  const InvalidHeaderError(String key, {this.cause})
    : super('Invalid or unsupported encryption header', key: key);

  /// What made the header unreadable.
  final Object? cause;

  @override
  String toString() =>
      'InvalidHeaderError($key${cause != null ? ', cause: $cause' : ''})';
}

/// The wrapping key the application answered does not open this object's
/// wrapped data key.
///
/// It is another wrapping key, the object's record was changed, or the object
/// was put at this place from another one. Unlocking does not help.
final class EncryptionKeyRejectedError extends StorageError {
  /// [key] is the storage key of the object whose wrapped data key did not open.
  const EncryptionKeyRejectedError(String key)
    : super('The wrapping key does not open this object', key: key);

  @override
  String toString() => 'EncryptionKeyRejectedError($key)';
}

/// The object is encrypted in a form this cellar was not set up to decrypt.
final class UnsupportedEncryptionError extends StorageError {
  /// [key] is the object; [reason] says what is missing; [found] is the cipher
  /// or version number met, when there is one.
  const UnsupportedEncryptionError(
    String key, {
    required this.reason,
    this.found,
  }) : super(
         'The object is encrypted in a form this cellar does not open',
         key: key,
       );

  /// What is missing.
  final UnsupportedEncryptionReason reason;

  /// The cipher or version number met, or null.
  final int? found;

  @override
  String toString() =>
      'UnsupportedEncryptionError($key, ${reason.name}'
      '${found != null ? ', found: $found' : ''})';
}

/// Why this cellar cannot decrypt an encrypted object. A minor version
/// may add a value; switch with a default.
enum UnsupportedEncryptionReason {
  /// The object's cipher is not one the cellar was given.
  cipherNotGiven,

  /// A later version of cellar wrote the object in a form this one does not
  /// read.
  laterFormat,

  /// The application's own encryptor wrote the object, and the cellar was given
  /// no `EncryptorFormat` to read it with.
  encryptorNotGiven,
}

/// An unencrypted object stands where the bucket holds only encrypted ones.
///
/// The object was put there from outside cellar, or was written before the
/// bucket required encryption. Nothing of it is handed out.
final class UnencryptedObjectError extends StorageError {
  /// [key] is the unencrypted object.
  const UnencryptedObjectError(String key)
    : super(
        'An unencrypted object in a bucket that holds only encrypted ones',
        key: key,
      );

  @override
  String toString() => 'UnencryptedObjectError($key)';
}

/// The storage key contains invalid characters or structure.
///
/// Valid keys: segments separated by `/`. Each segment matches
/// `[a-zA-Z0-9][a-zA-Z0-9._-]*`. No path traversal (`.` or `..`),
/// no leading/trailing `/`, no consecutive `//`, no null bytes. A segment
/// shaped like a name cellar gives its own files is refused too in a call that
/// would create the key: `validateKey` lists those shapes. On the filesystem
/// every call refuses a key whose file is such a file of cellar's.
final class InvalidKeyError extends StorageError {
  /// [key] is the rejected key; `reason` names the violated rule.
  const InvalidKeyError(String key, super.reason) : super(key: key);

  @override
  String toString() => 'InvalidKeyError($key): $message';
}

/// A key cannot be created because it is longer than the store keeps. The
/// limit counts the characters of the key a backend is given, a scope's prefix
/// included, and is the same on every platform. A call that would create the
/// key is refused before anything is written. An object that is already stored
/// under a longer key can still be read, listed, overwritten and deleted.
///
/// A backend whose system refuses the path as too long throws this error too,
/// with [limit] null: the limit is then the system's own.
final class KeyTooLongError extends InvalidKeyError {
  /// [key] is the refused key, [length] its length in characters.
  KeyTooLongError(
    String key, {
    required this.length,
    this.limit,
    this.prefixed = false,
  }) : super(
         key,
         limit == null
             ? 'the system refused a key of $length characters as too long'
             : 'the key is $length characters long${prefixed ? ' with the '
                             'prefix of its scope' : ''}; a key may have $limit at '
                   'most',
       );

  /// The length of the key the refused call would create, in characters.
  final int length;

  /// The most characters a key may have, or null when the system refused the
  /// path and set the limit.
  final int? limit;

  /// Whether the key is counted with the prefix of a scope, which the caller
  /// did not type.
  final bool prefixed;

  @override
  String toString() => 'KeyTooLongError($key): $message';
}

/// A key cannot be created because it would be both an object and a folder
/// of objects.
///
/// An object is stored where its key says, so `a` and `a/x` cannot both hold
/// an object: a store that keeps an object as a file at its key's path has
/// one file named `a` or one folder named `a`, not both. Every store applies
/// the same limit, so an app that works in one works in the other. On the
/// filesystem an object an earlier build stored as `a.meta.json` stands in the way
/// of `a` too, whose metadata needs that file name.
/// The write did not happen and both objects are as they were. Delete one of
/// them, or choose another key.
final class KeyConflictError extends StorageError {
  /// [key] is the key that was refused; [conflictsWith] is the key of an
  /// object that stands in its way: the nearest ancestor of [key] that is an
  /// object, or, when [key] is the folder of other objects, one of them. For a
  /// volume that is copied or moved to a key that has a volume, it is [key]
  /// itself.
  const KeyConflictError(String key, {required this.conflictsWith})
    : super('Key conflicts with an existing object', key: key);

  /// The key of the object that stands in the way of [key].
  final String conflictsWith;

  @override
  String toString() => 'KeyConflictError($key): conflicts with $conflictsWith';
}

/// A write failed, for example for a missing permission or a device error. A
/// store with no space left throws the subtype [StorageFullError].
final class WriteError extends StorageError {
  /// [key] is the object whose write failed; [cause] the transport or
  /// filesystem error underneath.
  const WriteError(String key, {this.cause}) : super('Write failed', key: key);

  /// The underlying failure. On the filesystem backend it is a
  /// `FileSystemException` whose `path` is the file, and whose
  /// `osError.errorCode` is the system's code when the system refused the
  /// write. When cellar itself gave the write up, it can be a text that says
  /// why.
  final Object? cause;

  @override
  String toString() =>
      'WriteError($key${cause != null ? ', cause: $cause' : ''})';
}

/// A write failed, or the store could not open, because it has no room left.
///
/// The write did not happen: the object holds what it held before, or does
/// not exist. Free space, or tell the user, then write again. A store may
/// also refuse the write because its quota is used up.
final class StorageFullError extends WriteError {
  /// [key] is the object whose write was refused; [cause] the underlying
  /// failure.
  const StorageFullError(super.key, {super.cause});

  @override
  String toString() =>
      'StorageFullError($key${cause != null ? ', cause: $cause' : ''})';
}

/// A write gave up because another writer was at work on the key.
///
/// Nothing was stored and the store is whole: the object holds what it held
/// before, or does not exist. Try again later; the same call can succeed. A
/// call ends so when the lock of the key stays held by another for the store's
/// whole wait, when another write is still filling the file of a key under this
/// one (a write of `a` while `a/b` is being written), or when others changed the
/// object, or the one it is copied or moved from, on every try.
///
/// It does not say that the store is damaged or full. It is not a
/// [KeyConflictError] either, which stands until one of the two objects is
/// deleted, nor a store or a volume that something holds open
/// ([StoreHeldError], [VolumeInUseError]).
final class WriteBusyError extends WriteError {
  /// [key] is the key the call gave up at, the one it writes or the one it
  /// copies or moves from; [cause] says what was in its way.
  const WriteBusyError(super.key, {super.cause});

  @override
  String toString() =>
      'WriteBusyError($key${cause != null ? ', cause: $cause' : ''})';
}

/// A read operation failed: the store could not be read.
///
/// Thrown when the store itself refuses or fails the read: permission denied, a
/// device error, a connection to the store that was closed. A key that is not
/// there is never this: that is [ObjectNotFoundError], decided by whether the
/// key exists, not by the kind of failure the store reported.
final class ReadError extends StorageError {
  /// [key] is the object (or prefix) whose read failed; [cause] the
  /// transport or filesystem error underneath.
  const ReadError(String key, {this.cause}) : super('Read failed', key: key);

  /// The underlying failure. On the filesystem backend it is a
  /// `FileSystemException` whose `path` is the file, and whose
  /// `osError.errorCode` is the system's code when the system refused the
  /// read. When cellar itself gave the read up, because the object kept
  /// changing, or changed under it, it is a text that says so.
  final Object? cause;

  @override
  String toString() =>
      'ReadError($key${cause != null ? ', cause: $cause' : ''})';
}

/// The store could not be opened.
///
/// The store itself refused to open: the system or the page gave an error
/// with its own name and message before any object could be read. No object was
/// read or written. A store that cannot open because the disk is full, or its
/// quota is used up, is a [StorageFullError] instead. [causeName] and
/// [causeMessage] hold the system's own words, when it gave them. For a database that opens and lacks a part cellar
/// needs, [causeName] is null and [causeMessage] says what is missing.
final class StoreOpenError extends StorageError {
  /// [key] is the key or prefix of the call that needed the store, or the name
  /// of a bucket whose folder could not be found; [causeName] and
  /// [causeMessage] are the system's own words for the failure, when it gave
  /// them, and [cause] the failure underneath.
  const StoreOpenError({
    super.key,
    this.causeName,
    this.causeMessage,
    this.cause,
  }) : super('Store could not be opened');

  /// The name the system gave the failure, or null when it gave none.
  final String? causeName;

  /// The message the system gave the failure, or null when it gave none.
  final String? causeMessage;

  /// The underlying failure, as `ReadError.cause` holds it, or null when
  /// nothing of the system's lies underneath. On the filesystem backend it is a
  /// `FileSystemException`.
  final Object? cause;

  @override
  String toString() =>
      'StoreOpenError${key != null ? '($key)' : ''}'
      '${causeName != null || causeMessage != null ? ', cause: $causeName: $causeMessage' : ''}';
}

/// The store is held by an older build's tab, and the wait for it ran out.
///
/// The open of this build's store stays pending while an older tab holds the
/// database; a call that waited [waited] gave up and changed nothing. The open
/// goes on until the older tab lets go, so a later call works then. A store
/// that this build must repair waits in the same way for the other tabs that
/// hold it, those of this build included.
final class StoreHeldError extends StorageError {
  /// [waited] is the time from the moment the hold was noticed to the moment
  /// the call gave up.
  const StoreHeldError({super.key, required this.waited})
    : super('Store is held by an older build of this application');

  /// The time from the moment the hold was noticed to the moment the call gave
  /// up.
  final Duration waited;

  @override
  String toString() =>
      'StoreHeldError${key != null ? '($key)' : ''}, waited ${waited.inMilliseconds} ms';
}

/// The store is newer than this build of cellar, or a newer build has limited
/// what this build may do with it.
///
/// Thrown when a build uses a store that carries a format version above the
/// versions this build knows: an old tab beside a newer one, or a downgrade.
/// Thrown too when a newer build has written into the store that this build
/// must not use it, or, with [readable] true, that this build may read it and
/// must not change it. The object the call names was not changed.
final class IncompatibleStoreError extends StorageError {
  /// [found] is the store's format version; this build opens versions
  /// [opensOldest] to [opensNewest]. [key] names the mark or key when one is
  /// known.
  IncompatibleStoreError({
    super.key,
    required this.found,
    required this.opensOldest,
    required this.opensNewest,
    this.readable = false,
    this.requiredMinor,
    this.buildMinor,
  }) : super(_messageOf(requiredMinor, readable));

  /// The message of a store refusal: a newer major, or a `writer` or `reader`
  /// gate that a newer build set.
  static String _messageOf(int? requiredMinor, bool readable) {
    if (requiredMinor == null) return 'Store is newer than this build';
    return readable
        ? 'A newer build has said that this build may read the store and must '
              'not change it'
        : 'A newer build has said that this build must not use the store for '
              'now';
  }

  /// The store's format version.
  final int found;

  /// The oldest format version this build opens.
  final int opensOldest;

  /// The newest format version this build opens.
  final int opensNewest;

  /// True when this build may read the store and must not change it.
  final bool readable;

  /// The minor a `writer` or `reader` gate of the store's mark asks for, when
  /// a gate refused; null when the store's major is too new.
  final int? requiredMinor;

  /// This build's minor for the format, when [requiredMinor] is given.
  final int? buildMinor;

  @override
  String toString() {
    final head = 'IncompatibleStoreError${key != null ? '($key)' : ''}';
    if (requiredMinor == null) {
      return '$head: the store is at version $found, newer than '
          '$opensOldest..$opensNewest which this code opens';
    }
    return '$head: $message, needs minor $requiredMinor, this build is '
        '$buildMinor';
  }
}

/// A change was made conditional on the state of an object, and the object
/// is not in that state.
///
/// Thrown by a write with `ifAbsent` or `ifMatch`, and by a delete or a
/// metadata change with `ifMatch`. Nothing was changed: the object, its
/// etag and its time are as they were. Read the object again and decide
/// again; `Cellar.patchMetadata` does it for you.
///
/// A move that copies the object and then deletes the source throws it too,
/// for a source that was changed after it was copied. The copy is then at the
/// destination, and the source stays with its newer version.
final class PreconditionFailedError extends StorageError {
  /// [key] is the object the condition named. [expected] is the etag the
  /// caller asked for, null when the condition was `ifAbsent`. [actual] is
  /// the etag the object has now, null when the key holds no object.
  const PreconditionFailedError(String key, {this.expected, this.actual})
    : super('Precondition failed', key: key);

  /// The etag the change was conditional on; null for `ifAbsent`.
  final String? expected;

  /// The etag of the object now; null when the key holds no object.
  final String? actual;

  @override
  String toString() =>
      'PreconditionFailedError($key, expected: $expected, actual: $actual)';
}

/// The stack was asked for something its backend does not offer.
///
/// Every optional ability of a backend is a field of `BackendCapabilities`,
/// present or absent, and absence is declared, never thrown from inside an
/// operation. The layer the application talks to turns a call that needs an
/// absent ability into this error, before it changes anything. A backend
/// itself throws it for a write, a delete or a metadata change that carries
/// `ifAbsent` or `ifMatch` when its `capabilities.conditions` is false. It
/// never performs such a call without the condition: a caller that asked for
/// "only if unchanged" is never given "whatever the state". A backend with no
/// encryption layer throws it for a write that carries `encrypt: true`, before
/// a byte is stored: a caller that asked for an encrypted object is never given
/// an unencrypted one. A backend that hosts volumes throws it too, for a volume
/// it cannot make or copy in the form it has.
///
/// It is a mistake of the calling code, so it is an [Error] and not a
/// [StorageError]: `on StorageError` does not catch it. Ask the backend's
/// `capabilities` before the call, or know the stack you built.
final class CapabilityMissingError extends Error {
  /// [capability] is the name of the `BackendCapabilities` field that is
  /// absent; [backend] names the stack that lacks it, for the
  /// message a developer reads; [needed] says in a sentence what asked for it.
  /// [key] is the object or volume the call named, or null for a call that
  /// names none.
  CapabilityMissingError({
    this.key,
    required this.capability,
    required this.backend,
    this.needed,
  });

  /// The object or volume the call named, or null for a call that names none.
  final String? key;

  /// The name of a `BackendCapabilities` field.
  final String capability;

  /// A label for the backend that lacks it (its class name).
  final String backend;

  /// What needed the capability, or null when the call itself is the answer.
  final String? needed;

  @override
  String toString() =>
      'CapabilityMissingError($key): $backend has no $capability'
      '${needed == null ? '' : ' ($needed)'}';
}

/// A volume cannot be deleted, moved or copied while an engine uses it.
///
/// Thrown by a delete or a move of a volume when the system refuses to rename
/// the volume's folder because files in it are open, and by a copy of a volume
/// that is a folder when a file in it changed during the copy. A move that has
/// to copy the folder throws it for that reason too. Nothing was changed:
/// the volume is whole and usable at its place. Close the engine,
/// then ask again. A bulk operation deletes every volume that does not refuse
/// and then throws one of these naming those that did.
final class VolumeInUseError extends StorageError {
  /// [keys] are the volumes that refused, at least one. [key] is the first.
  VolumeInUseError(List<String> keys)
    : keys = List.unmodifiable(keys),
      super('A volume is open in an engine', key: keys.first);

  /// Every volume that refused, in the order they were tried.
  final List<String> keys;

  @override
  String toString() => 'VolumeInUseError(${keys.join(', ')})';
}

/// Thrown by `Cellar.dispose` when the lifecycle work of a bucket (a pass, a
/// sweep of leftovers or the save of its record) does not stop within the
/// bound its runner was given. The store is slow or stuck; the program is not
/// wrong, so this is a storage error, catchable as one. [step] is what the
/// work was doing when the bound ran out.
final class LifecycleStopTimeoutError extends StorageError {
  /// [bucket] is the bucket whose work did not stop, [step] what it was doing,
  /// and [bound] the time it was given.
  LifecycleStopTimeoutError({
    required this.bucket,
    required this.step,
    required this.bound,
  }) : super(
         'the lifecycle of bucket "$bucket" did not stop its pass within '
         '$bound; the pass was $step',
       );

  /// The bucket whose work did not stop.
  final String bucket;

  /// What the work was doing when the bound ran out.
  final String step;

  /// The time the runner gave the work to stop.
  final Duration bound;
}
