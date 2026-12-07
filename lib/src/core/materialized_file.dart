/// A stored object made available to code that is not Dart.
///
/// Returned by `StorageBackend.materialize`. What it holds depends on the
/// platform:
///
/// - **Native** (iOS, Android, macOS, Linux, Windows): a file. [path] is its
///   filesystem path, for FFI, platform channels, native plugins that take a
///   path, and mmap; [uri] is the same file as a `file:` URI.
/// - **Web**: a Blob URL (`blob:https://app.example.com/uuid`) in [uri], for
///   any browser API that takes a URL: `<audio src>`, `<img src>`,
///   `<video src>`, anchor downloads, `fetch()`, Web Workers. [path] is null.
///   The URL is a file of the origin private file system, which a browser
///   reads at any size, and which uses the origin's storage until [release].
///
/// The file or URL is local to this device and this session. Do not persist
/// it, sync it across devices, or keep it after [release].
///
/// ## Lifecycle
///
/// Valid until [release] is called. Call [release] when done; what it does
/// depends on the backend and on how the file was made, see
/// `StorageBackend.materialize`.
class MaterializedFile {
  /// The file at [path] on this device, with its [release].
  MaterializedFile.file({
    required String this.path,
    required this.key,
    required this.isSnapshot,
    required Future<void> Function() release,
  }) : uri = Uri.file(path),
       _release = release;

  /// What [uri] names, which is no file of this device (a Blob URL), with
  /// its [release].
  MaterializedFile.url({
    required this.uri,
    required this.key,
    required this.isSnapshot,
    required Future<void> Function() release,
  }) : path = null,
       _release = release;

  /// Where the bytes are: a `file:` URI on native, a `blob:` URL on web.
  /// What a player or a fetch takes. Valid until [release] is called.
  final Uri uri;

  /// The filesystem path of the file on native, exactly as the backend made
  /// it; null on web, which has no paths.
  final String? path;

  /// Whether this is a copy of the object as it was when it was made, which
  /// a later write or delete of [key] does not change and that stays until
  /// [release]. When false it is a file the store still owns (the stored
  /// object's own, or a cache entry): a write of the key can change what it
  /// holds, and a delete or an eviction can remove it.
  final bool isSnapshot;

  /// The storage key this was materialized from.
  final String key;

  final Future<void> Function() _release;
  Future<void>? _released;

  /// Lets go of the file or URL. A second call does nothing more and
  /// completes with the first.
  ///
  /// What the first call does depends on how this was made:
  /// - Local + `exclusive: false` + unencrypted: removes the hard link (the
  ///   stored file stays); where links are refused on Linux and Android, closes
  ///   the descriptor the path names; on a filesystem with no links elsewhere,
  ///   nothing, since the stored file is what was returned.
  /// - Local + `exclusive: true`: removes the copy.
  /// - Local + `exclusive: false` + decrypted: the decrypted copy is removed
  ///   when the last handle of the object is released.
  /// - Web (IndexedDB): revokes the Blob URL and removes the file of the
  ///   origin private file system that it names.
  Future<void> release() => _released ??= _release();
}
