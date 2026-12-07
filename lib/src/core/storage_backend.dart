import 'dart:typed_data';

import 'package:cellar/src/core/backend_capabilities.dart';
import 'package:cellar/src/core/list_page.dart';
import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/core/write_options.dart';

/// Platform-agnostic object storage interface.
///
/// Every backend in cellar (local filesystem, IndexedDB, plus the
/// `Encrypted` and `Chunked` decorators) implements this interface.
/// `Cellar` orchestrates one or more backends; backends themselves are
/// flat key/value stores that know nothing about buckets or scoping.
///
/// All keys are `/`-separated paths (e.g. `"user/u1/photos/sunset"`).
/// Each segment must match `[a-zA-Z0-9][a-zA-Z0-9._-]*`. No path
/// traversal (`.` or `..`), no leading or trailing `/`, no consecutive
/// `//`, no null bytes, no characters unsafe on Windows
/// (`\ : * ? " < > |`). See `validateKey` for the full rules.
///
/// Stream-first: [readStream] and [writeStream] are the primary paths;
/// [read] and [write] are convenience wrappers that buffer internally
/// for small files.
///
/// ## Cross-backend contract
///
/// Every method here MUST be implementable by every backend cellar
/// supports. If a feature can't honor that contract on every backend,
/// it doesn't belong on this interface — push it onto the concrete
/// backend or onto a decorator — never onto this interface.
///
/// When non-Dart code needs to consume stored bytes (FFI, OS file
/// pickers, browser APIs taking a URL, native plugins taking a `File`),
/// use [materialize]. It returns a platform-local handle — file path
/// on native, Blob URL on web — and works on every backend.
///
/// ## Concurrency
///
/// Every backend cellar ships is safe for operations on one key at the same
/// time inside one backend instance: each mutation lands whole and the last
/// to commit wins, and a read that has started finishes on the object it
/// started on, even when the key is overwritten or deleted meanwhile. Several
/// instances on one store are covered where the backend says so: the
/// filesystem backend across isolates and processes, and `IndexedDbBackend`
/// across the tabs and workers of an origin in a secure context. A backend
/// you write yourself promises what its own documentation says.
///
/// ## Method surface (14 methods)
///
/// ```
/// write / writeStream    — store bytes at a key
/// read / readStream      — retrieve bytes by key
/// readRange              — partial read (byte range)
/// head / exists          — metadata / presence without body
/// delete / deletePrefix  — remove by key or prefix
/// list / listPage        — enumerate keys under prefix, whole / a page
/// copy                   — duplicate from one key to another
/// updateMetadata         — change content-type / metadata in place
/// materialize            — platform-local handle for non-Dart code
/// ```
///
/// Implementations shipped with cellar:
/// - `FileSystemBackend` — `dart:io` filesystem (native)
/// - `IndexedDbBackend` — IndexedDB (web)
/// - `EncryptedBackend` — transparent encryption decorator
/// - `ChunkedBackend` — chunk-and-manifest decorator
//
// DESIGN NOTES — read before modifying this interface.
//
// 1. No filesystem paths on regular CRUD. No resolveAbsolutePath(),
//    no getFilePath(). Paths leak the local backend's implementation
//    detail. IndexedDB has no paths; remote stores have none. When non-Dart
//    code needs to consume stored bytes, use [materialize] — it
//    returns a platform-local handle abstracted across every backend
//    (blob URL on web, original path on local files).
//
// 2. No disk-space queries. `availableDiskSpace()` was always a lie —
//    IndexedDB can't report it, and native answers vary by OS quota.
//    Callers should handle WriteError (disk full) instead.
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
// 5. 14 methods, not more. Every method must be implementable by local
//    filesystem, IndexedDB, a remote store. If a method only works on one
//    backend, it doesn't belong here.
abstract interface class StorageBackend {
  // ── Write ──

  /// Write a byte stream with optional write options.
  ///
  /// Creates parent structure if needed. Replaces any existing object.
  /// Primary write path — [write] delegates to this.
  ///
  /// [options] controls encryption, content type, and metadata, and may make
  /// the write conditional: `ifAbsent` writes only to a key that holds no
  /// object, `ifMatch` only over an object of that `ObjectInfo.version`. A
  /// condition that does not hold throws `PreconditionFailedError` and
  /// changes nothing; the check is part of the commit, so no other change of
  /// the key lands between it and the write. A backend whose
  /// `capabilities.conditions` is false throws `ConditionsUnsupportedError`
  /// for a write that carries one. Both together is an [ArgumentError].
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

  /// Write bytes. Convenience wrapper over [writeStream].
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]);

  // ── Read ──

  /// Read as a byte stream. Primary read path.
  Stream<List<int>> readStream(String key);

  /// Read entire contents as bytes. Convenience wrapper over [readStream].
  Future<Uint8List> read(String key);

  /// Read a byte range.
  ///
  /// Returns bytes starting at [start] with the given [length]. For
  /// encrypted files, only the overlapping chunks are decrypted; for
  /// chunked files, only the overlapping chunk records are read.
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

  /// Check if a key exists. Convenience for `(await head(key)) != null`.
  Future<bool> exists(String key);

  // ── Delete ──

  /// Delete a single object.
  ///
  /// With [ifMatch] the object is deleted only when its `ObjectInfo.version`
  /// is that one; a key that holds no object, or another version, throws
  /// `PreconditionFailedError` and changes nothing. Without it, a missing key
  /// is a silent success. A backend whose `capabilities.conditions` is false
  /// throws `ConditionsUnsupportedError` when [ifMatch] is given.
  Future<void> delete(String key, {String? ifMatch});

  /// Delete every object whose key starts with [prefix] (batch delete).
  ///
  /// Prefixes are RAW string prefixes, S3-style — the same rule on every
  /// backend. `deletePrefix('photos')` removes `photos/a` AND
  /// `photos_old/b` AND `photos2`; end the prefix with `/` to scope to a
  /// pseudo-directory: `deletePrefix('photos/')` removes only `photos/*`.
  /// The empty prefix deletes everything.
  Future<void> deletePrefix(String prefix);

  // ── List ──

  /// List every object whose key starts with [prefix], with full metadata.
  ///
  /// Same RAW string-prefix rule as [deletePrefix]: `list('photos')`
  /// matches `photos/a`, `photos_old/b`, and `photos2`; `list('photos/')`
  /// matches only `photos/*`. The empty prefix lists everything.
  Future<List<ObjectInfo>> list(String prefix);

  /// Up to [limit] objects whose key begins with [prefix] (the raw prefix
  /// rule of [list]), and a cursor for the rest. Pass the cursor back, with
  /// the same [prefix], to continue; a null cursor in the answer means the
  /// walk is complete. This is the way to enumerate a large bucket: a page
  /// holds at most [limit] entries, so a walk never holds the whole bucket.
  ///
  /// The cursor is opaque: it means something only to the backend that made
  /// it, for the same prefix. A [limit] below 1, or a cursor this backend
  /// cannot read, throws [ArgumentError].
  ///
  /// An object that exists for the whole walk is returned exactly once. One
  /// written, replaced or deleted while the walk runs may be seen or missed.
  /// No order is promised. A page may hold fewer than [limit] entries, and
  /// may hold none while its cursor is not null.
  ///
  /// An entry carries the bytes the object occupies in the store, not its
  /// logical size, and no metadata, so a page costs no read of an object's
  /// metadata: use [head] for one object's size and metadata, or [list] for
  /// a small bucket with metadata.
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  });

  // ── Copy ──

  /// Copy an object, including its metadata.
  ///
  /// Local: filesystem-level copy. Encrypted: re-encrypts when the
  /// destination resolves to a different encryption key. Remote: server-
  /// side `CopyObject`. The metadata travels with the body.
  Future<void> copy(String sourceKey, String destKey);

  // ── Metadata update ──

  /// Update metadata for an existing object without touching its bytes.
  ///
  /// Used after streaming writes where some metadata field (e.g. the
  /// original-plaintext size for an encrypted file) is only known once
  /// the stream completes.
  ///
  /// - Local: rewrites the `.meta.json` sidecar.
  /// - IndexedDB: re-reads the record and writes it back with the
  ///   updated metadata fields.
  /// - A remote store: copy-to-itself with new metadata (when it has no
  ///   in-place metadata update).
  ///
  /// With [ifMatch] the change is made only when the object's
  /// `ObjectInfo.version` is that one; a key that holds no object, or another
  /// version, throws `PreconditionFailedError` (never `FileNotFoundError`)
  /// and changes nothing. A backend whose `capabilities.conditions` is false
  /// throws `ConditionsUnsupportedError` when [ifMatch] is given.
  Future<void> updateMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  });

  // ── Materialize ──

  /// Make a stored object available as a platform-local accessible resource.
  ///
  /// Returns a [MaterializedFile]: on native a file, with its filesystem
  /// `path` (usable for FFI, platform channels, native plugins
  /// taking a `File`/path, OS file dialogs, mmap); on web a Blob URL in `uri`
  /// (usable in `<audio>`/`<img>`/`<video>` `src`, `fetch()`, anchor
  /// downloads, Web Workers). Either is LOCAL to this device — it
  /// MUST NOT be persisted, synced, or shared across devices.
  ///
  /// ## Parameters
  ///
  /// [decrypt] — if `true` and the underlying file is encrypted, the
  /// materialized file contains plaintext. If `false`, the raw stored bytes
  /// (possibly ciphertext) are returned. For unencrypted files the flag has
  /// no effect. Default: `true` (callers usually want readable content).
  ///
  /// [exclusive] — if `true`, the caller gets a private copy they may
  /// modify or delete. If `false`, the caller gets shared access; on the
  /// filesystem this is a hard link to the stored file (no copy), which a
  /// write or a delete of the key does not change. Default: `false`.
  ///
  /// ## Behavior matrix
  ///
  /// | Backend   | encrypted? | decrypt | exclusive | Result                        |
  /// |-----------|-----------|---------|-----------|-------------------------------|
  /// | Local     | no        | any     | false     | Hard link to the stored file (no copy); where links are refused, the path of an open descriptor on Linux and Android, the object's own path elsewhere |
  /// | Local     | no        | any     | true      | Copy in the bucket's handles folder |
  /// | Local     | yes       | true    | false     | Decrypt to the plaintext store (shared; removed at the last release) |
  /// | Local     | yes       | true    | true      | Decrypt to temp (caller owns; removed at release) |
  /// | Local     | yes       | false   | false     | Original encrypted path       |
  /// | Local     | yes       | false   | true      | Copy encrypted to temp        |
  /// | IndexedDB | no        | any     | any       | Blob URL of a file of the origin private file system (a Blob in memory where the page cannot make files) |
  /// | IndexedDB | yes       | true    | any       | Decrypt + the same Blob URL   |
  /// | IndexedDB | yes       | false   | any       | Raw, the same Blob URL        |
  ///
  /// ## Lifecycle
  ///
  /// Call [MaterializedFile.release] when done.
  /// - Local, `exclusive: false`, unencrypted: the link is removed (the
  ///   stored file stays); where links are refused on Linux and Android, the
  ///   descriptor is closed; on a filesystem with no links elsewhere, nothing.
  /// - Local, `exclusive: false`, decrypted: the decrypted copy is shared by
  ///   the handles of the object and removed when the last of them is
  ///   released.
  /// - Local, `exclusive: true`: the copy is removed.
  /// - IndexedDB: the blob URL is revoked and the file is removed. The file
  ///   uses the origin's storage until then, so release every handle.
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool exclusive = false,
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
  /// method except [dispose] throws [StateError] afterwards.
  ///
  /// Ownership rule: a backend disposes ONLY what it created. Decorators
  /// (`EncryptedBackend`, `ChunkedBackend`) never dispose the backend
  /// they wrap — whoever constructed the inner backend disposes it.
  /// `Cellar.close()` follows the same rule: it disposes the backends it
  /// built, and leaves `Cellar.withBackends`-provided ones to the caller.
  Future<void> dispose();
}
