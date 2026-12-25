// This file reads one released format. Its fixtures prove it; a change must
// keep every fixture of its format passing.
/// The frozen reader of the 1.0.0 chunk layout: a manifest object at
/// `<key>__manifest`, its body in `<key>__g<G>__c<i>` chunk objects, and the
/// metadata that names them, all in a plain [StorageBackend]. It only reads
/// the old layout and removes old records; the engine writes the current one.
///
/// Retirement: never (a store any released version wrote opens in every
/// later version).
library;

import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart'
    show CorruptedObjectError, ObjectNotFoundError, StorageError;
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_old_objects.dart';

/// Frozen names of the 1.0.0 chunk layout.
///
/// The suffix of an old manifest record's key.
const String chunkedManifestSuffix = '__manifest';

/// The prefix of the generation number in an old chunk record's key.
const String chunkedGenerationPrefix = '__g';

/// The prefix of the chunk index in an old chunk record's key.
const String chunkedChunkPrefix = '__c';

/// The metadata key naming an old manifest's generation.
const String chunkedMetaGeneration = 'generation';

/// The metadata key naming an old manifest's chunk count.
const String chunkedMetaChunkCount = 'chunkCount';

/// The metadata key naming an old manifest's total size.
const String chunkedMetaTotalSize = 'totalSize';

const Set<String> _layerNames = {
  chunkedMetaGeneration,
  chunkedMetaChunkCount,
  chunkedMetaTotalSize,
};

final RegExp _chunkKeyPattern = RegExp(
  r'^(.+)__g(0|[1-9][0-9]{0,14})__c(0|[1-9][0-9]{0,14})$',
);

/// The frozen reader of the 1.0.0 chunk layout over a plain backend.
final class ChunkedFrom1Reader implements OldChunkReader {
  /// The reader is stateless; one instance serves every open.
  const ChunkedFrom1Reader();

  @override
  bool isReservedKey(String key) =>
      _chunkKeyPattern.hasMatch(key) ||
      (key.length > chunkedManifestSuffix.length &&
          key.endsWith(chunkedManifestSuffix));

  @override
  String manifestKey(String key) => '$key$chunkedManifestSuffix';

  @override
  String chunkKey(String key, int generation, int index) =>
      '$key$chunkedGenerationPrefix$generation$chunkedChunkPrefix$index';

  @override
  Map<String, String> manifestMetadata({
    required Map<String, String> metadata,
    required int generation,
    required int chunkCount,
    required int totalSize,
  }) => {
    ...metadata,
    chunkedMetaGeneration: '$generation',
    chunkedMetaChunkCount: '$chunkCount',
    chunkedMetaTotalSize: '$totalSize',
  };

  OldChunkObject? _parseManifest(String recordKey, ObjectInfo info) {
    if (!recordKey.endsWith(chunkedManifestSuffix)) return null;
    final metadata = info.metadata;
    final generation = int.tryParse(metadata[chunkedMetaGeneration] ?? '');
    final chunkCount = int.tryParse(metadata[chunkedMetaChunkCount] ?? '');
    final totalSize = int.tryParse(metadata[chunkedMetaTotalSize] ?? '');
    if (generation == null || chunkCount == null || totalSize == null) {
      return null;
    }
    final userMetadata = {
      for (final entry in metadata.entries)
        if (!_layerNames.contains(entry.key)) entry.key: entry.value,
    };
    return OldChunkObject(
      key: recordKey.substring(
        0,
        recordKey.length - chunkedManifestSuffix.length,
      ),
      generation: generation,
      chunkCount: chunkCount,
      size: totalSize,
      contentType: info.contentType,
      metadata: userMetadata,
      lastModified: info.lastModified,
    );
  }

  @override
  Future<OldChunkObject?> manifestOf(StorageBackend store, String key) async {
    final recordKey = manifestKey(key);
    final info = await store.head(recordKey);
    if (info == null) return null;
    return _parseManifest(recordKey, info);
  }

  @override
  String? keyOfManifest(String recordKey) =>
      recordKey.length > chunkedManifestSuffix.length &&
          recordKey.endsWith(chunkedManifestSuffix)
      ? recordKey.substring(0, recordKey.length - chunkedManifestSuffix.length)
      : null;

  @override
  OldChunkObject? manifestOfEntry(String recordKey, ObjectInfo info) =>
      _parseManifest(recordKey, info);

  Future<Uint8List> _chunk(
    StorageBackend store,
    OldChunkObject object,
    int index,
  ) async {
    try {
      return await store.read(chunkKey(object.key, object.generation, index));
    } on ObjectNotFoundError {
      throw await _missing(store, object, index);
    }
  }

  /// The length of chunk [index], without its body.
  Future<int> _chunkLength(
    StorageBackend store,
    OldChunkObject object,
    int index,
  ) async {
    final info = await store.head(
      chunkKey(object.key, object.generation, index),
    );
    if (info == null) throw await _missing(store, object, index);
    return info.size;
  }

  /// The error of a chunk that is not there: the object is gone, or damaged.
  Future<StorageError> _missing(
    StorageBackend store,
    OldChunkObject object,
    int index,
  ) async => await manifestOf(store, object.key) == null
      ? ObjectNotFoundError(object.key)
      : CorruptedObjectError(
          object.key,
          cause: 'Missing chunk $index referenced by manifest',
        );

  @override
  Future<Uint8List> read(StorageBackend store, OldChunkObject object) async {
    final builder = BytesBuilder(copy: false);
    for (var i = 0; i < object.chunkCount; i++) {
      builder.add(await _chunk(store, object, i));
    }
    final bytes = builder.takeBytes();
    _checkSize(object, bytes.length);
    return bytes;
  }

  /// Refuses chunk [index], which holds [length] bytes, unless [right].
  void _checkChunk(OldChunkObject object, int index, bool right, int length) {
    if (right) return;
    throw CorruptedObjectError(
      object.key,
      cause: 'chunk $index holds $length bytes, which its place does not allow',
    );
  }

  /// Refuses a body of [length] bytes when the manifest names another size.
  void _checkSize(OldChunkObject object, int length) {
    if (length == object.size) return;
    throw CorruptedObjectError(
      object.key,
      cause: 'the chunks hold $length bytes, the manifest says ${object.size}',
    );
  }

  /// The chunks of [object]'s body, each read as a stream, so a chunk is never
  /// read whole through the store's whole-body call. A body that is not as long
  /// as the manifest says ends in the error [read] throws.
  @override
  Stream<Uint8List> body(StorageBackend store, OldChunkObject object) async* {
    var length = 0;
    for (var i = 0; i < object.chunkCount; i++) {
      final key = chunkKey(object.key, object.generation, i);
      try {
        await for (final piece in store.readStream(key)) {
          length += piece.length;
          yield piece is Uint8List ? piece : Uint8List.fromList(piece);
        }
      } on ObjectNotFoundError {
        throw await _missing(store, object, i);
      }
    }
    _checkSize(object, length);
  }

  /// The range is found by the length of chunk 0, which every chunk but the last
  /// has. So the lengths of the first and the last chunk, asked without their
  /// bodies, tell whether the object adds up to its manifest; when it does not,
  /// every range of it is refused, as [read] refuses it. A chunk between them
  /// is checked when a range reads it: asking for the length of each one would
  /// cost a call per chunk of the object for every range.
  @override
  Future<Uint8List> readRange(
    StorageBackend store,
    OldChunkObject object,
    int start,
    int length,
  ) async {
    if (object.chunkCount == 0) {
      _checkSize(object, 0);
      return Uint8List(0);
    }
    final lastIndex = object.chunkCount - 1;
    final chunkSize = await _chunkLength(store, object, 0);
    final lastLength = lastIndex == 0
        ? chunkSize
        : await _chunkLength(store, object, lastIndex);
    _checkSize(object, lastIndex * chunkSize + lastLength);
    _checkChunk(object, lastIndex, lastLength <= chunkSize, lastLength);
    final end = (start + length).clamp(0, object.size);
    if (end <= start) return Uint8List(0);
    final first = start ~/ chunkSize;
    final last = (end - 1) ~/ chunkSize;
    final builder = BytesBuilder(copy: false);
    for (var i = first; i <= last; i++) {
      final chunk = await _chunk(store, object, i);
      final whole = i == lastIndex ? lastLength : chunkSize;
      _checkChunk(object, i, chunk.length == whole, chunk.length);
      final chunkStart = i * chunkSize;
      final lo = (start > chunkStart ? start : chunkStart) - chunkStart;
      final hi =
          (end < chunkStart + chunk.length ? end : chunkStart + chunk.length) -
          chunkStart;
      if (hi > lo) builder.add(chunk.sublist(lo, hi));
    }
    return builder.takeBytes();
  }

  @override
  Future<bool> reapChunks(
    StorageBackend store,
    String key, {
    OldChunkObject? named,
  }) async {
    var complete = true;
    String? cursor;
    do {
      final page = await store.listPage(
        '$key$chunkedGenerationPrefix',
        cursor: cursor,
        limit: 256,
      );
      for (final entry in page.entries) {
        final match = _chunkKeyPattern.firstMatch(entry.key);
        if (match == null || match.group(1) != key) continue;
        final generation = int.parse(match.group(2)!);
        final index = int.parse(match.group(3)!);
        if (named != null &&
            generation == named.generation &&
            index < named.chunkCount) {
          continue;
        }
        try {
          await store.delete(entry.key);
        } on StorageError {
          complete = false;
        }
      }
      cursor = page.cursor;
    } while (cursor != null);
    return complete;
  }
}
