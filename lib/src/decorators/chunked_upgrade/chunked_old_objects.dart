/// The seam between the chunk engine and a frozen old chunk reader: the
/// reader serves the old layout over a plain [StorageBackend] and never
/// writes the current one.
library;

import 'dart:typed_data';

import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';

/// One object as the old chunk layout holds it: a manifest naming its
/// generation, chunk count and size, and chunk records for its bytes.
final class OldChunkObject {
  /// Builds one old chunk-layout object.
  const OldChunkObject({
    required this.key,
    required this.generation,
    required this.chunkCount,
    required this.size,
    required this.contentType,
    required this.metadata,
    required this.lastModified,
  });

  /// The object's key.
  final String key;

  /// The generation its manifest names.
  final int generation;

  /// The number of chunks its manifest names.
  final int chunkCount;

  /// The body size its manifest states.
  final int size;

  /// The MIME type the object was written with, or null.
  final String? contentType;

  /// Every metadata name the old layer did not own.
  final Map<String, String> metadata;

  /// The time the object was last written.
  final DateTime lastModified;
}

/// Frozen code that reads one old chunk layout over a [StorageBackend].
abstract interface class OldChunkReader {
  /// Whether [key] has one of the old layout's reserved record shapes.
  bool isReservedKey(String key);

  /// The old record key of [key]'s manifest.
  String manifestKey(String key);

  /// The old record key of chunk [index] of generation [generation].
  String chunkKey(String key, int generation, int index);

  /// The manifest metadata recording a write of [generation], [chunkCount]
  /// and [totalSize] with user [metadata].
  Map<String, String> manifestMetadata({
    required Map<String, String> metadata,
    required int generation,
    required int chunkCount,
    required int totalSize,
  });

  /// The manifest held for [key] in [store], or null.
  Future<OldChunkObject?> manifestOf(StorageBackend store, String key);

  /// The key whose manifest the listed object [recordKey] is, or null when it
  /// is not a manifest name.
  String? keyOfManifest(String recordKey);

  /// The manifest [info] describes, listed under [recordKey], or null when it
  /// is not one.
  OldChunkObject? manifestOfEntry(String recordKey, ObjectInfo info);

  /// The whole body of [object]: every chunk its manifest counts.
  Future<Uint8List> read(StorageBackend store, OldChunkObject object);

  /// The chunks of [object]'s body in order, each read as a stream.
  Stream<Uint8List> body(StorageBackend store, OldChunkObject object);

  /// The bytes `[start, start+length)` of [object]'s body.
  Future<Uint8List> readRange(
    StorageBackend store,
    OldChunkObject object,
    int start,
    int length,
  );

  /// Throws a `CorruptedObjectError` when [object] has chunks that its manifest
  /// does not count, since a caller's metadata replaced the count: a move of
  /// what is counted would delete them.
  Future<void> refuseUncounted(StorageBackend store, OldChunkObject object);

  /// Deletes the chunk records under [key] that [named] does not name; with
  /// [named] null, every chunk record under [key].
  Future<bool> reapChunks(
    StorageBackend store,
    String key, {
    OldChunkObject? named,
  });
}
