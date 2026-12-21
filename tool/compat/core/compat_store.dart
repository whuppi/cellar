/// The one door the driver uses to reach a store. An adapter implements it over
/// one API generation; the core never sees cellar. Every method mirrors what
/// both API generations do, so a run means the same on each.
library;

import 'dart:typed_data';

/// The facts of one object as a head answers them.
typedef ObjectFacts = ({
  int size,
  String? contentType,
  Map<String, String> metadata,
});

/// A store the driver runs ops against.
abstract interface class CompatStore {
  /// Writes [bytes] at [key], replacing any object there.
  Future<void> write(
    String key,
    Uint8List bytes, {
    String? contentType,
    Map<String, String> metadata,
  });

  /// Writes the bytes of [chunks], in order, at [key], replacing any object
  /// there. The core passes chunks, not a `Stream`, since `Stream` is not in
  /// the three libraries the core may import; an adapter makes the stream.
  Future<void> writeStream(
    String key,
    Iterable<Uint8List> chunks, {
    String? contentType,
    Map<String, String> metadata,
  });

  /// The bytes at [key], or null when no object is there.
  Future<Uint8List?> read(String key);

  /// The facts of the object at [key], or null when no object is there.
  Future<ObjectFacts?> head(String key);

  /// Deletes the object at [key]. A missing key is not an error.
  Future<void> delete(String key);

  /// Copies the object at [from] to [to], with its content type and metadata.
  Future<void> copy(String from, String to);

  /// Moves the object at [from] to [to], with its content type and metadata.
  Future<void> move(String from, String to);

  /// Replaces the content type and all the metadata of the object at [key].
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    required Map<String, String> metadata,
  });

  /// The keys under [prefix], sorted.
  Future<List<String>> listKeys(String prefix);

  /// Releases what the store holds.
  Future<void> dispose();
}
