import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';

/// A storage backend that keeps every object in a map: the smallest backend
/// that keeps the whole contract, written against cellar's public libraries
/// only. It has etags, conditions and listing with information.
final class MapBackend with DisposeGuard implements StorageBackend {
  /// An empty backend.
  MapBackend();

  final Map<String, _Record> _records = {};
  int _revision = 0;

  @override
  String get disposeLabel => 'MapBackend';

  @override
  late final BackendCapabilities capabilities = BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: null,
    conditions: true,
    encryption: false,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: null,
    leftovers: null,
    ageStamps: null,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    final builder = BytesBuilder();
    await for (final chunk in byteStream) {
      builder.add(chunk);
    }
    await write(key, builder.takeBytes(), options);
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    validateKey(key);
    if (options.encrypt ?? false) {
      throw CapabilityMissingError(
        key: key,
        capability: 'encryption',
        backend: 'MapBackend',
      );
    }
    if (options.ifAbsent && options.ifMatch != null) {
      throw ArgumentError('ifAbsent and ifMatch cannot both be set');
    }
    _requireCondition(
      key,
      ifAbsent: options.ifAbsent,
      ifMatch: options.ifMatch,
    );
    _requireFreeKey(key);
    _records[key] = _Record(
      bytes: Uint8List.fromList(bytes),
      contentType: options.contentType,
      metadata: Map.of(options.metadata),
      modified: DateTime.now().toUtc(),
      etag: _nextEtag(),
    );
  }

  @override
  Stream<List<int>> readStream(String key) async* {
    checkNotDisposed();
    yield await read(key);
  }

  @override
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    return Uint8List.fromList(_found(key).bytes);
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    if (start < 0 || length < 0) {
      throw ArgumentError('a range starts and ends at zero or later');
    }
    final bytes = _found(key).bytes;
    final from = start < bytes.length ? start : bytes.length;
    final to = (from + length) < bytes.length ? from + length : bytes.length;
    return Uint8List.fromList(bytes.sublist(from, to));
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    final record = _records[key];
    return record == null ? null : _info(key, record);
  }

  @override
  Future<bool> exists(String key) async {
    checkNotDisposed();
    return _records.containsKey(key);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    checkNotDisposed();
    if (ifMatch != null) {
      _requireCondition(key, ifAbsent: false, ifMatch: ifMatch);
    }
    _records.remove(key);
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    validatePrefix(prefix);
    _records.removeWhere((key, _) => key.startsWith(prefix));
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    checkNotDisposed();
    validatePrefix(prefix);
    if (limit < 1) throw ArgumentError.value(limit, 'limit', 'below one');
    final after = _afterCursor(cursor);
    final keys =
        _records.keys
            .where((key) => key.startsWith(prefix) && key.compareTo(after) > 0)
            .toList()
          ..sort();
    final page = keys.take(limit).toList();
    return ListPage(
      entries: [
        for (final key in page)
          ObjectEntry(
            key: key,
            storedBytes: _records[key]!.bytes.length,
            lastModified: _records[key]!.modified,
            info: withInfo ? _info(key, _records[key]!) : null,
          ),
      ],
      cursor: keys.length > limit ? 'k:${page.last}' : null,
    );
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    checkNotDisposed();
    validatePrefix(prefix);
    final keys = _records.keys.where((key) => key.startsWith(prefix)).toList()
      ..sort();
    return _entriesOf(keys, withInfo);
  }

  Stream<ObjectEntry> _entriesOf(List<String> keys, bool withInfo) async* {
    for (final key in keys) {
      final record = _records[key];
      if (record == null) continue;
      yield ObjectEntry(
        key: key,
        storedBytes: record.bytes.length,
        lastModified: record.modified,
        info: withInfo ? await head(key) : null,
      );
    }
  }

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    validateKey(destKey);
    final source = _found(sourceKey);
    if (sourceKey == destKey) return;
    _requireFreeKey(destKey);
    _records[destKey] = _Record(
      bytes: Uint8List.fromList(source.bytes),
      contentType: source.contentType,
      metadata: Map.of(source.metadata),
      modified: DateTime.now().toUtc(),
      etag: _nextEtag(),
    );
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    final record = _records[key];
    if (record == null) {
      if (ifMatch != null) {
        throw PreconditionFailedError(key, expected: ifMatch);
      }
      throw ObjectNotFoundError(key);
    }
    _requireCondition(key, ifAbsent: false, ifMatch: ifMatch);
    _records[key] = _Record(
      bytes: record.bytes,
      contentType: contentType,
      metadata: Map.of(metadata),
      modified: record.modified,
      etag: _nextEtag(),
    );
  }

  @override
  Future<void> dispose() async {
    markDisposed();
    _records.clear();
  }

  // ── private ──────────────────────────────────────────────────────────

  _Record _found(String key) =>
      _records[key] ?? (throw ObjectNotFoundError(key));

  String _nextEtag() => 'r${++_revision}';

  String _afterCursor(String? cursor) {
    if (cursor == null) return '';
    if (!cursor.startsWith('k:')) {
      throw ArgumentError.value(cursor, 'cursor', 'not a cursor of this store');
    }
    return cursor.substring(2);
  }

  ObjectInfo _info(String key, _Record record) => ObjectInfo(
    key: key,
    size: record.bytes.length,
    storedBytes: record.bytes.length,
    lastModified: record.modified,
    encrypted: false,
    contentType: record.contentType,
    metadata: record.metadata,
    etag: record.etag,
  );

  /// Throws the precondition failure a condition gives, or returns when the
  /// record at [key] meets it.
  void _requireCondition(
    String key, {
    required bool ifAbsent,
    required String? ifMatch,
  }) {
    final actual = _records[key]?.etag;
    if (ifAbsent && actual == null) return;
    if (ifAbsent) {
      throw PreconditionFailedError(key, expected: null, actual: actual);
    }
    if (ifMatch == null || actual == ifMatch) return;
    throw PreconditionFailedError(key, expected: ifMatch, actual: actual);
  }

  /// Throws [KeyConflictError] when [key] cannot become an object: one of its
  /// ancestors is an object (the nearest is named), or it is the folder of
  /// objects (the first of them, in key order, is named).
  void _requireFreeKey(String key) {
    if (_records.containsKey(key)) return;
    final parts = key.split('/');
    for (var length = parts.length - 1; length >= 1; length--) {
      final ancestor = parts.sublist(0, length).join('/');
      if (_records.containsKey(ancestor)) {
        throw KeyConflictError(key, conflictsWith: ancestor);
      }
    }
    final inside = _records.keys.where((k) => k.startsWith('$key/')).toList()
      ..sort();
    if (inside.isNotEmpty) {
      throw KeyConflictError(key, conflictsWith: inside.first);
    }
  }
}

final class _Record {
  _Record({
    required this.bytes,
    required this.contentType,
    required this.metadata,
    required this.modified,
    required this.etag,
  });

  final Uint8List bytes;
  final String? contentType;
  final Map<String, String> metadata;
  final DateTime modified;
  final String etag;
}
