import 'dart:typed_data';

import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/write_options.dart';

/// Platform-agnostic object storage interface.
///
/// Every backend in cellar (the local filesystem, IndexedDB and the part
/// store) and every decorator (`EncryptedBackend`, `ForwardingBackend`,
/// `ChunkedBackendUpgrade`) implements this interface.
/// `Cellar` orchestrates one or more backends; backends themselves are
/// flat key/value stores that know nothing about buckets or scoping.
///
/// All keys are `/`-separated paths (e.g. `"user/u1/photos/sunset"`).
/// Each segment must match `[a-zA-Z0-9][a-zA-Z0-9._-]*`. No path
/// traversal (`.` or `..`), no leading or trailing `/`, no consecutive
/// `//`, no null bytes, no characters unsafe on Windows
/// (`\ : * ? " < > |`). See `validateKey` for the full rules.
///
/// A key whose last segment begins with `.cellar-` is reserved to cellar's own
/// layers, which keep their records under such names. A backend stores, lists
/// and deletes it as any other key, and never refuses it. Code that uses a
/// backend directly never writes one: `Cellar` would hide it.
///
/// Stream-first: [readStream] and [writeStream] are the primary paths;
/// [read] and [write] hold the whole object in memory and are for small
/// files.
///
/// ## Cross-backend contract
///
/// Every method here MUST be implementable by every backend cellar
/// supports. If a feature can't honor that contract on every backend,
/// it is a field of `BackendCapabilities`, never a method here.
///
/// When non-Dart code needs to consume stored bytes (FFI, OS file
/// pickers, browser APIs taking a URL, native plugins taking a `File`),
/// use `ObjectMaterializer.materialize`, which a backend offers as
/// `capabilities.materializer`. It returns a platform-local handle — file
/// path on native, Blob URL on web — and is absent on a backend with no file
/// or URL to point at.
///
/// ## Concurrency
///
/// Every backend cellar ships is safe for operations on one key at the same
/// time inside one backend instance: each mutation lands whole and the last
/// to commit wins, and a read that has started finishes on the object it
/// started on, even when the key is overwritten or deleted meanwhile. The one
/// exception is a read in a bucket with encryption: before it hands out a byte
/// it can start again on the new object, and it throws `ReadError` when the
/// object keeps changing. Several
/// instances on one store are covered where the backend says so: the
/// filesystem backend across isolates and processes, and `IndexedDbBackend`
/// across the tabs and workers of an origin in a secure context. A backend
/// you write yourself promises what its own documentation says.
///
/// ## Method surface
///
/// ```
/// write / writeStream    — store bytes at a key
/// read / readStream      — retrieve bytes by key
/// readRange              — partial read (byte range)
/// head / exists          — metadata / presence without body
/// delete / deletePrefix  — remove by key or prefix
/// listPage               — enumerate keys under prefix, a page at a time
/// copy                   — duplicate from one key to another
/// walk                   — enumerate keys under prefix, as a stream
/// replaceMetadata        — change content-type / metadata in place
/// dispose                — end the backend, and only what it built
/// capabilities           — getter: what the backend offers beyond these
/// ```
///
/// Implementations shipped with cellar:
/// - `FileSystemBackend` — `dart:io` filesystem (native)
/// - `IndexedDbBackend` — IndexedDB (web)
/// - `EncryptedBackend` — transparent encryption decorator
/// - `PartStoreBackend` — splits objects over a store that caps a value
///
/// A returned write of a backend of your own should survive a power cut:
/// `Cellar.move` into another bucket deletes the source once the copy's write
/// has returned.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
//
// DESIGN NOTES — read before modifying this interface.
//
// 1. No filesystem paths on regular CRUD. No resolveAbsolutePath(),
//    no getFilePath(). Paths leak the local backend's implementation
//    detail. IndexedDB has no paths; remote stores have none. When non-Dart
//    code needs to consume stored bytes, use the `materializer` capability —
//    it returns a platform-local handle (blob URL on web, a hard link of the
//    file on native) on a backend that has one.
//
// 2. No disk-space queries. `availableDiskSpace()` was always a lie —
//    IndexedDB can't report it, and native answers vary by OS quota.
//    Callers should handle StorageFullError instead.
//
// 3. Stream-first. `writeStream`/`readStream` are the primary paths.
//    `write`/`read` buffer internally and exist for small-file
//    convenience. Every method must work with constant memory — no
//    "read entire file to do X" hidden inside the backend.
//
// 4. WriteOptions, not implicit encryption. The old API parsed the key
//    string to decide whether to encrypt. That coupled the backend to
//    a specific key format. Now the caller says encrypt: true/false/null
//    explicitly. The backend never inspects the key string.
//
// 5. No method beyond these. Every method must be implementable by local
//    filesystem, IndexedDB, a remote store. If a method only works on one
//    backend, it doesn't belong here.
abstract interface class StorageBackend {
  // ── Write ──

  /// Write a byte stream with optional write options.
  ///
  /// Creates parent structure if needed. Replaces any existing object.
  /// Primary write path: it holds a small part of the body at a time.
  ///
  /// [options] controls encryption, content type, and metadata, and may make
  /// the write conditional: `ifAbsent` writes only to a key that holds no
  /// object, `ifMatch` only over an object of that `ObjectInfo.etag`. A
  /// condition that does not hold throws `PreconditionFailedError` and
  /// changes nothing; the check is part of the commit, so no other change of
  /// the key lands between it and the write. A backend whose
  /// `capabilities.conditions` is false throws `CapabilityMissingError`
  /// for a write that carries one. Both together is an [ArgumentError].
  ///
  /// A backend that limits an object's metadata refuses a write above the limit
  /// with `WriteError` and stores nothing. For an encrypted object the
  /// encryption layer adds one entry, `cellar.enc.seal`, of at most 259 bytes
  /// with its name; a backend with a limit counts it at that length whatever
  /// its present length, so that the object can always be moved.
  ///
  /// [byteStream] may be of a narrower type, as a `Stream<Uint8List>` is. Dart
  /// checks `byteStream.transform` against the type the stream has, so read it
  /// with `await for`, or bind the transformer: `transformer.bind(byteStream)`.
  ///
  /// An object that cannot be read is an object like any other here: a write
  /// with no condition replaces it, `ifAbsent` finds it there, and `ifMatch`
  /// fails, since its etag cannot be compared. The same holds for [delete], and
  /// for a [copy] onto it.
  ///
  /// Throws `KeyConflictError`, and writes nothing, when [key] is below an
  /// object (`a/x` while `a` is an object) or is the key of a folder of
  /// objects (`a` while `a/x` is an object). Every backend applies this rule,
  /// as does [write] and the destination of [copy].
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]);

  /// Write bytes that are already in memory, with the rules of [writeStream].
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]);

  // ── Read ──

  /// Read as a byte stream. Primary read path.
  ///
  /// Each list it gives belongs to the caller, who may keep it or write over it:
  /// the backend neither reads nor changes it afterwards.
  Stream<List<int>> readStream(String key);

  /// Read entire contents as bytes, held in memory: the bytes [readStream]
  /// gives.
  Future<Uint8List> read(String key);

  /// Read a byte range.
  ///
  /// Returns bytes starting at [start] with the given [length]. For
  /// an encrypted object only the overlapping chunks are decrypted, and a
  /// store that keeps a body in parts reads only the overlapping parts.
  ///
  /// A range that runs past the end is cut at the end. A `start` at or past
  /// the end answers no bytes.
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  });

  // ── Metadata ──

  /// Get object metadata without reading the body (HeadObject).
  ///
  /// Returns null if the key does not exist.
  Future<ObjectInfo?> head(String key);

  /// Whether [key] holds an object, one that [head] cannot read included.
  Future<bool> exists(String key);

  // ── Delete ──

  /// Delete a single object.
  ///
  /// With [ifMatch] the object is deleted only when its `ObjectInfo.etag`
  /// is that one; a key that holds no object, or another etag, throws
  /// `PreconditionFailedError` and changes nothing. Without it, a missing key
  /// is a silent success. A backend whose `capabilities.conditions` is false
  /// throws `CapabilityMissingError` when [ifMatch] is given.
  ///
  /// When the delete completes while a streamed write of [key] is still filling,
  /// the write then commits as a write of a missing key does.
  Future<void> delete(String key, {String? ifMatch});

  /// Delete every object whose key starts with [prefix] (batch delete).
  ///
  /// Prefixes are RAW string prefixes, S3-style — the same rule on every
  /// backend. `deletePrefix('photos')` removes `photos/a` AND
  /// `photos_old/b` AND `photos2`; end the prefix with `/` to scope to a
  /// pseudo-directory: `deletePrefix('photos/')` removes only `photos/*`.
  /// The empty prefix deletes every object. Volumes stay.
  ///
  /// A streamed write under [prefix] that is still filling commits after the
  /// delete, or fails with `WriteError` and stores nothing. The filesystem can
  /// fail it; IndexedDB and a part store commit it.
  Future<void> deletePrefix(String prefix);

  // ── List ──

  /// Up to [limit] objects whose key begins with [prefix] (the raw prefix
  /// rule of [deletePrefix]), and a cursor for the rest. This is the way to
  /// enumerate a large bucket: a page holds at most [limit] entries, so a walk
  /// never holds the whole bucket. Pass the cursor back, with the same
  /// [prefix], to continue; a null cursor in the answer means the walk is
  /// complete.
  ///
  /// The cursor is opaque: it means something only to the backend that made
  /// it, for the same prefix. A [limit] below 1, or a cursor this backend
  /// cannot read, throws [ArgumentError].
  ///
  /// An object that exists for the whole walk is returned exactly once. One
  /// written, replaced or deleted while the walk runs may be seen or missed,
  /// and an entry for one that is replaced may carry either version's facts,
  /// or none of its metadata. No order is promised. A page may hold fewer than
  /// [limit] entries, and may hold none while its cursor is not null.
  ///
  /// An entry carries the bytes the object occupies in the store, not its
  /// logical size. With [withInfo] false, each entry's `info` is null, and a
  /// store that keeps an object's metadata in a file of its own does not read
  /// it. With [withInfo] true, each entry's `info` is what [head] answers for
  /// the object the entry describes (same size, content type, metadata, time,
  /// `encrypted` and etag), produced in the same pass as the entry:
  ///
  /// - `info.key` equals the entry's key;
  /// - the cursor and the set of entries do not depend on [withInfo];
  /// - an object gone between the walk and the read of its information is
  ///   left out of the page;
  /// - an object whose information cannot be read keeps its entry, with a null
  ///   `info`; [head] of its key names the error. It is the only null under
  ///   [withInfo].
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  });

  /// The objects under [prefix] (raw string prefix) in one pass, in no
  /// promised order: each folder of the store is read once, however many
  /// entries the caller takes. A walk is not resumable; [listPage] is the
  /// resumable form. `Cellar.list` sorts.
  ///
  /// The entries follow the same rules as [listPage], and [withInfo] is as
  /// there. Nothing is held between two entries: a walk the caller has paused
  /// holds no lock and no open folder, and cancelling it stops the reads.
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false});

  // ── Copy ──

  /// Copy an object, including its metadata.
  ///
  /// Local: filesystem-level copy. Remote: server-side `CopyObject`. The
  /// metadata travels with the body. Encrypted: the copy stays encrypted, with
  /// its data key sealed for the new place; it fails with
  /// `EncryptionKeyMissingError` when the application gives no wrapping key for
  /// one of the two places.
  Future<void> copy(String sourceKey, String destKey);

  // ── Metadata update ──

  /// Update metadata for an existing object without touching its bytes.
  ///
  /// - Local: rewrites the `.meta.json` sidecar.
  /// - IndexedDB: re-reads the record and writes it back with the
  ///   updated metadata fields.
  /// - A remote store: copy-to-itself with new metadata (when it has no
  ///   in-place metadata update).
  ///
  /// With [ifMatch] the change is made only when the object's
  /// `ObjectInfo.etag` is that one; a key that holds no object, or another
  /// etag, throws `PreconditionFailedError` (never `ObjectNotFoundError`)
  /// and changes nothing. A backend whose `capabilities.conditions` is false
  /// throws `CapabilityMissingError` when [ifMatch] is given.
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  });

  // ── Capabilities ──

  /// What this backend can do beyond this interface.
  ///
  /// Fixed for the life of the backend: read it once, never probe by
  /// calling. A backend that offers nothing extra answers
  /// `BackendCapabilities.none()`; a decorator builds its value from its
  /// inner backend's. A backend that shares its store with other instances
  /// and can count their commits offers `otherWriters`; without it the
  /// lifecycle runner trusts the reports of this instance alone.
  BackendCapabilities get capabilities;

  // ── Lifecycle ──

  /// Release the resources this backend itself constructed (database
  /// connections, HTTP clients). Idempotent — safe to call twice. Every
  /// method except [dispose] throws [StateError] afterwards. A method that
  /// answers a stream may throw it from the call, or give it as the first event
  /// of the stream, and a caller is ready for both. A dispose completes after
  /// the work this backend started by itself has stopped. The filesystem
  /// backend waits for that work, and for the calls that still run, five
  /// seconds at most. The encryption layer does not wait for the one call of its
  /// inner backend that its opening step may be held in, and begins no other.
  ///
  /// Ownership rule: a backend disposes ONLY what it created. Decorators
  /// (`EncryptedBackend`, `ForwardingBackend`, `ChunkedBackendUpgrade`) never dispose the backend
  /// they wrap — whoever constructed the inner backend disposes it.
  /// `Cellar.dispose()` follows the same rule: it disposes the backends it
  /// built, and leaves `Cellar.withBackends`-provided ones to the caller.
  Future<void> dispose();
}
