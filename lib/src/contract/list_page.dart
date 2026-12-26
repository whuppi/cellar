import 'dart:async';

import 'errors.dart';
import 'object_info.dart';
import 'storage_backend.dart';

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
/// calls it before it lists, so a bad limit is refused the same way everywhere.
void validatePageLimit(int limit) {
  if (limit < 1) {
    throw ArgumentError.value(limit, 'limit', 'must be at least 1');
  }
}

/// The walk of [backend] for a backend with no walk of its own: its pages,
/// read one after another, from [cursor] on. [cursor] is a page cursor the
/// backend made.
Stream<ObjectEntry> walkOfPages(
  StorageBackend backend,
  String prefix, {
  String? cursor,
  required bool withInfo,
}) async* {
  var next = cursor;
  do {
    final page = await backend.listPage(
      prefix,
      cursor: next,
      limit: _walkPage,
      withInfo: withInfo,
    );
    for (final entry in page.entries) {
      yield entry;
    }
    next = page.cursor;
  } while (next != null);
}

/// Entries a [walkOfPages] asks its backend for at once.
const int _walkPage = 1000;

/// Entries read at once by [fillInfo]: bounded, so a large page never opens
/// thousands of reads together.
const int _infoBatch = 32;

/// [page] with the [ObjectEntry.info] of each entry, read by [head] in batches
/// of [_infoBatch] at once. For a backend that has no information at hand when
/// it walks. An entry whose object [head] no longer finds is left out; one
/// whose information cannot be read stays with a null info, and the walk goes
/// on. That is an error about the object and what is stored for it: a
/// [CorruptedObjectError], [CorruptedRecordError], [InvalidHeaderError],
/// [ChunkVerificationError], [IncompatibleStoreError],
/// [UnsupportedEncryptionError] or [ReadError]. Any other error of [head] ends
/// the call.
Future<ListPage> fillInfo(
  ListPage page,
  Future<ObjectInfo?> Function(String key) head,
) async {
  final entries = <ObjectEntry>[];
  final all = page.entries;
  for (var i = 0; i < all.length; i += _infoBatch) {
    final batch = all.skip(i).take(_infoBatch).toList();
    final answers = await Future.wait([
      for (final entry in batch) _readInfo(head, entry.key),
    ]);
    for (var j = 0; j < batch.length; j++) {
      final answer = answers[j];
      if (!answer.present) continue;
      // The entry is built from the one read that answered it, so it describes
      // one version: the listing's own fields may be those of an older one.
      final info = answer.info;
      entries.add(
        ObjectEntry(
          key: batch[j].key,
          storedBytes: info?.storedBytes ?? batch[j].storedBytes,
          lastModified: info?.lastModified ?? batch[j].lastModified,
          info: info,
        ),
      );
    }
  }
  return ListPage(entries: entries, cursor: page.cursor);
}

Future<({bool present, ObjectInfo? info})> _readInfo(
  Future<ObjectInfo?> Function(String key) head,
  String key,
) async {
  try {
    final info = await head(key);
    return (present: info != null, info: info);
  } on StorageError catch (error, stack) {
    if (!isUnreadableInfo(error)) Error.throwWithStackTrace(error, stack);
    return (present: true, info: null);
  }
}

/// Whether [error], thrown by a `head`, says that the information of that one
/// object cannot be read: a listing then keeps the entry with a null info.
bool isUnreadableInfo(StorageError error) =>
    error is CorruptedObjectError ||
    error is CorruptedRecordError ||
    error is InvalidHeaderError ||
    error is ChunkVerificationError ||
    error is IncompatibleStoreError ||
    error is UnsupportedEncryptionError ||
    error is ReadError;

/// The `lastModified` of an entry whose store cannot tell when the object was
/// written.
final DateTime unknownLastModified = DateTime.utc(1970);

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

/// The exclusive upper bound of the keys that begin with [prefix]: the prefix
/// with its last code unit raised by one, after its trailing U+FFFF units are
/// dropped. Null when no key can lie beyond the prefix: an empty prefix or one
/// made of U+FFFF alone, which every key at or after it begins with.
///
/// Keys sort by code unit, so every key from [prefix] up to this bound begins
/// with [prefix], and every key that begins with [prefix] lies below it.
String? prefixEnd(String prefix) {
  var end = prefix.length;
  while (end > 0 && prefix.codeUnitAt(end - 1) == 0xFFFF) {
    end--;
  }
  if (end == 0) return null;
  return prefix.substring(0, end - 1) +
      String.fromCharCode(prefix.codeUnitAt(end - 1) + 1);
}

/// The proper prefixes of [last] that begin with [prefix] and sort after
/// [after], shortest first. A listing that met [last] in record order probes
/// these for the old objects it has not met (see the IndexedDB `listPage`).
List<String> probePrefixesOf(
  String last, {
  required String prefix,
  String? after,
}) {
  final out = <String>[];
  for (var length = 1; length < last.length; length++) {
    final candidate = last.substring(0, length);
    if (!candidate.startsWith(prefix)) continue;
    if (after != null && candidate.compareTo(after) <= 0) continue;
    out.add(candidate);
  }
  return out;
}

/// The keys of one page of a listing, in key order: the union of [current],
/// [scanned] and [probed], each sorted and without repeats, cut at [limit].
/// The cursor is the last key when the page is full, else null.
///
/// Correct for a listing whose old objects come in record order: every old
/// object not in [scanned] sorts after the last scanned key or is one of the
/// probed prefixes, so [probed] makes the cut exact.
({List<String> keys, String? cursor}) mergePageKeys({
  required Iterable<String> current,
  required Iterable<String> scanned,
  required Iterable<String> probed,
  required int limit,
}) {
  final keys = {...current, ...scanned, ...probed}.toList()..sort();
  final page = keys.length > limit ? keys.sublist(0, limit) : keys;
  return (
    keys: page,
    cursor: page.length == limit && page.isNotEmpty ? page.last : null,
  );
}

/// One object of a [ListPage].
final class ObjectEntry {
  /// An entry for the object at [key]. [info] is null unless the page was
  /// asked for information, and then null only for an object whose
  /// information cannot be read.
  const ObjectEntry({
    required this.key,
    required this.storedBytes,
    required this.lastModified,
    this.info,
  });

  /// The object's key.
  final String key;

  /// The bytes this object occupies in the store, without its metadata. For
  /// an encrypted object this is the size as stored, not the plaintext size;
  /// [info] gives the plaintext size. For a damaged object whose size the
  /// store cannot tell it is 0, which then means unknown.
  final int storedBytes;

  /// The object's `ObjectInfo.lastModified` (UTC): when its bytes were written.
  /// A change of its metadata does not move it. For a damaged object whose time
  /// the store cannot tell it is 1970-01-01 UTC, which then means unknown.
  final DateTime lastModified;

  /// What `head` answers for this object, produced in the same pass as the
  /// entry. Present exactly when the page was asked for information, and null
  /// for an object whose information cannot be read: `head` of [key] names the
  /// error.
  final ObjectInfo? info;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ObjectEntry &&
          key == other.key &&
          storedBytes == other.storedBytes &&
          lastModified == other.lastModified &&
          info == other.info;

  @override
  int get hashCode => Object.hash(key, storedBytes, lastModified, info);

  @override
  String toString() => 'ObjectEntry($key, ${storedBytes}B)';
}
