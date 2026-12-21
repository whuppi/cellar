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

import 'package:cellar/src/core/errors.dart'
    show CorruptedObjectError, ObjectNotFoundError, StorageError;
import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/core/storage_backend.dart';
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

/// The metadata key naming an old manifest's checksum.
const String chunkedMetaCrc32 = 'cellar.crc32';

const Set<String> _layerNames = {
  chunkedMetaGeneration,
  chunkedMetaChunkCount,
  chunkedMetaTotalSize,
  chunkedMetaCrc32,
};

final RegExp _chunkKeyPattern = RegExp(
  r'^(.+)__g(0|[1-9][0-9]{0,14})__c(0|[1-9][0-9]{0,14})$',
);
final RegExp _crcText = RegExp(r'^[0-9a-f]{8}$');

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
    String? crc32,
  }) => {
    ...metadata,
    chunkedMetaGeneration: '$generation',
    chunkedMetaChunkCount: '$chunkCount',
    chunkedMetaTotalSize: '$totalSize',
    if (crc32 != null) chunkedMetaCrc32: crc32,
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
    final crcRaw = metadata[chunkedMetaCrc32];
    final crc32 = crcRaw != null && _crcText.hasMatch(crcRaw) ? crcRaw : null;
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
      crc32: crc32,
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
  Future<List<OldChunkObject>> manifestsUnder(
    StorageBackend store,
    String prefix,
  ) async {
    final objects = <OldChunkObject>[];
    await for (final entry in store.walk(prefix, withInfo: true)) {
      final info = entry.info;
      if (info == null) continue;
      final manifest = _parseManifest(entry.key, info);
      if (manifest == null) continue;
      if (!manifest.key.startsWith(prefix)) continue;
      objects.add(manifest);
    }
    return objects;
  }

  Future<Uint8List> _chunk(
    StorageBackend store,
    OldChunkObject object,
    int index,
  ) async {
    try {
      return await store.read(chunkKey(object.key, object.generation, index));
    } on ObjectNotFoundError {
      if (await manifestOf(store, object.key) == null) {
        throw ObjectNotFoundError(object.key);
      }
      throw CorruptedObjectError(
        object.key,
        cause: 'Missing chunk $index referenced by manifest',
      );
    }
  }

  @override
  Future<Uint8List> read(StorageBackend store, OldChunkObject object) async {
    final builder = BytesBuilder(copy: false);
    for (var i = 0; i < object.chunkCount; i++) {
      builder.add(await _chunk(store, object, i));
    }
    final bytes = builder.takeBytes();
    if (bytes.length != object.size) {
      throw CorruptedObjectError(
        object.key,
        cause:
            'the chunks hold ${bytes.length} bytes, the manifest says '
            '${object.size}',
      );
    }
    final keptCrc = object.crc32;
    if (keptCrc != null) {
      final actual = _Crc32.of(bytes);
      if (_Crc32.text(actual) != keptCrc) {
        throw CorruptedObjectError(
          object.key,
          cause:
              'the stored bytes have CRC-32 ${_Crc32.text(actual)}, but the '
              'checksum kept with the object is $keptCrc',
        );
      }
    }
    return bytes;
  }

  @override
  Stream<Uint8List> body(StorageBackend store, OldChunkObject object) async* {
    for (var i = 0; i < object.chunkCount; i++) {
      yield await _chunk(store, object, i);
    }
  }

  @override
  Future<Uint8List> readRange(
    StorageBackend store,
    OldChunkObject object,
    int start,
    int length,
  ) async {
    final end = (start + length).clamp(0, object.size);
    if (end <= start || object.chunkCount == 0) return Uint8List(0);
    final chunkZero = await _chunk(store, object, 0);
    final chunkSize = chunkZero.length;
    if (chunkSize == 0) return Uint8List(0);
    final first = start ~/ chunkSize;
    final last = (end - 1) ~/ chunkSize;
    final builder = BytesBuilder(copy: false);
    for (var i = first; i <= last; i++) {
      final chunk = i == 0 ? chunkZero : await _chunk(store, object, i);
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
  Future<bool> removeManifest(
    StorageBackend store,
    OldChunkObject object,
  ) async {
    try {
      await store.delete(manifestKey(object.key));
    } on StorageError {
      // The next drain, or the key's next change, finishes the removal.
      return false;
    }
    return await reapChunks(store, object.key);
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

final class _Crc32 {
  static final Uint32List _table = _buildTable();

  static Uint32List _buildTable() {
    final table = Uint32List(256);
    for (var n = 0; n < 256; n++) {
      var c = n;
      for (var k = 0; k < 8; k++) {
        c = c & 1 == 1 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
      }
      table[n] = c;
    }
    return table;
  }

  static String text(int value) => value.toRadixString(16).padLeft(8, '0');

  static int of(List<int> bytes) => (_Crc32()..add(bytes)).value;

  int _state = 0xFFFFFFFF;

  void add(List<int> bytes) {
    var c = _state;
    for (final byte in bytes) {
      c = _table[(c ^ byte) & 0xFF] ^ (c >> 8);
    }
    _state = c;
  }

  int get value => (_state ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
