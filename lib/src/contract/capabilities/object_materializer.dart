import 'package:cellar/src/contract/materialized_object.dart';
import 'package:meta/meta.dart';

/// A materializer that makes its handles as files in the folder of its own
/// store. That of an encryption layer is one when the layer has no other store
/// for its decrypted files, so the cellar tells the application. One of an
/// application's own is not asked: only the application knows where its files
/// go.
@internal
abstract interface class StoreFolderMaterializer
    implements ObjectMaterializer {}

/// Hands out a stored object as a platform-local handle, offered as
/// `BackendCapabilities.materializer`.
///
/// Not every backend can: a handle needs a file or a Blob URL to point at,
/// and an in-memory backend or a remote store has neither. A backend that
/// cannot offers `materializer: null`, and `Cellar.materialize` over it
/// throws `CapabilityMissingError`.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class ObjectMaterializer {
  /// Make a stored object available as a platform-local accessible resource.
  ///
  /// Returns a [MaterializedObject]: on native a [MaterializedFile], with its
  /// filesystem `path` (usable for FFI, platform channels, native plugins
  /// taking a `File`/path, OS file dialogs, mmap); on web a
  /// [MaterializedUri], a Blob URL in `uri`
  /// (usable in `<audio>`/`<img>`/`<video>` `src`, `fetch()`, anchor
  /// downloads, Web Workers). Either is LOCAL to this device — it
  /// MUST NOT be persisted, synced, or shared across devices.
  ///
  /// On the filesystem the last part of `path` is the last part of the key as
  /// the caller wrote it, with three exceptions. A part that is a Windows device
  /// name, ends in a dot or is longer than 245 characters keeps its encoded
  /// name. The path of an open descriptor ends in a number. The object's own
  /// path, where the system makes no links, has the encoded name.
  ///
  /// ## Parameters
  ///
  /// [decrypt] — if `true` and the underlying file is encrypted, the
  /// materialized file contains plaintext. If `false`, the raw stored bytes
  /// (possibly ciphertext) are returned. For unencrypted files the flag changes
  /// nothing. Default: `true` (callers usually want readable content).
  ///
  /// [privateCopy] — if `true`, the caller gets a private copy they may
  /// modify or delete. If `false`, the caller gets shared access; on the
  /// filesystem this is a hard link to the stored file (no copy), which a
  /// write or a delete of the key does not change. Open it for reading only: a
  /// program that writes into it changes the stored object itself. Default:
  /// `false`.
  ///
  /// ## Behavior matrix
  ///
  /// | Backend   | encrypted? | decrypt | privateCopy | Result                        |
  /// |-----------|-----------|---------|-----------|-------------------------------|
  /// | File      | no        | any     | false     | Hard link to the stored file (no copy); where links are refused, the path of an open descriptor on Linux and Android, the object's own path elsewhere |
  /// | File      | no        | any     | true      | Copy in the bucket's handles folder |
  /// | File      | yes       | true    | false     | Decrypted into a handle of the plaintext store's own handles folder, shared by the callers of this instance that hold one version (removed at the last dispose) |
  /// | File      | yes       | true    | true      | Decrypted into a handle of the plaintext store's own handles folder, which the caller owns (removed at dispose) |
  /// | File      | yes       | false   | any       | The ciphertext, as an unencrypted object is handed out |
  /// | IndexedDB | no        | any     | any       | Blob URL of the object's stored parts, with no file of its own |
  /// | IndexedDB | yes       | true    | any       | Decrypted into a file of the origin private file system, and its Blob URL (a Blob in memory where the page cannot make files) |
  /// | IndexedDB | yes       | false   | any       | Blob URL of the stored parts, the ciphertext |
  ///
  /// An `EncryptedBackend` that was given no plaintext store decrypts into the
  /// handles folder of its inner backend.
  ///
  /// ## Lifecycle
  ///
  /// Call [MaterializedObject.dispose] when done.
  /// - File, `privateCopy: false`, unencrypted: the link is removed (the
  ///   stored file stays); where links are refused on Linux and Android, the
  ///   descriptor is closed; on a filesystem with no links elsewhere, nothing.
  /// - File, `privateCopy: false`, decrypted: the decrypted copy is shared by
  ///   the handles of this instance that hold the same version, and removed
  ///   when the last of them is disposed. Another instance decrypts its own.
  /// - File, `privateCopy: true`: the copy is removed.
  /// - IndexedDB: the blob URL is revoked. The file of a decrypted object is
  ///   removed; the stored parts of any other object are no longer held for the
  ///   handle. Both use the origin's storage until then, so dispose every
  ///   handle.
  ///
  /// Where the store has locks, a handle is protected from another instance's
  /// sweep until its own `dispose`; on a filesystem with no file locks, the
  /// next instance that opens the store removes it. Its backend's `dispose`
  /// does not end the protection: a handle outlives
  /// the backend that made it, and a handle's `dispose` works after the
  /// backend's. A process or page that ends with a handle live leaves the
  /// handle to the next sweep, on every platform.
  ///
  /// A delete or a write of the key does not wait for a program that reads the
  /// handle, and the handle keeps the bytes it had.
  Future<MaterializedObject> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  });

  /// Makes a handle of [stream], which is no stored object: a file of this
  /// backend's own that only the handle names. The handle is a snapshot. Its
  /// `dispose` removes the file, and a file whose owner is gone is removed by
  /// the backend's sweep, as any other handle's is. [key] is the key the
  /// caller asked for: it names the handle, and nothing is stored under it.
  ///
  /// A stream that fails part-way leaves no file, and its error is rethrown.
  /// [stream] may be of a narrower type, as in `StorageBackend.writeStream`.
  Future<MaterializedObject> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  });
}
