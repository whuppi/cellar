/// A stored object made available to code that is not Dart.
///
/// Returned by `ObjectMaterializer.materialize`. It is exactly one of two
/// types, by what the store can give:
///
/// - [MaterializedFile]: a file of this device, with a filesystem path.
/// - [MaterializedUri]: something only a URI names, for an API that takes a
///   URL.
///
/// Match it with a `switch` to reach the one that holds a path; [uri] is real
/// on both.
///
/// Closed: no minor adds a subtype.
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
    required this._dispose,
  });

  /// Where the bytes are, on every platform: a `file:` URI for a file of this
  /// device, or a `blob:` URL. What a player or a fetch takes. Valid until
  /// [dispose] is called.
  Uri get uri;

  /// Whether this is a copy of the object as it was when it was made, which
  /// a later write or delete of [key] does not change and that stays until
  /// [dispose]. When false it is a file the store still owns (the stored
  /// object's own, or a cache entry): a write of the key can change what it
  /// holds, and a delete or an eviction can take its stored object away.
  final bool isSnapshot;

  /// The storage key this was materialized from.
  final String key;

  final Future<void> Function() _dispose;
  Future<void>? _disposed;

  /// Lets go of the file or URI; a second call completes with the first.
  ///
  /// What the first call does depends on how this was made:
  /// - A file + `privateCopy: false` + unencrypted: deletes the hard link (the
  ///   stored file stays); where the filesystem refuses links and keeps a
  ///   descriptor open for the path, closes it; where it makes no links at
  ///   all, the stored file is what was returned and stays.
  /// - A file + `privateCopy: true`: deletes the copy.
  /// - A file + `privateCopy: false` + decrypted: the decrypted copy is deleted
  ///   when the last handle of the object is disposed.
  /// - A URI: revokes the URL; a decrypted object's private file is deleted,
  ///   and a stored object's bytes stay.
  ///
  /// Not for: a player, or anything that reads ranges from a URL.
  /// Not for: anything that can call Dart.
  Future<void> dispose() => _disposed ??= _dispose();
}

/// A file of this device, with its [dispose].
final class MaterializedFile extends MaterializedObject {
  /// The file at [path] on this device. [uri] is the same file as a `file:`
  /// URI; left out, it is made from [path] by this system's rules.
  MaterializedFile({
    required this.path,
    Uri? uri,
    required super.key,
    required super.isSnapshot,
    required super.dispose,
  }) : uri = uri ?? Uri.file(path);

  /// The filesystem path of the file, in the filesystem's own form. Give it
  /// to code that opens a file (FFI, platform channels, plugins, mmap). Never
  /// build a path from [uri], whose text is percent-encoded (a space is
  /// `%20`).
  final String path;

  /// The same file as a `file:` URI.
  @override
  final Uri uri;
}

/// A URI; today a `blob:` URL, with its [dispose]: no file of this device.
/// A Blob URL (`blob:https://app.example.com/uuid`) of a file of the origin
/// private file system, which a page reads at any size and which uses the
/// origin's storage until [dispose].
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
