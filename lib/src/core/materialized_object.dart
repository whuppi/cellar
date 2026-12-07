/// A stored object made available to code that is not Dart.
///
/// Returned by `ObjectMaterializer.materialize`. It is exactly one of two types,
/// by what the platform can give:
///
/// - [MaterializedFile] (native: iOS, Android, macOS, Linux, Windows): a file
///   of this device, with a filesystem path.
/// - [MaterializedUri] (web): something only a URI names, for any browser API
///   that takes a URL.
///
/// Match it with a `switch` to reach the one that holds a path; [uri] is real
/// on both.
///
/// The file or URI is local to this device and this session. Do not persist
/// it, sync it across devices, or keep it after [dispose].
///
/// ## Lifecycle
///
/// Valid until [dispose] is called. Call [dispose] when done; what it does
/// depends on the backend and on how the object was made, see
/// `ObjectMaterializer.materialize`.
sealed class MaterializedObject {
  MaterializedObject({
    required this.key,
    required this.isSnapshot,
    required Future<void> Function() dispose,
  }) : _dispose = dispose;

  /// Where the bytes are, on every platform: a `file:` URI on native, a
  /// `blob:` URL on web. What a player or a fetch takes. Valid until
  /// [dispose] is called.
  Uri get uri;

  /// Whether this is a copy of the object as it was when it was made, which
  /// a later write or delete of [key] does not change and that stays until
  /// [dispose]. When false it is a file the store still owns (the stored
  /// object's own, or a cache entry): a write of the key can change what it
  /// holds, and a delete or an eviction can remove it.
  final bool isSnapshot;

  /// The storage key this was materialized from.
  final String key;

  final Future<void> Function() _dispose;
  Future<void>? _disposed;

  /// Lets go of the file or URI. A second call does nothing more and
  /// completes with the first.
  ///
  /// What the first call does depends on how this was made:
  /// - Local + `exclusive: false` + unencrypted: removes the hard link (the
  ///   stored file stays); where links are refused on Linux and Android, closes
  ///   the descriptor the path names; on a filesystem with no links elsewhere,
  ///   nothing, since the stored file is what was returned.
  /// - Local + `exclusive: true`: removes the copy.
  /// - Local + `exclusive: false` + decrypted: the decrypted copy is removed
  ///   when the last handle of the object is disposed.
  /// - Web (IndexedDB): revokes the Blob URL and removes the file of the
  ///   origin private file system that it names.
  Future<void> dispose() => _disposed ??= _dispose();
}

/// A file of this device, with its [dispose]. Native.
final class MaterializedFile extends MaterializedObject {
  /// The file at [path] on this device.
  MaterializedFile({
    required this.path,
    required super.key,
    required super.isSnapshot,
    required super.dispose,
  });

  /// The filesystem path of the file, in the system's own form (backslashes
  /// on Windows). Give it to code that opens a file (FFI, platform channels,
  /// native plugins, mmap). Never build a path from [uri], whose text is
  /// percent-encoded (a space is `%20`).
  final String path;

  /// The same file as a `file:` URI.
  @override
  late final Uri uri = Uri.file(path);
}

/// Something only a URI names, with its [dispose]: no file of this device.
/// On the web, a Blob URL (`blob:https://app.example.com/uuid`) of a file of
/// the origin private file system, which a browser reads at any size and
/// which uses the origin's storage until [dispose].
final class MaterializedUri extends MaterializedObject {
  /// What [uri] names.
  MaterializedUri({
    required this.uri,
    required super.key,
    required super.isSnapshot,
    required super.dispose,
  });

  @override
  final Uri uri;
}
