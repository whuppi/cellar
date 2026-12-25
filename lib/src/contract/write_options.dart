/// Options for write operations.
///
/// Controls encryption behavior, content type, custom metadata, and whether
/// the write is conditional on the state of the key.
///
/// ## Encryption control
///
/// The [encrypt] field gives callers explicit per-write control:
/// - `true`: always encrypt. Fails if no encryptor is configured.
/// - `false`: always plaintext, even when encryption is configured.
/// - `null` (default): defer to the `EncryptedBackend.encryptByDefault`
///   decorator's policy, which in turn comes from
///   `CellarEncryption.encryptByDefault` passed to the `Cellar`
///   constructor.
///
/// ## Examples
///
/// ```dart
/// // Encrypt explicitly (fails if encryption not configured):
/// backend.write(key, bytes, WriteOptions(encrypt: true));
///
/// // Plaintext, regardless of default:
/// backend.write(key, bytes, const WriteOptions.plaintext());
///
/// // Defer to the configured default:
/// backend.write(key, bytes);
/// ```
//
// DESIGN NOTE — encryption is per-write, not per-backend or per-scope.
//
// An earlier API had the backend parse the key string to decide whether
// to encrypt (e.g. keys containing "media/" were encrypted). That
// coupled the backend to a specific key-naming convention and made it
// impossible to write a plaintext cache file under a "media/" prefix.
// Now the caller decides explicitly. `encrypt: null` defers to the
// EncryptedBackend's `encryptByDefault`, so apps that encrypt
// everything don't need to pass WriteOptions on every call.
final class WriteOptions {
  /// Defaults: defer encryption to the backend policy, no content type,
  /// no metadata, no progress reporting, no condition.
  ///
  /// [ifAbsent] and [ifMatch] cannot both be given.
  const WriteOptions({
    this.encrypt,
    this.encryptionKey,
    this.contentType,
    this.metadata = const {},
    this.onProgress,
    this.ifAbsent = false,
    this.ifMatch,
    this.agedFrom,
  }) : assert(
         !ifAbsent || ifMatch == null,
         'ifAbsent and ifMatch cannot be given together',
       );

  /// Write as plaintext — explicitly no encryption.
  const WriteOptions.plaintext({
    this.contentType,
    this.metadata = const {},
    this.onProgress,
    this.ifAbsent = false,
    this.ifMatch,
    this.agedFrom,
  }) : encrypt = false,
       encryptionKey = null,
       assert(
         !ifAbsent || ifMatch == null,
         'ifAbsent and ifMatch cannot be given together',
       );

  /// Write encrypted — explicitly request encryption with resolved key.
  const WriteOptions.encrypted({
    this.contentType,
    this.metadata = const {},
    this.onProgress,
    this.ifAbsent = false,
    this.ifMatch,
    this.agedFrom,
  }) : encrypt = true,
       encryptionKey = null,
       assert(
         !ifAbsent || ifMatch == null,
         'ifAbsent and ifMatch cannot be given together',
       );

  /// Write only when the key holds no object. Otherwise the write throws
  /// `PreconditionFailedError` and changes nothing: "create once".
  ///
  /// Needs a backend with `capabilities.conditions`; any other throws
  /// `CapabilityMissingError`. Not together with [ifMatch].
  final bool ifAbsent;

  /// Write only when the object at the key has this `ObjectInfo.etag`.
  /// A key that holds no object, or an object of another etag, throws
  /// `PreconditionFailedError` and changes nothing: "write if nobody changed
  /// it since I looked".
  ///
  /// Needs a backend with `capabilities.conditions`; any other throws
  /// `CapabilityMissingError`. Not together with [ifAbsent].
  final String? ifMatch;

  /// Whether to encrypt this object.
  ///
  /// - `true`: always encrypt. A stack with no encryption layer throws
  ///   `CapabilityMissingError`, and a layer whose resolver has no key throws
  ///   `EncryptionKeyMissingError`; nothing is stored.
  /// - `false`: always plaintext.
  /// - `null`: defer to the `EncryptedBackend`'s default policy. If no
  ///   `EncryptedBackend` is in the stack at all, this is plaintext.
  final bool? encrypt;

  /// Explicit per-call encryption key.
  ///
  /// When null (the default), the `EncryptedBackend` looks the key up
  /// via its `EncryptionKeyResolver`. Only meaningful when this write
  /// will be encrypted (either [encrypt] is `true` or the default
  /// resolves to encrypt).
  final Object? encryptionKey;

  /// Content type (MIME type, e.g. "image/png", "audio/mpeg").
  final String? contentType;

  /// Custom metadata to store alongside the file.
  final Map<String, String> metadata;

  /// Optional progress callback for streaming writes.
  ///
  /// Called periodically with the bytes written so far and the total when
  /// known — `totalBytes` is null while the total is unknown (streaming
  /// input has no length until it ends).
  ///
  /// Progress is reported in the CALLER's byte space: an encrypted write
  /// reports plaintext bytes consumed, not ciphertext bytes landed, so a
  /// progress bar over the source size stays accurate.
  ///
  /// Only meaningful for `StorageBackend.writeStream`. `StorageBackend.write`
  /// has one buffer and no progress to report: the filesystem and the part
  /// store do not call it there, and IndexedDB calls it once, with the whole
  /// size.
  ///
  /// It only hears: a throw goes to the zone's uncaught-error handler and does
  /// not stop the write. To stop a write, end its source stream with an error.
  final void Function(int bytesWritten, int? totalBytes)? onProgress;

  /// The time the object ages from, in UTC, stored with the object as its
  /// `ObjectInfo.agedFrom`, or null when it gets no stamp and ages from its
  /// last-modified time.
  ///
  /// A write through `Cellar` gets the time the cellar believes, in every
  /// bucket, with an age rule or without one; a caller that writes a backend
  /// or a `StorageScope` of its own leaves it null unless it stamps the object
  /// itself.
  final DateTime? agedFrom;

  /// Create a copy with some fields replaced.
  WriteOptions copyWith({
    bool? encrypt,
    Object? encryptionKey,
    String? contentType,
    Map<String, String>? metadata,
    void Function(int bytesWritten, int? totalBytes)? onProgress,
    bool? ifAbsent,
    String? ifMatch,
    DateTime? agedFrom,
  }) => WriteOptions(
    encrypt: encrypt ?? this.encrypt,
    encryptionKey: encryptionKey ?? this.encryptionKey,
    contentType: contentType ?? this.contentType,
    metadata: metadata ?? this.metadata,
    onProgress: onProgress ?? this.onProgress,
    ifAbsent: ifAbsent ?? this.ifAbsent,
    ifMatch: ifMatch ?? this.ifMatch,
    agedFrom: agedFrom ?? this.agedFrom,
  );
}
