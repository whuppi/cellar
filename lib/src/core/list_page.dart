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

/// Throws [ArgumentError] when [limit] cannot be a page size. Every backend
/// calls it first, so a bad limit is refused the same way everywhere.
void validatePageLimit(int limit) {
  if (limit < 1) {
    throw ArgumentError.value(limit, 'limit', 'must be at least 1');
  }
}

/// The key a cursor of [tag] stands for, or null when [cursor] is null (the
/// start of a walk).
///
/// A backend writes its cursors as one tag character followed by a key that
/// begins with the walk's [prefix]; anything else is a cursor this backend
/// did not make for this prefix, and throws [ArgumentError].
String? cursorKey(String? cursor, String tag, String prefix) {
  if (cursor == null) return null;
  if (cursor.startsWith(tag)) {
    final key = cursor.substring(tag.length);
    if (key.startsWith(prefix)) return key;
  }
  throw ArgumentError.value(
    cursor,
    'cursor',
    'not a cursor this backend made for the prefix "$prefix"',
  );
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
