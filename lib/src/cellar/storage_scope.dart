import 'dart:typed_data';

import 'package:cellar/src/cellar/volumes.dart';
import 'package:cellar/src/core/conditions.dart';
import 'package:cellar/src/core/error_keys.dart';
import 'package:cellar/src/core/errors.dart';
import 'package:cellar/src/core/storage_backend.dart';
import 'package:cellar/src/core/key_validation.dart';
import 'package:cellar/src/core/list_page.dart';
import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/core/metadata_validation.dart';
import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/core/object_materializer.dart';
import 'package:cellar/src/core/object_verifier.dart';
import 'package:cellar/src/core/other_writers.dart';
import 'package:cellar/src/core/stored_bytes.dart';
import 'package:cellar/src/core/volume.dart';
import 'package:cellar/src/core/volume_host.dart';
import 'package:cellar/src/core/write_options.dart';

/// Tenant-scoping wrapper around a [StorageBackend].
///
/// `Cellar` builds one `StorageScope` per bucket and routes calls
/// through it. The scope's only job: prepend [keyPrefix] to every key
/// before delegating to the backend, and validate the key.
///
/// ```dart
/// // Unscoped — keys pass straight through:
/// final scope = StorageScope(backend);
/// scope.write('photos/sunset', bytes); // backend key: "photos/sunset"
///
/// // Scoped — every key gets the tenant prefix:
/// final scope = StorageScope(backend, keyPrefix: 'user/u1');
/// scope.write('photos/sunset', bytes); // backend key: "user/u1/photos/sunset"
///
/// // Two scopes, two tenants, one shared backend:
/// final alice = StorageScope(backend, keyPrefix: 'user/alice');
/// final bob   = StorageScope(backend, keyPrefix: 'user/bob');
/// ```
///
/// ## Key structure
///
/// The scope does not impose any structure on keys past the prefix.
/// Paths are `/`-separated strings; apps choose their own conventions.
///
/// ## Encryption
///
/// Encryption is per-write via [WriteOptions]. The scope passes
/// `WriteOptions` through to the backend unchanged; encryption is
/// applied (or not) by an `EncryptedBackend` decorator further down
/// the stack.
//
// DESIGN NOTE — the scope is deliberately thin.
//
// One job: validate keys + prepend the tenant prefix, and strip it again from
// the keys of results and errors. No encryption
// decisions, no key resolution, no content-type guessing. Those live
// in decorators (EncryptedBackend, ChunkedBackend) or in the caller.
// If you're tempted to add behavior here, it almost always belongs in
// a new decorator instead.
class StorageScope {
  /// Create a scoped view over [backend].
  ///
  /// [keyPrefix] is an optional tenant prefix prepended to every key.
  /// Use it to isolate data contexts (per-user, per-profile, per-device).
  /// Pass null for no prefixing (keys used as-is).
  StorageScope(this._backend, {this.keyPrefix});
  final StorageBackend _backend;

  /// Optional tenant prefix applied to every key. Null = no prefix.
  ///
  /// When set, every operation goes to the backend at
  /// `'$keyPrefix/$path'`. When null, paths reach the backend unchanged.
  final String? keyPrefix;

  /// The underlying backend (for advanced or raw operations that need
  /// to bypass the prefix layer).
  StorageBackend get backend => _backend;

  /// What the backend reports about stored bytes, as this scope sees it, or
  /// null when the backend reports nothing.
  ///
  /// With a [keyPrefix], a change of a key under it arrives with the prefix
  /// stripped and any other key is dropped; an unknown change under a prefix
  /// arrives as the scope-relative prefix, as the whole scope when the
  /// backend's prefix is a parent of the scope's own, and is dropped when it
  /// touches none of the scope's keys. The change of the hidden record (see
  /// [stateKey]) is always dropped.
  StoredBytesReporter? get storedBytes {
    final inner = _backend.capabilities.storedBytes;
    if (inner == null) return null;
    final p = keyPrefix;
    return _ScopedStoredBytes(inner, p == null ? '' : '$p/');
  }

  /// What the backend knows of other instances that change its store, or null
  /// when it cannot tell. With a [keyPrefix] it speaks of the whole store: a
  /// commit under another prefix is a false alarm, which costs a walk.
  OtherWriters? get otherWriters => _backend.capabilities.otherWriters;

  /// What checks one object's stored bytes against its checksum, or null when
  /// the backend keeps none.
  ObjectVerifier? get verifier => _backend.capabilities.verifier;

  /// What hands out a stored object as a platform-local handle, or null when
  /// the backend has no file or URL to point at.
  ObjectMaterializer? get materializer => _backend.capabilities.materializer;

  /// Reads the stored bytes of the scoped key once and compares them with the
  /// checksum kept with the object. Throws [CapabilityMissingError] for
  /// `verifier` when the backend keeps no checksums. On the filesystem a file another program
  /// rewrote has another modification time than the checksum was kept for,
  /// and answers [VerifyOutcome.noChecksum]: only damage that leaves the size
  /// and time as they were is found.
  Future<VerifyOutcome> verify(String path) {
    validateKey(path);
    final verifier = this.verifier;
    if (verifier == null) {
      throw CapabilityMissingError(
        key: path,
        capability: 'verifier',
        backend: _backend.runtimeType.toString(),
        needed: 'it keeps no checksum, so nothing can be verified',
      );
    }
    return _forCaller(() => verifier.verify(key(path)));
  }

  /// The bytes of the bucket's record, or null when there is none.
  Future<Uint8List?> readState() async {
    try {
      return await _forCaller(() => _backend.read(key(stateKey)));
    } on FileNotFoundError {
      return null;
    }
  }

  /// Replaces the bucket's record with [bytes], unencrypted: it holds no
  /// object's bytes and no key.
  Future<void> writeState(Uint8List bytes) => _forCaller(
    () => _backend.write(
      key(stateKey),
      bytes,
      const WriteOptions(encrypt: false),
    ),
  );

  /// Build the prefixed key for a user-supplied path. No-op when
  /// [keyPrefix] is null.
  String key(String path) => keyPrefix != null ? '$keyPrefix/$path' : path;

  /// Build the prefixed prefix for list/delete operations. Same logic
  /// as [key] — exposed separately for readability at call sites.
  String prefix(String path) => keyPrefix != null ? '$keyPrefix/$path' : path;

  /// Strip the tenant prefix off a backend-returned [ObjectInfo], so
  /// results speak the same scope-relative keys callers write with —
  /// a listed key must round-trip into [read] unchanged. No-op when
  /// [keyPrefix] is null.
  ObjectInfo _unscoped(ObjectInfo info) {
    final p = keyPrefix;
    if (p == null) return info;
    final scoped = '$p/';
    return info.key.startsWith(scoped)
        ? info.copyWith(key: info.key.substring(scoped.length))
        : info;
  }

  // ══════════════════════════════════════════════════════════════════════════
  // WRITE
  // ══════════════════════════════════════════════════════════════════════════

  /// Validate [path] and the metadata in [options], apply the prefix, write
  /// [bytes] at the scoped key.
  ///
  /// Throws [ArgumentError] when the metadata uses a name cellar keeps (see
  /// [validateMetadata]).
  Future<void> write(
    String path,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) {
    validateKeyForWrite(path);
    validateMetadata(options.metadata);
    return _forCaller(() => _backend.write(key(path), bytes, options));
  }

  /// Streaming variant of [write] — constant memory for any size.
  Future<void> writeStream(
    String path,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) {
    validateKeyForWrite(path);
    validateMetadata(options.metadata);
    return _forCaller(
      () => _backend.writeStream(key(path), byteStream, options),
    );
  }

  // ══════════════════════════════════════════════════════════════════════════
  // READ
  // ══════════════════════════════════════════════════════════════════════════

  /// Read the full body at the scoped key. Throws `FileNotFoundError`
  /// when absent.
  Future<Uint8List> read(String path) {
    validateKey(path);
    return _forCaller(() => _backend.read(key(path)));
  }

  /// Streaming variant of [read].
  Stream<List<int>> readStream(String path) {
    validateKey(path);
    return _forCallerStream(_backend.readStream(key(path)), const {});
  }

  /// Read [length] bytes starting at [start] from the scoped key.
  Future<Uint8List> readRange(
    String path, {
    required int start,
    required int length,
  }) {
    validateKey(path);
    return _forCaller(
      () => _backend.readRange(key(path), start: start, length: length),
    );
  }

  // ══════════════════════════════════════════════════════════════════════════
  // METADATA
  // ══════════════════════════════════════════════════════════════════════════

  /// Metadata without the body; null when the scoped key is absent.
  Future<ObjectInfo?> head(String path) async {
    validateKey(path);
    final info = await _forCaller(() => _backend.head(key(path)));
    return info == null ? null : _unscoped(info);
  }

  /// Whether the scoped key exists.
  Future<bool> exists(String path) {
    validateKey(path);
    return _forCaller(() => _backend.exists(key(path)));
  }

  /// Replace contentType + metadata at the scoped key, bytes untouched.
  ///
  /// Throws [ArgumentError] when the metadata uses a name cellar keeps (see
  /// [validateMetadata]).
  ///
  /// With [ifMatch] the change is made only when the object has that
  /// `ObjectInfo.version`: a missing object or another version throws
  /// `PreconditionFailedError`.
  Future<void> updateMetadata(
    String path, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) {
    validateKeyForWrite(path);
    validateMetadata(metadata);
    return _forCaller(
      () => _backend.updateMetadata(
        key(path),
        contentType: contentType,
        metadata: metadata,
        ifMatch: ifMatch,
      ),
    );
  }

  /// How many times [patchMetadata] reads and writes again when another
  /// change of the object lands between its read and its write.
  static const int _patchAttempts = 16;

  /// Change the metadata at the scoped key: the metadata with the names in
  /// [remove] taken out and the entries of [set] put in. The content type
  /// and the bytes are untouched. A key in both [set] and [remove] ends up
  /// set. Throws `FileNotFoundError` when there is no object, and
  /// [ArgumentError] when [set] uses a name cellar keeps (see
  /// [validateMetadata]).
  ///
  /// Where the backend has `capabilities.conditions` it reads the object and
  /// writes the merged map in one [updateMetadata] that is conditional on the
  /// version it read, so a crash leaves the old metadata or the new, never a
  /// mix, and a change another writer makes between the read and the write is
  /// never lost: the patch reads again and repeats, at most 16 times, then
  /// throws a `WriteError`. With [ifMatch] it makes one attempt on that
  /// version instead: a missing object or another version throws
  /// `PreconditionFailedError`.
  ///
  /// On a backend without conditions it is a read and a write, and a change
  /// made between them is lost; [ifMatch] there throws
  /// `CapabilityMissingError`.
  Future<void> patchMetadata(
    String path, {
    Map<String, String> set = const {},
    Iterable<String> remove = const {},
    String? ifMatch,
  }) async {
    validateKeyForWrite(path);
    validateMetadata(set);
    final conditions = _backend.capabilities.conditions;
    if (ifMatch != null && !conditions) {
      throw conditionsMissing(path, _backend.runtimeType.toString());
    }
    Future<void> change(ObjectInfo info, {required String? matching}) =>
        updateMetadata(
          path,
          contentType: info.contentType,
          metadata: {
            for (final entry in info.metadata.entries)
              if (!remove.contains(entry.key)) entry.key: entry.value,
            ...set,
          },
          ifMatch: matching,
        );
    if (ifMatch != null) {
      final info = await head(path);
      if (info == null || info.version != ifMatch) {
        throw PreconditionFailedError(
          path,
          expected: ifMatch,
          actual: info?.version,
        );
      }
      return change(info, matching: ifMatch);
    }
    if (!conditions) {
      final info = await head(path);
      if (info == null) throw FileNotFoundError(path);
      return change(info, matching: null);
    }
    for (var attempt = 0; attempt < _patchAttempts; attempt++) {
      final info = await head(path);
      if (info == null) throw FileNotFoundError(path);
      try {
        return await change(info, matching: info.version);
      } on PreconditionFailedError {
        // Another change landed after the read: read the object again.
      }
    }
    throw WriteError(
      path,
      cause: 'the object kept changing while its metadata was patched',
    );
  }

  // ══════════════════════════════════════════════════════════════════════════
  // DELETE
  // ══════════════════════════════════════════════════════════════════════════

  /// Delete the scoped key. No-op when absent.
  ///
  /// With [ifMatch] the object is deleted only when it has that
  /// `ObjectInfo.version`: a missing object or another version throws
  /// `PreconditionFailedError`.
  Future<void> delete(String path, {String? ifMatch}) {
    validateKey(path);
    return _forCaller(() => _backend.delete(key(path), ifMatch: ifMatch));
  }

  /// Delete every scoped object under [pathPrefix] (raw string prefix), and
  /// then every volume under it. A volume that refuses (see
  /// [VolumeInUseError]) does not stop the others: the rest are removed, and
  /// one error names those that stayed.
  Future<void> deletePrefix(String pathPrefix) async {
    validatePrefix(pathPrefix);
    await _forCaller(() => _backend.deletePrefix(prefix(pathPrefix)));
    await deleteVolumesUnder(pathPrefix);
  }

  // ══════════════════════════════════════════════════════════════════════════
  // LIST
  // ══════════════════════════════════════════════════════════════════════════

  /// List every scoped key under [pathPrefix] (raw string prefix).
  Future<List<ObjectInfo>> list(String pathPrefix) async {
    validatePrefix(pathPrefix);
    final objects = await _forCaller(() => _backend.list(prefix(pathPrefix)));
    return [
      for (final info in objects)
        if (!isStateKey(info.key)) _unscoped(info),
    ];
  }

  /// One page of the scoped keys under [pathPrefix] (raw string prefix): see
  /// [StorageBackend.listPage]. Keys are scope-relative, as in [list], and a
  /// cursor is for the same [pathPrefix] and the same scope that made it.
  Future<ListPage> listPage(
    String pathPrefix, {
    String? cursor,
    required int limit,
  }) async {
    validatePrefix(pathPrefix);
    final page = await _forCaller(
      () => _backend.listPage(prefix(pathPrefix), cursor: cursor, limit: limit),
    );
    return ListPage(
      entries: [
        for (final entry in page.entries)
          if (!isStateKey(entry.key)) _unscopedEntry(entry),
      ],
      cursor: page.cursor,
    );
  }

  ObjectEntry _unscopedEntry(ObjectEntry entry) {
    final p = keyPrefix;
    if (p == null) return entry;
    final scoped = '$p/';
    if (!entry.key.startsWith(scoped)) return entry;
    return ObjectEntry(
      key: entry.key.substring(scoped.length),
      storedBytes: entry.storedBytes,
      lastModified: entry.lastModified,
    );
  }

  /// Like [list] but returns just the keys.
  Future<List<String>> listKeys(String pathPrefix) async {
    validatePrefix(pathPrefix);
    final objects = await list(pathPrefix);
    return objects.map((o) => o.key).toList();
  }

  // ══════════════════════════════════════════════════════════════════════════
  // COPY
  // ══════════════════════════════════════════════════════════════════════════

  /// Copy within this scope, metadata included.
  Future<void> copy(String sourcePath, String destPath) {
    validateKey(sourcePath);
    validateKeyForWrite(destPath);
    return _forCaller(() => _backend.copy(key(sourcePath), key(destPath)));
  }

  /// Move within this scope, metadata included.
  ///
  /// A backend that offers `capabilities.move` renames the object, which
  /// costs no copy of its bytes, and the object keeps the time it was written.
  /// Any other backend copies, then deletes the source, and a crash between
  /// the two steps leaves both: the time is then the copy's.
  ///
  /// A move onto the same key does nothing to the object: it stays as it
  /// is, and a missing object still throws `FileNotFoundError`.
  Future<void> move(String sourcePath, String destPath) async {
    validateKey(sourcePath);
    validateKey(destPath);
    final source = key(sourcePath);
    if (source == key(destPath)) {
      if (!await _forCaller(() => _backend.exists(source))) {
        throw FileNotFoundError(sourcePath);
      }
      return;
    }
    validateKeyForWrite(destPath);
    final dest = key(destPath);
    final mover = _backend.capabilities.move;
    if (mover != null) {
      await _forCaller(() => mover.move(source, dest));
      return;
    }
    await _forCaller(() => _backend.copy(source, dest));
    await _forCaller(() => _backend.delete(source));
  }

  /// Copy into another scope — the backends must share a
  /// substrate (same underlying store) for the raw copy to land.
  Future<void> copyToScope(
    String sourcePath,
    StorageScope dest,
    String destPath,
  ) {
    validateKey(sourcePath);
    validateKeyForWrite(destPath);
    return _forCaller(
      () => _backend.copy(key(sourcePath), dest.key(destPath)),
      known: {key(sourcePath): sourcePath, dest.key(destPath): destPath},
      owner: dest,
    );
  }

  // ══════════════════════════════════════════════════════════════════════════
  // VOLUMES
  // ══════════════════════════════════════════════════════════════════════════

  /// The volumes of this scope: spaces an engine keeps open and rewrites in
  /// place. A scope is one bucket, so the `bucket` and `toBucket` of its
  /// calls must be null.
  late final Volumes volumes = Volumes((bucket) {
    if (bucket != null) {
      throw ArgumentError.value(bucket, 'bucket', 'a scope is one bucket');
    }
    return this;
  });

  VolumeHost _volumeHost({String? path}) {
    final host = _backend.capabilities.volumes;
    if (host == null) {
      throw CapabilityMissingError(
        key: path,
        capability: 'volumes',
        backend: _backend.runtimeType.toString(),
        needed: 'a volume needs a substrate an engine can open in place',
      );
    }
    return host;
  }

  /// The volume at the scoped key, made when there is none; its `key` is
  /// scope-relative again, like every other result this scope hands back.
  Future<Volume> volumeAt(String path) async {
    validateKeyForWrite(path);
    final host = _volumeHost(path: path);
    final volume = await _forCaller(() => host.at(key(path)));
    return switch (volume) {
      VolumeDirectory(path: final native) => VolumeDirectory(
        key: path,
        path: native,
      ),
      VolumeIndexedDb(:final databaseName) => VolumeIndexedDb(
        key: path,
        databaseName: databaseName,
      ),
    };
  }

  /// The scoped keys that have a volume and begin with [pathPrefix], sorted.
  Future<List<String>> volumeKeys(String pathPrefix) async {
    validatePrefix(pathPrefix);
    final host = _volumeHost();
    final found = await _forCaller(() => host.keys(prefix(pathPrefix)));
    final scoped = keyPrefix == null ? '' : '$keyPrefix/';
    return [
      for (final candidate in found)
        if (candidate.startsWith(scoped)) candidate.substring(scoped.length),
    ];
  }

  /// The bytes the volume at the scoped key holds; 0 when it has none.
  Future<int> volumeSize(String path) async {
    validateKey(path);
    final host = _volumeHost(path: path);
    return _forCaller(() => host.size(key(path)));
  }

  /// Deletes the volume at the scoped key; none is not an error.
  Future<void> volumeDelete(String path) async {
    validateKey(path);
    final host = _volumeHost(path: path);
    await _forCaller(() => host.delete(key(path)));
  }

  /// Copies the volume at [sourcePath] to [destPath] in [dest], a scope on a
  /// host of the same substrate.
  Future<void> copyVolumeToScope(
    String sourcePath,
    StorageScope dest,
    String destPath,
  ) async {
    validateKey(sourcePath);
    validateKeyForWrite(destPath);
    final sourceHost = _volumeHost(path: sourcePath);
    final destHost = dest._volumeHost(path: destPath);
    await _forCaller(
      () => sourceHost.copyTo(key(sourcePath), destHost, dest.key(destPath)),
      known: {key(sourcePath): sourcePath, dest.key(destPath): destPath},
      owner: dest,
    );
  }

  /// Moves the volume at [sourcePath] to [destPath] in [dest], as
  /// [copyVolumeToScope] says.
  Future<void> moveVolumeToScope(
    String sourcePath,
    StorageScope dest,
    String destPath,
  ) async {
    validateKey(sourcePath);
    validateKeyForWrite(destPath);
    final sourceHost = _volumeHost(path: sourcePath);
    final destHost = dest._volumeHost(path: destPath);
    await _forCaller(
      () => sourceHost.moveTo(key(sourcePath), destHost, dest.key(destPath)),
      known: {key(sourcePath): sourcePath, dest.key(destPath): destPath},
      owner: dest,
    );
  }

  /// Deletes every volume whose scoped key begins with [pathPrefix]. A volume
  /// that refuses does not stop the rest: the others are removed, and then one
  /// [VolumeInUseError] names those that stayed. A backend that hosts no
  /// volumes has none to delete.
  Future<void> deleteVolumesUnder(String pathPrefix) async {
    if (_backend.capabilities.volumes == null) return;
    final refused = <String>[];
    for (final path in await volumeKeys(pathPrefix)) {
      try {
        await volumeDelete(path);
      } on VolumeInUseError catch (error) {
        refused.addAll(error.keys);
      }
    }
    if (refused.isNotEmpty) throw VolumeInUseError(refused);
  }

  // ══════════════════════════════════════════════════════════════════════════
  // ERRORS NAME THE CALLER'S KEY
  // ══════════════════════════════════════════════════════════════════════════
  //
  // The tenant prefix is how a scope stores keys, and nothing a caller sees.
  // Every call that reaches the backend runs in [_forCaller] or
  // [_forCallerStream], which rethrow a [StorageError] that names a key under
  // the prefix as the same error naming the key the caller wrote. A call that
  // involves two scopes says which key belongs to which: [known] maps the
  // backend keys the call used to the caller's, and [owner] is the scope that
  // strips the prefix off any other key (a conflicting key lives where the
  // destination does). Errors the scope itself raises name the caller's key
  // already and never pass through here.

  /// The key the caller wrote for the backend key [backendKey], or null when
  /// it is not under the prefix of [owner].
  static String? _callerKey(
    String backendKey,
    Map<String, String> known,
    StorageScope owner,
  ) {
    final mapped = known[backendKey];
    if (mapped != null) return mapped;
    final prefix = owner.keyPrefix;
    if (prefix == null || !backendKey.startsWith('$prefix/')) return null;
    return backendKey.substring(prefix.length + 1);
  }

  /// [error] naming the caller's keys, or [error] itself when none of its keys
  /// is under a prefix. The type, the cause and the stack are kept.
  static StorageError _callers(
    StorageError error,
    Map<String, String> known,
    StorageScope owner,
  ) {
    if (error is VolumeInUseError) {
      return VolumeInUseError([
        for (final key in error.keys) _callerKey(key, known, owner) ?? key,
      ]);
    }
    final key = error.key;
    final named = key == null ? null : _callerKey(key, known, owner);
    if (error is KeyConflictError) {
      final other = _callerKey(error.conflictsWith, known, owner);
      if (named == null && other == null) return error;
      return KeyConflictError(
        named ?? key ?? '',
        conflictsWith: other ?? error.conflictsWith,
      );
    }
    return named == null ? error : rekeyed(error, named);
  }

  /// Runs [call], a call to the backend, so that an error it throws names the
  /// caller's keys. With no prefix on either scope there is nothing to map
  /// and [call] runs as it is.
  Future<T> _forCaller<T>(
    Future<T> Function() call, {
    Map<String, String> known = const {},
    StorageScope? owner,
  }) {
    final scope = owner ?? this;
    if (keyPrefix == null && scope.keyPrefix == null) return call();
    return _mapErrors(call, known, scope);
  }

  static Future<T> _mapErrors<T>(
    Future<T> Function() call,
    Map<String, String> known,
    StorageScope owner,
  ) async {
    try {
      return await call();
    } on StorageError catch (error, stack) {
      final named = _callers(error, known, owner);
      if (identical(named, error)) rethrow;
      Error.throwWithStackTrace(named, stack);
    }
  }

  /// [source], with the errors it throws, at any point of the stream, naming
  /// the caller's keys.
  Stream<List<int>> _forCallerStream(
    Stream<List<int>> source,
    Map<String, String> known,
  ) {
    if (keyPrefix == null) return source;
    return _mapStreamErrors(source, known, this);
  }

  static Stream<List<int>> _mapStreamErrors(
    Stream<List<int>> source,
    Map<String, String> known,
    StorageScope owner,
  ) async* {
    try {
      await for (final chunk in source) {
        yield chunk;
      }
    } on StorageError catch (error, stack) {
      final named = _callers(error, known, owner);
      if (identical(named, error)) rethrow;
      Error.throwWithStackTrace(named, stack);
    }
  }

  // ══════════════════════════════════════════════════════════════════════════
  // UTILITIES
  // ══════════════════════════════════════════════════════════════════════════

  /// Total size in bytes of every object under a path prefix.
  Future<int> totalSize(String pathPrefix) async {
    final objects = await _forCaller(() => _backend.list(prefix(pathPrefix)));
    var total = 0;
    for (final o in objects) {
      if (!isStateKey(o.key)) total += o.size;
    }
    return total;
  }

  /// Size in bytes of one object (0 if not found).
  Future<int> objectSize(String path) async {
    final info = await _forCaller(() => _backend.head(key(path)));
    return info?.size ?? 0;
  }

  // ══════════════════════════════════════════════════════════════════════════
  // MATERIALIZE
  // ══════════════════════════════════════════════════════════════════════════

  /// Materialize a stored object as a platform-local handle.
  ///
  /// See [ObjectMaterializer.materialize] for the full behavior matrix
  /// across backends. Throws [CapabilityMissingError] for `materializer`
  /// when the backend hands out no handle.
  Future<MaterializedFile> materialize(
    String path, {
    bool decrypt = true,
    bool exclusive = false,
  }) {
    validateKey(path);
    final materializer = this.materializer;
    if (materializer == null) {
      throw CapabilityMissingError(
        key: path,
        capability: 'materializer',
        backend: _backend.runtimeType.toString(),
        needed: 'a handle needs a file or a URL to point at',
      );
    }
    return _forCaller(
      () => materializer.materialize(
        key(path),
        decrypt: decrypt,
        exclusive: exclusive,
      ),
    );
  }
}

/// The reports of [_inner] that concern the keys under [_scoped] (the scope's
/// key prefix and its slash, or nothing), with that prefix stripped, and none
/// that concerns a record.
final class _ScopedStoredBytes implements StoredBytesReporter {
  _ScopedStoredBytes(this._inner, this._scoped);

  final StoredBytesReporter _inner;
  final String _scoped;

  @override
  void Function() listen(void Function(StoredBytesReport report) onReport) {
    return _inner.listen((report) {
      switch (report) {
        case StoredBytesChanged():
          if (report.key.startsWith(_scoped) && !isStateKey(report.key)) {
            onReport(
              StoredBytesChanged(
                report.key.substring(_scoped.length),
                before: report.before,
                after: report.after,
              ),
            );
          }
        case StoredBytesChanging():
          if (report.key.startsWith(_scoped) && !isStateKey(report.key)) {
            onReport(
              StoredBytesChanging(
                report.key.substring(_scoped.length),
                before: report.before,
              ),
            );
          }
        case StoredBytesUnknown():
          if (report.prefix.startsWith(_scoped)) {
            onReport(
              StoredBytesUnknown(report.prefix.substring(_scoped.length)),
            );
          } else if (_scoped.startsWith(report.prefix)) {
            onReport(const StoredBytesUnknown(''));
          }
      }
    });
  }
}
