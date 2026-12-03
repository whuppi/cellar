/// One page of a listing, as returned by `StorageBackend.listPage`.
final class ListPage {
  /// A page holding [entries], and the [cursor] that continues the walk.
  const ListPage({required this.entries, required this.cursor});

  /// The objects of this page. A page may hold fewer than the limit it was
  /// asked for, and may hold none while [cursor] is not null.
  final List<ObjectEntry> entries;

  /// Pass this back to `listPage` with the same prefix to get the next page.
  /// Null means the walk is complete.
  ///
  /// The cursor is opaque: it means something only to the backend that made
  /// it, for the same prefix.
  final String? cursor;
}

/// One object of a [ListPage]: what a walk or a count needs, without the
/// metadata that makes `list` slow.
final class ObjectEntry {
  /// An entry for the object at [key].
  const ObjectEntry({
    required this.key,
    required this.storedBytes,
    required this.lastModified,
  });

  /// The object's key.
  final String key;

  /// The bytes this object occupies in the store, without its metadata. For
  /// an encrypted object this is the size as stored, not the plaintext size;
  /// `head` gives the plaintext size.
  final int storedBytes;

  /// When the object last changed (UTC).
  final DateTime lastModified;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ObjectEntry &&
          key == other.key &&
          storedBytes == other.storedBytes &&
          lastModified == other.lastModified;

  @override
  int get hashCode => Object.hash(key, storedBytes, lastModified);

  @override
  String toString() => 'ObjectEntry($key, ${storedBytes}B)';
}
