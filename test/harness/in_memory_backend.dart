import 'dart:collection';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart'
    show MetadataRewritingMover;
import 'package:cellar/src/rules/encryption_asked.dart';
import 'package:cellar/src/rules/key_validation.dart';
import 'package:cellar/src/rules/reserved_metadata.dart'
    show withoutCellarNames;
import 'package:cellar/src/rules/write_conditions.dart';

/// In-memory [StorageBackend] for tests. No disk, no IndexedDB.
///
/// Implements the full StorageBackend contract. It offers no `materializer` —
/// in-memory has no filesystem, so use a real FileSystemBackend in tests
/// that exercise materialize.
///
/// With [conditions] (the default) every record has an etag that changes on
/// every put and every metadata change, and the conditions of a call are
/// checked as the filesystem checks them. Without it the store keeps no
/// etags and refuses a conditional call, as a backing without conditions
/// does.
class InMemoryBackend
    with DisposeGuard
    implements
        StorageBackend,
        MetadataRewritingMover,
        AgeStamper,
        CellarNamesStamper {
  /// A store that answers [conditions] in its capabilities, and offers
  /// [keyLocks] when given. Two instances of one store share the table of
  /// [keyLocks] by sharing this object.
  InMemoryBackend({this.conditions = true, this.keyLocks});

  /// Whether this store gives records etags and checks conditions.
  final bool conditions;

  /// The key locks this store offers, or null.
  final KeyLocks? keyLocks;

  /// In the order of the keys, so that a walk is no sort of all of them: that would
  /// be this fake's own block where a layer above it is measured.
  final SplayTreeMap<String, Uint8List> _data = SplayTreeMap();
  final Map<String, Map<String, String>> _metadata = {};
  final Map<String, String?> _contentType = {};
  final Map<String, DateTime> _lastModified = {};
  final Map<String, DateTime> _agedFrom = {};
  final Map<String, String> _etags = {};
  final Set<String> _damaged = {};
  int _etagCounter = 0;

  @override
  String get disposeLabel => 'InMemoryBackend';

  @override
  late final BackendCapabilities capabilities = BackendCapabilities(
    volumes: null,
    mover: this,
    storedBytes: _reports,
    conditions: conditions,
    encryption: false,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: null,
    leftovers: null,
    ageStamps: this,
    clearer: null,
    keyLocks: keyLocks,
    storeAccess: null,
  );

  /// Test hook: damages the object at [key]. Every read of it fails until a
  /// write, a copy or a move replaces it.
  void damageObject(String key) => _damaged.add(key);

  void _refuseDamaged(String key) {
    if (_damaged.contains(key)) {
      throw CorruptedObjectError(key, cause: 'damaged by the test');
    }
  }

  /// An etag no record has had before.
  void _stamp(String key) {
    _damaged.remove(key);
    if (conditions) _etags[key] = 'v${++_etagCounter}';
  }

  /// Throws [PreconditionFailedError] unless the record at [key] meets the
  /// condition: no record for [ifAbsent], the etag [ifMatch] for that.
  void _check(String key, {required bool ifAbsent, required String? ifMatch}) {
    if (!ifAbsent && ifMatch == null) return;
    if (!ifAbsent) _refuseDamaged(key);
    final actual = _etags[key];
    if (ifAbsent ? actual == null : actual == ifMatch) return;
    throw PreconditionFailedError(key, expected: ifMatch, actual: actual);
  }

  final StoredBytesEmitter _reports = StoredBytesEmitter();

  /// Test hook: total bytes currently stored.
  int get totalBytes => _data.values.fold(0, (a, b) => a + b.length);

  /// Test hook: number of objects currently stored.
  int get objectCount => _data.length;

  /// Test hook: the stored size of [key], or null when it is not stored.
  int? sizeOf(String key) => _data[key]?.length;

  /// Test hook: set the lastModified timestamp for an existing key, and, when
  /// the object has an age stamp, move the stamp with it. Used to simulate
  /// aged objects in lifecycle tests; a test about the stamp and lastModified
  /// differing sets each with [setAgedFrom] and this hook, or leaves an
  /// object unstamped with [plant].
  void setLastModified(String key, DateTime when) {
    if (!_data.containsKey(key)) return;
    _lastModified[key] = when.toUtc();
    if (_agedFrom.containsKey(key)) _agedFrom[key] = when.toUtc();
  }

  /// Test hook: set the store's own date for [key] alone, leaving its age
  /// stamp as it is. A test about the stamp and lastModified differing sets
  /// the two with this and [setAgedFrom], never [setLastModified].
  void setStoreDate(String key, DateTime when) {
    if (_data.containsKey(key)) _lastModified[key] = when.toUtc();
  }

  /// Test hook: set the age stamp of the object at [key], or clear it when
  /// [when] is null. A null stamp with an old [setLastModified] is an object a
  /// 1.0.0 store wrote.
  void setAgedFrom(String key, DateTime? when) {
    if (!_data.containsKey(key)) return;
    if (when == null) {
      _agedFrom.remove(key);
    } else {
      _agedFrom[key] = when.toUtc();
    }
  }

  /// Test hook: the age stamp stored for [key], or null.
  DateTime? agedFromOf(String key) => _agedFrom[key];

  /// Stores [bytes] at [key] without the key rule, as a store written by an
  /// older version (which allowed both `a` and `a/x`) holds them. The object
  /// has no age stamp.
  void plant(String key, Uint8List bytes) {
    final before = _data[key]?.length ?? 0;
    _reports.changing(key, before: before);
    _data[key] = Uint8List.fromList(bytes);
    _contentType[key] = null;
    _metadata[key] = {};
    _lastModified[key] = DateTime.now().toUtc();
    _agedFrom.remove(key);
    _stamp(key);
    _reports.changed(key, before: before, after: bytes.length);
  }

  /// Throws [KeyConflictError] when [key] cannot become an object: one of its
  /// ancestors is an object, or it is the folder of an object. A key that
  /// already holds an object is never refused.
  void requireFreeKey(String key) {
    if (_data.containsKey(key)) return;
    for (final ancestor in keyAncestors(key)) {
      if (_data.containsKey(ancestor)) {
        throw KeyConflictError(key, conflictsWith: ancestor);
      }
    }
    final inside = _data.keys.where((k) => k.startsWith('$key/')).toList()
      ..sort();
    if (inside.isNotEmpty) {
      throw KeyConflictError(key, conflictsWith: inside.first);
    }
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    refuseEncryptionAsked(key, options, runtimeType.toString());
    if (conditions) {
      checkConditionsExclusive(options);
      _check(key, ifAbsent: options.ifAbsent, ifMatch: options.ifMatch);
    } else {
      refuseWriteConditions(key, options, runtimeType.toString());
    }
    requireFreeKey(key);
    final before = _data[key]?.length ?? 0;
    _reports.changing(key, before: before);
    _data[key] = Uint8List.fromList(bytes);
    _contentType[key] = options.contentType;
    _metadata[key] = Map.of(options.metadata);
    _lastModified[key] = DateTime.now().toUtc();
    if (options.agedFrom case final agedFrom?) {
      _agedFrom[key] = agedFrom.toUtc();
    } else {
      _agedFrom.remove(key);
    }
    _stamp(key);
    _reports.changed(key, before: before, after: bytes.length);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    refuseEncryptionAsked(key, options, runtimeType.toString());
    if (conditions) {
      checkConditionsExclusive(options);
    } else {
      refuseWriteConditions(key, options, runtimeType.toString());
    }
    final builder = BytesBuilder();
    await for (final chunk in byteStream) {
      builder.add(chunk);
    }
    await write(key, builder.takeBytes(), options);
  }

  @override
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    final data = _data[key];
    if (data == null) throw ObjectNotFoundError(key);
    _refuseDamaged(key);
    return Uint8List.fromList(data);
  }

  @override
  Stream<List<int>> readStream(String key) async* {
    checkNotDisposed();
    yield await read(key);
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    final data = await read(key);
    final end = (start + length).clamp(0, data.length);
    if (end <= start) return Uint8List(0);
    return Uint8List.sublistView(data, start, end);
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    final data = _data[key];
    if (data == null) return null;
    _refuseDamaged(key);
    return ObjectInfo(
      key: key,
      size: data.length,
      storedBytes: data.length,
      contentType: _contentType[key],
      metadata: _metadata[key] ?? const {},
      lastModified: _lastModified[key]!,
      encrypted: false,
      etag: _etags[key],
      agedFrom: _agedFrom[key],
    );
  }

  @override
  Future<bool> exists(String key) async {
    checkNotDisposed();
    return _data.containsKey(key);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    checkNotDisposed();
    if (conditions) {
      _check(key, ifAbsent: false, ifMatch: ifMatch);
    } else {
      refuseMatchCondition(key, ifMatch, runtimeType.toString());
    }
    final held = _data[key];
    if (held == null) return;
    _reports.changing(key, before: held.length);
    _remove(key);
    _reports.changed(key, before: held.length, after: 0);
  }

  int _remove(String key) {
    final before = _data.remove(key)?.length ?? 0;
    _metadata.remove(key);
    _contentType.remove(key);
    _lastModified.remove(key);
    _agedFrom.remove(key);
    _etags.remove(key);
    _damaged.remove(key);
    return before;
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    _reports.unknown(prefix);
    final victims = _data.keys.where((k) => k.startsWith(prefix)).toList();
    for (final k in victims) {
      _remove(k);
    }
    _reports.unknown(prefix);
  }

  /// Pages in key order; the cursor is `m` and the last key returned.
  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    checkNotDisposed();
    validatePageLimit(limit);
    final after = cursorKey(cursor, 'm', prefix);
    final keys = [
      for (final key in _data.keys)
        if (key.startsWith(prefix) &&
            (after == null || key.compareTo(after) > 0))
          key,
    ]..sort();
    final page = keys.take(limit).toList();
    final listed = ListPage(
      entries: [
        for (final key in page)
          ObjectEntry(
            key: key,
            storedBytes: _data[key]!.length,
            lastModified: _lastModified[key]!,
          ),
      ],
      cursor: keys.length > page.length ? 'm${page.last}' : null,
    );
    return withInfo ? fillInfo(listed, head) : listed;
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    checkNotDisposed();
    return _entriesUnder(prefix, withInfo);
  }

  Stream<ObjectEntry> _entriesUnder(String prefix, bool withInfo) async* {
    for (
      var key = _data.containsKey(prefix)
          ? prefix
          : _data.firstKeyAfter(prefix);
      key != null && key.startsWith(prefix);
      key = _data.firstKeyAfter(key)
    ) {
      final bytes = _data[key]!;
      yield ObjectEntry(
        key: key,
        storedBytes: bytes.length,
        lastModified: _lastModified[key]!,
        info: withInfo && !_damaged.contains(key) ? await head(key) : null,
      );
    }
  }

  /// Renames the object: its bytes, content type, metadata, age stamp and
  /// last-modified time go to [destKey].
  @override
  Future<void> move(String sourceKey, String destKey) =>
      moveRewritingMetadata(sourceKey, destKey, (metadata) => metadata);

  @override
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) async {
    checkNotDisposed();
    if (!_data.containsKey(sourceKey)) throw ObjectNotFoundError(sourceKey);
    if (sourceKey == destKey) return;
    _refuseDamaged(sourceKey);
    requireFreeKey(destKey);
    // Asked first: what it throws leaves both keys as they are.
    final metadata = Map.of(rewrite(Map.of(_metadata[sourceKey] ?? const {})));
    final before = _data[destKey]?.length ?? 0;
    _reports.changing(sourceKey, before: _data[sourceKey]!.length);
    _reports.changing(destKey, before: before);
    final moved = _data.remove(sourceKey)!;
    _data[destKey] = moved;
    _contentType[destKey] = _contentType.remove(sourceKey);
    _metadata.remove(sourceKey);
    _metadata[destKey] = metadata;
    _lastModified[destKey] = _lastModified.remove(sourceKey)!;
    final agedFrom = _agedFrom.remove(sourceKey);
    if (agedFrom == null) {
      _agedFrom.remove(destKey);
    } else {
      _agedFrom[destKey] = agedFrom;
    }
    _etags.remove(sourceKey);
    _stamp(destKey);
    _reports.changed(sourceKey, before: moved.length, after: 0);
    _reports.changed(destKey, before: before, after: moved.length);
  }

  /// A copy is a new object: it takes no age stamp here (a scope that copies
  /// stamps it, as it stamps a write).
  @override
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    final src = _data[sourceKey];
    if (src == null) throw ObjectNotFoundError(sourceKey);
    _refuseDamaged(sourceKey);
    requireFreeKey(destKey);
    final before = _data[destKey]?.length ?? 0;
    _reports.changing(destKey, before: before);
    _data[destKey] = Uint8List.fromList(src);
    _contentType[destKey] = _contentType[sourceKey];
    _metadata[destKey] = Map.of(_metadata[sourceKey] ?? const {});
    _lastModified[destKey] = DateTime.now().toUtc();
    _agedFrom.remove(destKey);
    _stamp(destKey);
    _reports.changed(destKey, before: before, after: src.length);
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    if (conditions) {
      _check(key, ifAbsent: false, ifMatch: ifMatch);
    } else {
      refuseMatchCondition(key, ifMatch, runtimeType.toString());
    }
    if (!_data.containsKey(key)) {
      throw ObjectNotFoundError(key);
    }
    _refuseDamaged(key);
    _contentType[key] = contentType;
    _metadata[key] = Map.of(metadata);
    _stamp(key);
  }

  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) async {
    checkNotDisposed();
    if (!_data.containsKey(key)) {
      throw PreconditionFailedError(key, expected: ifMatch);
    }
    final actual = _etags[key];
    if (actual != ifMatch) {
      throw PreconditionFailedError(key, expected: ifMatch, actual: actual);
    }
    _agedFrom[key] = agedFrom.toUtc();
  }

  @override
  Future<void> stampCellarNames(
    String key,
    Map<String, String> Function(Map<String, String> metadata) rewrite, {
    String? ifMatch,
    bool durable = true,
  }) async {
    checkNotDisposed();
    if (conditions) {
      _check(key, ifAbsent: false, ifMatch: ifMatch);
    } else {
      refuseMatchCondition(key, ifMatch, runtimeType.toString());
    }
    if (!_data.containsKey(key)) throw ObjectNotFoundError(key);
    _refuseDamaged(key);
    final held = _metadata[key] ?? const <String, String>{};
    final metadata = Map.of(rewrite(Map.of(held)));
    final kept = withoutCellarNames(held);
    final answered = withoutCellarNames(metadata);
    if (kept.length != answered.length ||
        kept.entries.any((entry) => answered[entry.key] != entry.value)) {
      throw StateError('A stamp of "$key" changed a name of the caller.');
    }
    _metadata[key] = metadata;
  }

  @override
  Future<void> dispose() async {
    markDisposed();
    _data.clear();
    _metadata.clear();
    _contentType.clear();
    _lastModified.clear();
    _agedFrom.clear();
    _etags.clear();
  }
}
