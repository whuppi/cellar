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
import 'package:cellar/src/foundation/growing_bytes.dart';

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
    // 1.0.0 wrote all three names in every manifest, and the caller's metadata
    // over them: a caller's own value stands in the layer's place, and 1.0.0
    // read one that is no number as 0.
    if (!_layerNames.every(metadata.containsKey)) return null;
    int named(String name) => int.tryParse(metadata[name]!) ?? 0;
    final generation = named(chunkedMetaGeneration);
    final chunkCount = named(chunkedMetaChunkCount);
    final totalSize = named(chunkedMetaTotalSize);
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

  /// The chunks the manifest counts, in one list. They are whole when they add
  /// up to the size it states, or when each is as long as its place asks: a
  /// caller's metadata can have replaced the size, and 1.0.0 read by the count.
  @override
  Future<Uint8List> read(StorageBackend store, OldChunkObject object) async {
    final body = GrowingBytes(object.size);
    final lengths = <int>[];
    for (var i = 0; i < object.chunkCount; i++) {
      final chunk = await _chunk(store, object, i);
      lengths.add(chunk.length);
      await body.add(chunk);
    }
    _checkLengths(object, lengths);
    return body.take();
  }

  /// Refuses counted chunks of [lengths] that are neither the size the manifest
  /// states nor each as long as its place asks.
  void _checkLengths(OldChunkObject object, List<int> lengths) {
    if (lengths.fold(0, (sum, length) => sum + length) == object.size) return;
    for (final (index, length) in lengths.indexed) {
      _checkChunk(object, index, length, lengths.first);
    }
  }

  /// Refuses chunk [index] of [length] bytes when its place does not allow it:
  /// every chunk but the last is as long as the first, [full], and the last is
  /// not empty and not longer.
  void _checkChunk(OldChunkObject object, int index, int length, int full) {
    final isLast = index == object.chunkCount - 1;
    if (length > 0 && (length == full || isLast && length < full)) return;
    throw CorruptedObjectError(
      object.key,
      cause: 'chunk $index holds $length bytes, which its place does not allow',
    );
  }

  /// Whether a chunk stands after the ones the manifest counts.
  Future<bool> _holdsUncounted(StorageBackend store, OldChunkObject object) =>
      store.exists(chunkKey(object.key, object.generation, object.chunkCount));

  @override
  Future<void> refuseUncounted(
    StorageBackend store,
    OldChunkObject object,
  ) async {
    if (!await _holdsUncounted(store, object)) return;
    // Whole objects can have such a chunk too: a first write that failed left
    // it, and the next one began at the same generation.
    var length = 0;
    for (var i = 0; i < object.chunkCount; i++) {
      length += await _chunkLength(store, object, i);
    }
    if (length == object.size) return;
    throw CorruptedObjectError(
      object.key,
      cause:
          'its own metadata counts ${object.chunkCount} chunks, and the store '
          'holds more',
    );
  }

  /// The chunks of [object]'s body, each read as a stream, so a chunk is never
  /// read whole through the store's whole-body call. Chunks that are not whole
  /// end the stream in the error [read] throws.
  @override
  Stream<Uint8List> body(StorageBackend store, OldChunkObject object) async* {
    final lengths = <int>[];
    for (var i = 0; i < object.chunkCount; i++) {
      final key = chunkKey(object.key, object.generation, i);
      var length = 0;
      try {
        await for (final piece in store.readStream(key)) {
          length += piece.length;
          yield piece is Uint8List ? piece : Uint8List.fromList(piece);
        }
      } on ObjectNotFoundError {
        throw await _missing(store, object, i);
      }
      lengths.add(length);
    }
    _checkLengths(object, lengths);
  }

  /// The range is found by the length of chunk 0, which every chunk but the last
  /// has. It is one of the bytes the counted chunks hold, which the length of
  /// the last one tells: the size the manifest states can be a caller's own.
  /// Where the count is the caller's, the range goes by that size instead, as
  /// 1.0.0's did, and so reaches the chunks a whole read leaves out. A chunk
  /// between the first and the last is checked when a range reads it, since
  /// asking for the length of each would cost a call per chunk for every range;
  /// they are all asked where the stated size is another one.
  @override
  Future<Uint8List> readRange(
    StorageBackend store,
    OldChunkObject object,
    int start,
    int length,
  ) async {
    final lastIndex = object.chunkCount - 1;
    var full = 0;
    var size = 0;
    if (lastIndex >= 0) {
      full = await _chunkLength(store, object, 0);
      _checkChunk(object, 0, full, full);
      final tail = lastIndex == 0
          ? full
          : await _chunkLength(store, object, lastIndex);
      _checkChunk(object, lastIndex, tail, full);
      size = lastIndex * full + tail;
    }
    final counted =
        size == object.size || !await _holdsUncounted(store, object);
    if (!counted) {
      size = object.size;
      if (lastIndex < 0) full = await _chunkLength(store, object, 0);
    } else if (size != object.size) {
      for (var i = 1; i < lastIndex; i++) {
        _checkChunk(object, i, await _chunkLength(store, object, i), full);
      }
    }
    final end = (start + length).clamp(0, size);
    if (end <= start || full == 0) return Uint8List(0);
    final first = start ~/ full;
    final last = (end - 1) ~/ full;
    final range = GrowingBytes(end - start);
    for (var i = first; i <= last; i++) {
      final chunk = await _chunk(store, object, i);
      if (counted) _checkChunk(object, i, chunk.length, full);
      final chunkStart = i * full;
      final lo = (start > chunkStart ? start : chunkStart) - chunkStart;
      final hi =
          (end < chunkStart + chunk.length ? end : chunkStart + chunk.length) -
          chunkStart;
      if (hi > lo) await range.add(Uint8List.sublistView(chunk, lo, hi));
    }
    return range.take();
  }

  @override
  Future<bool> reapChunks(
    StorageBackend store,
    String key, {
    OldChunkObject? named,
  }) async {
    if (named != null) {
      try {
        await refuseUncounted(store, named);
      } on CorruptedObjectError {
        // Which chunks are the object's is not known, so all stay.
        return true;
      }
    }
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
