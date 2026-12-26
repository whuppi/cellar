import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:meta/meta.dart';

/// A layer whose entries cost more to describe than the store's own, and that
/// can hand out the store's own.
///
/// A lifecycle pass counts stored bytes and ages, which no layer changes. What a
/// layer adds to an entry (whether the object is encrypted, the size of its
/// plaintext) may take a read of each object, for a fact the pass never asks.
@internal
abstract interface class StoredEntries {
  /// The entries of [StorageBackend.walk] under [prefix], with the information
  /// the store below holds. The key, [ObjectEntry.storedBytes], the times, the
  /// etag and the age stamp are the object's. The size, the metadata and whether
  /// it is encrypted are the stored record's, and no caller may see them.
  @internal
  Stream<ObjectEntry> walkStored(String prefix);
}
