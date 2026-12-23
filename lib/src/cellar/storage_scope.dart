import 'dart:typed_data';

import 'package:cellar/src/cellar/volumes.dart';
import 'package:cellar/src/contract/capabilities/age_stamper.dart';
import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/capabilities/other_writers.dart';
import 'package:cellar/src/contract/capabilities/storage_persistence.dart';
import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/capabilities/volume_host.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/volume.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/rules/error_rekeying.dart';
import 'package:cellar/src/rules/key_validation.dart';
import 'package:cellar/src/rules/metadata_validation.dart';
import 'package:cellar/src/rules/reserved_metadata.dart';
import 'package:cellar/src/rules/write_conditions.dart';
import 'package:meta/meta.dart';

/// Clears the whole store of [backend] for `Cellar.clearBucket` and
/// `Lifecycle.clearOnOpen`: every object and the whole reserved space,
/// strangers included, when the backend offers `capabilities.clearer`; else
/// the objects and the known volumes.
@internal
Future<void> clearStore(StorageBackend backend) async {
  final clearer = backend.capabilities.clearer;
  if (clearer != null) {
    await clearer.clear();
    return;
  }
  await backend.deletePrefix('');
  await StorageScope(backend).deleteVolumesUnder('');
}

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
// in decorators (EncryptedBackend, PartStoreBackend) or in the caller.
// If you're tempted to add behavior here, it almost always belongs in
// a new decorator instead.
class StorageScope {
  /// Create a scoped view over [backend].
  ///
  /// [keyPrefix] is an optional tenant prefix prepended to every key.
  /// Use it to isolate data contexts (per-user, per-profile, per-device).
  /// Pass null for no prefixing (keys used as-is).
  ///
  /// [cacheRootBucket] is the name of the bucket this scope is, when the
  /// cellar placed that bucket under its cache root; such a bucket takes no
  /// volume (see [Volumes.create]).
  StorageScope(this._backend, {this.keyPrefix, this.cacheRootBucket});
  final StorageBackend _backend;

  /// Optional tenant prefix applied to every key. Null = no prefix.
  ///
  /// When set, every operation goes to the backend at
  /// `'$keyPrefix/$key'`. When null, keys reach the backend unchanged.
  final String? keyPrefix;

  /// The time a new object of this scope ages from, or null when the scope
  /// has no age rule behind it; set by the lifecycle runner that registered
  /// the bucket. Its writes and copies fill `WriteOptions.agedFrom` with it.
  DateTime? Function()? _writeStamp;

  /// Sets the source of the age stamp a write or a copy of this scope gets,
  /// or clears it. The lifecycle runner calls this when it registers the
  /// bucket.
  @internal
  set writeStamp(DateTime? Function()? stamp) => _writeStamp = stamp;

  /// [options] with the scope's write stamp as its `agedFrom` when it names
  /// none.
  WriteOptions _stamped(WriteOptions options) {
    if (options.agedFrom != null) return options;
    final stamp = _writeStamp?.call();
    if (stamp == null) return options;
    return WriteOptions(
      encrypt: options.encrypt,
      encryptionKey: options.encryptionKey,
      contentType: options.contentType,
      metadata: options.metadata,
      onProgress: options.onProgress,
      ifAbsent: options.ifAbsent,
      ifMatch: options.ifMatch,
      agedFrom: stamp,
    );
  }

  /// The bucket's name when the cellar placed it under its cache root, where
  /// the system may delete files one at a time; null otherwise.
  final String? cacheRootBucket;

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

  /// What writes the time an object of this scope ages from, or null when its
  /// backend keeps no stamps: the objects then have no `ObjectInfo.agedFrom`
  /// and an age rule counts them from `ObjectInfo.lastModified`.
  AgeStamper? get ageStamps => _backend.capabilities.ageStamps;

  /// What hands out a stored object as a platform-local handle, or null when
  /// the backend has no file or URL to point at.
  ObjectMaterializer? get materializer => _backend.capabilities.materializer;

  /// What reads and requests the persistence of the backend's storage, or
  /// null when the backend cannot tell where its bytes live.
  PersistencePermission? get persistence => _backend.capabilities.persistence;

  /// Reads the stored bytes of the scoped key once and compares them with the
  /// checksum kept with the object. Throws [CapabilityMissingError] for
  /// `verifier` when the backend keeps no checksums. On the filesystem a file another program
  /// rewrote has another modification time than the checksum was kept for,
  /// and answers [VerifyOutcome.noChecksum]: only damage that leaves the size
  /// and time as they were is found.
  Future<VerifyOutcome> verify(String key) {
    validateKey(key);
    final verifier = this.verifier;
    if (verifier == null) {
      throw CapabilityMissingError(
        key: key,
        capability: 'verifier',
        backend: _backend.runtimeType.toString(),
        needed: 'it keeps no checksum, so nothing can be verified',
      );
    }
    return _forCaller(() => verifier.verify(backendKey(key)));
  }

  /// The bytes of the bucket's record, or null when there is none.
  Future<Uint8List?> readState() async {
    try {
      return await _forCaller(() => _backend.read(backendKey(stateKey)));
    } on ObjectNotFoundError {
      return null;
    }
  }

  /// Replaces the bucket's record with [bytes], unencrypted: it holds no
  /// object's bytes and no key.
  Future<void> writeState(Uint8List bytes) => _forCaller(
    () => _backend.write(
      backendKey(stateKey),
      bytes,
      const WriteOptions(encrypt: false),
    ),
  );

  /// The key as the backend stores it: [key] with the scope's [keyPrefix]
  /// put in front. No-op when [keyPrefix] is null.
  String backendKey(String key) => keyPrefix != null ? '$keyPrefix/$key' : key;

  /// The prefix as the backend stores it, for list and delete operations.
  /// Same logic as [backendKey] — exposed separately for readability at call
  /// sites.
  String backendPrefix(String prefix) =>
      keyPrefix != null ? '$keyPrefix/$prefix' : prefix;

  /// Strip the tenant prefix off a backend-returned [ObjectInfo], so
  /// results speak the same scope-relative keys callers write with —
  /// a listed key must round-trip into [read] unchanged. The names cellar
  /// keeps are left out of its metadata: the caller never sees them.
  ObjectInfo _unscoped(ObjectInfo info) {
    final visible = info.copyWith(metadata: withoutCellarNames(info.metadata));
    final p = keyPrefix;
    if (p == null) return visible;
    final scoped = '$p/';
    return visible.key.startsWith(scoped)
        ? visible.copyWith(key: visible.key.substring(scoped.length))
        : visible;
  }

  // ══════════════════════════════════════════════════════════════════════════
  // WRITE
  // ══════════════════════════════════════════════════════════════════════════

  /// The one check every call that would CREATE [key] makes before the backend
  /// is called, the prefix operations and volumes included. Null when there is
  /// nothing to wait for: the key is within `maxKeyLength`, so the call goes to
  /// the backend at once, in the order it was made. A longer key is refused
  /// with `KeyTooLongError`, unless an object already stands under it, found by
  /// one lookup, so an older build's keys can be overwritten.
  @internal
  Future<void>? checkCreatable(String key) {
    final full = backendKey(key);
    if (full.length <= maxKeyLength) return null;
    return _refuseIfNew(full);
  }

  Future<void> _refuseIfNew(String full) async {
    if (await _forCaller(() => _backend.exists(full))) return;
    throw KeyTooLongError(
      full,
      length: full.length,
      limit: maxKeyLength,
      prefixed: keyPrefix != null,
    );
  }

  /// [call] once the check of [key] has passed. Within the limit it is called
  /// at once, so a backend sees the calls of this scope in the order they were
  /// made.
  Future<T> _whenCreatable<T>(String key, Future<T> Function() call) {
    final check = checkCreatable(key);
    return check == null ? call() : check.then((_) => call());
  }

  /// Validate [key] and the metadata in [options], apply the prefix, write
  /// [bytes] at the scoped key.
  ///
  /// Throws [ArgumentError] when the metadata uses a name cellar keeps (see
  /// [validateMetadata]).
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) {
    validateKey(key);
    validateMetadata(options.metadata);
    return _whenCreatable(
      key,
      () => _forCaller(
        () => _backend.write(backendKey(key), bytes, _stamped(options)),
      ),
    );
  }

  /// Streaming variant of [write] — constant memory for any size.
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) {
    validateKey(key);
    validateMetadata(options.metadata);
    return _whenCreatable(
      key,
      () => _forCaller(
        () => _backend.writeStream(
          backendKey(key),
          byteStream,
          _stamped(options),
        ),
      ),
    );
  }

  // ══════════════════════════════════════════════════════════════════════════
  // READ
  // ══════════════════════════════════════════════════════════════════════════

  /// Read the full body at the scoped key. Throws `ObjectNotFoundError`
  /// when absent.
  Future<Uint8List> read(String key) {
    validateKey(key);
    return _forCaller(() => _backend.read(backendKey(key)));
  }

  /// Streaming variant of [read].
  Stream<List<int>> readStream(String key) {
    validateKey(key);
    return _forCallerStream(_backend.readStream(backendKey(key)), const {});
  }

  /// Read [length] bytes starting at [start] from the scoped key.
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) {
    validateKey(key);
    return _forCaller(
      () => _backend.readRange(backendKey(key), start: start, length: length),
    );
  }

  // ══════════════════════════════════════════════════════════════════════════
  // METADATA
  // ══════════════════════════════════════════════════════════════════════════

  /// Metadata without the body; null when the scoped key is absent.
  Future<ObjectInfo?> head(String key) async {
    validateKey(key);
    final info = await _forCaller(() => _backend.head(backendKey(key)));
    return info == null ? null : _unscoped(info);
  }

  /// Whether the scoped key exists.
  Future<bool> exists(String key) {
    validateKey(key);
    return _forCaller(() => _backend.exists(backendKey(key)));
  }

  /// Replace contentType + metadata at the scoped key, bytes untouched.
  ///
  /// Throws [ArgumentError] when the metadata uses a name cellar keeps (see
  /// [validateMetadata]).
  ///
  /// With [ifMatch] the change is made only when the object has that
  /// `ObjectInfo.etag`: a missing object or another etag throws
  /// `PreconditionFailedError`.
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) {
    validateKey(key);
    validateMetadata(metadata);
    return _forCaller(
      () => _replaceKeepingCellarNames(
        backendKey(key),
        contentType: contentType,
        metadata: metadata,
        ifMatch: ifMatch,
      ),
    );
  }

  /// Replaces the metadata of the backend key [full] with [metadata] and the
  /// names cellar keeps in its stored record, which the caller never sees and
  /// a change of the caller's must not lose. The record is read first. With
  /// conditions the write is conditional on the etag read, and a change
  /// between the two reads again, at most [_patchAttempts] times, and then
  /// writes without a condition.
  Future<void> _replaceKeepingCellarNames(
    String full, {
    String? contentType,
    required Map<String, String> metadata,
    String? ifMatch,
  }) async {
    if (ifMatch != null || !_backend.capabilities.conditions) {
      final info = await _backend.head(full);
      return _backend.replaceMetadata(
        full,
        contentType: contentType,
        metadata: {...metadata, ...cellarNamesOf(info?.metadata ?? const {})},
        ifMatch: ifMatch,
      );
    }
    var kept = const <String, String>{};
    for (var attempt = 0; attempt < _patchAttempts; attempt++) {
      final info = await _backend.head(full);
      if (info == null) {
        return _backend.replaceMetadata(
          full,
          contentType: contentType,
          metadata: metadata,
        );
      }
      kept = cellarNamesOf(info.metadata);
      try {
        return await _backend.replaceMetadata(
          full,
          contentType: contentType,
          metadata: {...metadata, ...kept},
          ifMatch: info.etag,
        );
      } on PreconditionFailedError {
        continue;
      }
    }
    // Contention never refuses an unconditional metadata change: the last
    // attempt's names go with the write, as a plain change keeps the last one.
    return _backend.replaceMetadata(
      full,
      contentType: contentType,
      metadata: {...metadata, ...kept},
    );
  }

  /// How many times [patchMetadata] reads and writes again when another
  /// change of the object lands between its read and its write.
  static const int _patchAttempts = 16;

  /// Change the metadata at the scoped key: the metadata with the names in
  /// [remove] taken out and the entries of [set] put in. The content type
  /// and the bytes are untouched. A key in both [set] and [remove] ends up
  /// set. Throws `ObjectNotFoundError` when there is no object, and
  /// [ArgumentError] when [set] uses a name cellar keeps (see
  /// [validateMetadata]).
  ///
  /// Where the backend has `capabilities.conditions` it reads the object and
  /// writes the merged map in one [replaceMetadata] that is conditional on the
  /// etag it read, so a crash leaves the old metadata or the new, never a
  /// mix, and a change another writer makes between the read and the write is
  /// never lost: the patch reads again and repeats, at most 16 times, then
  /// throws a `WriteError`. With [ifMatch] it makes one attempt on that
  /// etag instead: a missing object or another etag throws
  /// `PreconditionFailedError`.
  ///
  /// On a backend without conditions it is a read and a write, and a change
  /// made between them is lost; [ifMatch] there throws
  /// `CapabilityMissingError`.
  Future<void> patchMetadata(
    String key, {
    Map<String, String> set = const {},
    Iterable<String> remove =
        const {}, // words-ok: Map.remove names the entry a patch deletes
    String? ifMatch,
  }) async {
    validateKey(key);
    validateMetadata(set);
    final conditions = _backend.capabilities.conditions;
    if (ifMatch != null && !conditions) {
      throw conditionsMissing(key, _backend.runtimeType.toString());
    }
    final full = backendKey(key);
    // The stored record, names cellar keeps included: they are not removable
    // by [remove] and so the change carries them.
    Future<ObjectInfo?> stored() => _forCaller(() => _backend.head(full));
    Future<void> change(ObjectInfo info, {required String? matching}) =>
        _forCaller(
          () => _backend.replaceMetadata(
            full,
            contentType: info.contentType,
            metadata: {
              for (final entry in info.metadata.entries)
                if (isCellarName(entry.key) || !remove.contains(entry.key))
                  entry.key: entry.value,
              ...set,
            },
            ifMatch: matching,
          ),
        );
    if (ifMatch != null) {
      final info = await stored();
      if (info == null || info.etag != ifMatch) {
        throw PreconditionFailedError(
          key,
          expected: ifMatch,
          actual: info?.etag,
        );
      }
      return change(info, matching: ifMatch);
    }
    if (!conditions) {
      final info = await stored();
      if (info == null) throw ObjectNotFoundError(key);
      return change(info, matching: null);
    }
    for (var attempt = 0; attempt < _patchAttempts; attempt++) {
      final info = await stored();
      if (info == null) throw ObjectNotFoundError(key);
      try {
        return await change(info, matching: info.etag);
      } on PreconditionFailedError {
        // Another change landed after the read: read the object again.
      }
    }
    throw WriteError(
      key,
      cause: 'the object kept changing while its metadata was patched',
    );
  }

  // ══════════════════════════════════════════════════════════════════════════
  // DELETE
  // ══════════════════════════════════════════════════════════════════════════

  /// Delete the scoped key. No-op when absent.
  ///
  /// With [ifMatch] the object is deleted only when it has that
  /// `ObjectInfo.etag`: a missing object or another etag throws
  /// `PreconditionFailedError`.
  Future<void> delete(String key, {String? ifMatch}) {
    validateKey(key);
    return _forCaller(() => _backend.delete(backendKey(key), ifMatch: ifMatch));
  }

  /// Delete every scoped object under [prefix] (raw string prefix). Volumes
  /// under the prefix are left alone: only a bucket-wide clear removes the
  /// reserved space.
  Future<void> deletePrefix(String prefix) async {
    validatePrefix(prefix);
    await _forCaller(() => _backend.deletePrefix(backendPrefix(prefix)));
  }

  // ══════════════════════════════════════════════════════════════════════════
  // LIST
  // ══════════════════════════════════════════════════════════════════════════

  /// Every scoped key under [prefix] (raw string prefix), with its metadata: the
  /// walk of [listPage] with information. A corrupt encrypted object is listed
  /// with the size it is stored at, and `encrypted` true: [head] names the
  /// corruption.
  Future<List<ObjectInfo>> list(String prefix) async {
    validatePrefix(prefix);
    final infos = <ObjectInfo>[];
    await for (final entry in walk(prefix, withInfo: true)) {
      infos.add(entry.info ?? _storedInfo(entry));
    }
    return infos;
  }

  /// The information of a listed object whose own cannot be read: its key, the
  /// size it is stored at, and `encrypted` true.
  ObjectInfo _storedInfo(ObjectEntry entry) => ObjectInfo(
    key: entry.key,
    size: entry.storedBytes,
    storedBytes: entry.storedBytes,
    lastModified: entry.lastModified,
    encrypted: true,
  );

  /// The scoped keys under [prefix] (raw string prefix) in one pass: see
  /// [StorageBackend.walk]. Keys are scope-relative, and state records are
  /// left out.
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    validatePrefix(prefix);
    return _backend
        .walk(backendPrefix(prefix), withInfo: withInfo)
        .where((entry) => !isStateKey(entry.key))
        .map(_unscopedEntry)
        .handleError((Object error, StackTrace stack) {
          if (error is StorageError) {
            Error.throwWithStackTrace(_callers(error, const {}, this), stack);
          }
          Error.throwWithStackTrace(error, stack);
        });
  }

  /// One page of the scoped keys under [prefix] (raw string prefix): see
  /// [StorageBackend.listPage]. Keys are scope-relative, as in [list], and a
  /// cursor is for the same [prefix] and the same scope that made it.
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    validatePrefix(prefix);
    final page = await _forCaller(
      () => _backend.listPage(
        backendPrefix(prefix),
        cursor: cursor,
        limit: limit,
        withInfo: withInfo,
      ),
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
    final info = entry.info;
    return ObjectEntry(
      key: _unscopedKey(entry.key),
      storedBytes: entry.storedBytes,
      lastModified: entry.lastModified,
      info: info == null ? null : _unscoped(info),
    );
  }

  String _unscopedKey(String key) {
    final p = keyPrefix;
    if (p == null) return key;
    final scoped = '$p/';
    return key.startsWith(scoped) ? key.substring(scoped.length) : key;
  }

  /// Like [list] but returns just the keys: the walk alone, with no metadata
  /// read.
  Future<List<String>> listKeys(String prefix) async {
    validatePrefix(prefix);
    final keys = <String>[];
    await for (final entry in walk(prefix)) {
      keys.add(entry.key);
    }
    return keys;
  }

  // ══════════════════════════════════════════════════════════════════════════
  // COPY
  // ══════════════════════════════════════════════════════════════════════════

  /// Copy within this scope, metadata included. A copy is a new object: it
  /// takes a new age stamp, as a write does.
  Future<void> copy(String fromKey, String toKey) async {
    validateKey(fromKey);
    validateKey(toKey);
    final check = checkCreatable(toKey);
    if (check != null) await check;
    await _forCaller(
      () => _backend.copy(backendKey(fromKey), backendKey(toKey)),
    );
    await _stampDestination(backendKey(toKey));
  }

  /// Writes a new age stamp on the object at [key] (a copy's destination)
  /// when this scope has a write stamp and its backend keeps stamps. A change
  /// of the key that landed between the copy and the stamp wins: its stamp is
  /// the one that counts.
  Future<void> _stampDestination(String key) async {
    final stamp = _writeStamp?.call();
    if (stamp == null) return;
    final stamper = _backend.capabilities.ageStamps;
    if (stamper == null) return;
    final info = await _forCaller(() => _backend.head(key));
    final etag = info?.etag;
    if (etag == null) return;
    try {
      await _forCaller(
        () => stamper.stamp(key, agedFrom: stamp, ifMatch: etag),
      );
    } on PreconditionFailedError {
      // Another change of the key won the race.
    }
  }

  /// Move within this scope, metadata included.
  ///
  /// A backend that offers `capabilities.mover` renames the object, which
  /// costs no copy of its bytes, and the object keeps the time it was written.
  /// Any other backend copies, then deletes the source, and a crash between
  /// the two steps leaves both: the copy's time is then its own. Either way a
  /// move keeps the object's age stamp.
  ///
  /// A move onto the same key does nothing to the object: it stays as it
  /// is, and a missing object still throws `ObjectNotFoundError`.
  Future<void> move(String fromKey, String toKey) async {
    validateKey(fromKey);
    validateKey(toKey);
    final source = backendKey(fromKey);
    if (source == backendKey(toKey)) {
      if (!await _forCaller(() => _backend.exists(source))) {
        throw ObjectNotFoundError(fromKey);
      }
      return;
    }
    validateKey(toKey);
    final check = checkCreatable(toKey);
    if (check != null) await check;
    final dest = backendKey(toKey);
    final mover = _backend.capabilities.mover;
    if (mover != null) {
      await _forCaller(() => mover.move(source, dest));
      return;
    }
    final carried = (await _forCaller(() => _backend.head(source)))?.agedFrom;
    await _forCaller(() => _backend.copy(source, dest));
    final stamper = _backend.capabilities.ageStamps;
    if (carried != null && stamper != null) {
      final etag = (await _forCaller(() => _backend.head(dest)))?.etag;
      if (etag != null) {
        try {
          await _forCaller(
            () => stamper.stamp(dest, agedFrom: carried, ifMatch: etag),
          );
        } on PreconditionFailedError {
          // Another change of the destination won the race.
        }
      }
    }
    await _forCaller(() => _backend.delete(source));
  }

  /// Copy into another scope — the backends must share a
  /// substrate (same underlying store) for the raw copy to land. A copy is a
  /// new object: it takes a new age stamp from [dest], as a write does.
  Future<void> copyToScope(
    String fromKey,
    StorageScope dest,
    String toKey,
  ) async {
    validateKey(fromKey);
    validateKey(toKey);
    final check = dest.checkCreatable(toKey);
    if (check != null) await check;
    await _forCaller(
      () => _backend.copy(backendKey(fromKey), dest.backendKey(toKey)),
      known: {backendKey(fromKey): fromKey, dest.backendKey(toKey): toKey},
      owner: dest,
    );
    await dest._stampDestination(dest.backendKey(toKey));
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

  /// Throws the refusal of a volume when this scope's bucket is under the
  /// cache root. Nothing is checked on the substrate first.
  @internal
  void refuseVolume() {
    final bucket = cacheRootBucket;
    if (bucket == null) return;
    throw ArgumentError.value(
      bucket,
      'bucket',
      'is under the cache root, where the system may delete files one at a '
          'time; a volume needs a bucket outside it',
    );
  }

  VolumeHost _volumeHost({String? key}) {
    final host = _backend.capabilities.volumes;
    if (host == null) {
      throw CapabilityMissingError(
        key: key,
        capability: 'volumes',
        backend: _backend.runtimeType.toString(),
        needed: 'a volume needs a substrate an engine can open in place',
      );
    }
    return host;
  }

  /// Creates the volume at the scoped key when there is none and answers it;
  /// nothing is done when it exists. Its `key` is
  /// scope-relative again, like every other result this scope hands back.
  @internal
  Future<Volume> volumeCreate(String key, VolumeForm? form) async {
    validateKey(key);
    refuseVolume();
    final check = checkCreatable(key);
    if (check != null) await check;
    final host = _volumeHost(key: key);
    final volume = await _forCaller(
      () => host.create(backendKey(key), form: form),
    );
    return switch (volume) {
      VolumeDirectory(path: final native) => VolumeDirectory(
        key: key,
        path: native,
      ),
      VolumeIndexedDb(:final databaseName) => VolumeIndexedDb(
        key: key,
        databaseName: databaseName,
      ),
      VolumeOpfsDirectory(:final path) => VolumeOpfsDirectory(
        key: key,
        path: path,
      ),
    };
  }

  /// The forms this store can host for the scope's bucket.
  @internal
  Future<Set<VolumeForm>> volumeForms() async {
    final host = _volumeHost();
    return _forCaller(() => host.forms());
  }

  /// The scoped keys that have a volume and begin with [prefix], sorted.
  @internal
  Future<List<String>> volumeKeys(String prefix) async {
    validatePrefix(prefix);
    final host = _volumeHost();
    final found = await _forCaller(() => host.keys(backendPrefix(prefix)));
    final scoped = keyPrefix == null ? '' : '$keyPrefix/';
    return [
      for (final candidate in found)
        if (candidate.startsWith(scoped)) candidate.substring(scoped.length),
    ];
  }

  /// The bytes the volume at the scoped key holds; 0 when it has none.
  @internal
  Future<int> volumeSize(String key) async {
    validateKey(key);
    final host = _volumeHost(key: key);
    return _forCaller(() => host.size(backendKey(key)));
  }

  /// Deletes the volume at the scoped key; none is not an error.
  @internal
  Future<void> volumeDelete(String key) async {
    validateKey(key);
    final host = _volumeHost(key: key);
    await _forCaller(() => host.delete(backendKey(key)));
  }

  /// Copies the volume at [fromKey] to [toKey] in [dest], a scope on a
  /// host of the same substrate.
  @internal
  Future<void> copyVolumeToScope(
    String fromKey,
    StorageScope dest,
    String toKey,
  ) async {
    validateKey(fromKey);
    validateKey(toKey);
    dest.refuseVolume();
    final check = dest.checkCreatable(toKey);
    if (check != null) await check;
    final sourceHost = _volumeHost(key: fromKey);
    final destHost = dest._volumeHost(key: toKey);
    await _forCaller(
      () => sourceHost.copyTo(
        backendKey(fromKey),
        destHost,
        dest.backendKey(toKey),
      ),
      known: {backendKey(fromKey): fromKey, dest.backendKey(toKey): toKey},
      owner: dest,
    );
  }

  /// Moves the volume at [fromKey] to [toKey] in [dest], as
  /// [copyVolumeToScope] says.
  @internal
  Future<void> moveVolumeToScope(
    String fromKey,
    StorageScope dest,
    String toKey,
  ) async {
    validateKey(fromKey);
    validateKey(toKey);
    dest.refuseVolume();
    final check = dest.checkCreatable(toKey);
    if (check != null) await check;
    final sourceHost = _volumeHost(key: fromKey);
    final destHost = dest._volumeHost(key: toKey);
    await _forCaller(
      () => sourceHost.moveTo(
        backendKey(fromKey),
        destHost,
        dest.backendKey(toKey),
      ),
      known: {backendKey(fromKey): fromKey, dest.backendKey(toKey): toKey},
      owner: dest,
    );
  }

  /// Deletes every volume whose scoped key begins with [prefix]. A volume
  /// that refuses does not stop the rest: the others are removed, and then one
  /// [VolumeInUseError] names those that stayed. A backend that hosts no
  /// volumes has none to delete.
  @internal
  Future<void> deleteVolumesUnder(String prefix) async {
    if (_backend.capabilities.volumes == null) return;
    final refused = <String>[];
    for (final key in await volumeKeys(prefix)) {
      try {
        await volumeDelete(key);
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

  /// [error] naming the caller's key, or [error] itself when its key is null
  /// or not under a prefix.
  static CapabilityMissingError _callersCapability(
    CapabilityMissingError error,
    Map<String, String> known,
    StorageScope owner,
  ) {
    final key = error.key;
    final named = key == null ? null : _callerKey(key, known, owner);
    return named == null ? error : rekeyedCapability(error, named);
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
      if (identical(named, error)) Error.throwWithStackTrace(error, stack);
      Error.throwWithStackTrace(named, stack);
    } on CapabilityMissingError catch (error, stack) {
      final named = _callersCapability(error, known, owner);
      if (identical(named, error)) Error.throwWithStackTrace(error, stack);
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
      if (identical(named, error)) Error.throwWithStackTrace(error, stack);
      Error.throwWithStackTrace(named, stack);
    } on CapabilityMissingError catch (error, stack) {
      final named = _callersCapability(error, known, owner);
      if (identical(named, error)) Error.throwWithStackTrace(error, stack);
      Error.throwWithStackTrace(named, stack);
    }
  }

  // ══════════════════════════════════════════════════════════════════════════
  // UTILITIES
  // ══════════════════════════════════════════════════════════════════════════

  /// Objects `storedBytesUnder` reads from the backend at once.
  static const int _storedBytesPageSize = 256;

  /// Total bytes the objects under [prefix] occupy in the store (raw string
  /// prefix; for an encrypted object, the size as stored).
  ///
  /// The prefix is walked a page at a time, so nothing holds every object at
  /// once and no object's metadata is read. An empty [prefix] walks every
  /// object of the scope. Nothing is evicted and no running total is kept.
  Future<int> storedBytesUnder(String prefix) async {
    var total = 0;
    String? cursor;
    do {
      final page = await listPage(
        prefix,
        cursor: cursor,
        limit: _storedBytesPageSize,
      );
      for (final entry in page.entries) {
        total += entry.storedBytes;
      }
      cursor = page.cursor;
    } while (cursor != null);
    return total;
  }

  // ══════════════════════════════════════════════════════════════════════════
  // MATERIALIZE
  // ══════════════════════════════════════════════════════════════════════════

  /// Materialize a stored object as a platform-local handle.
  ///
  /// See [ObjectMaterializer.materialize] for the full behavior matrix
  /// across backends. Throws [CapabilityMissingError] for `materializer`
  /// when the backend hands out no handle.
  Future<MaterializedObject> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) {
    validateKey(key);
    final materializer = this.materializer;
    if (materializer == null) {
      throw CapabilityMissingError(
        key: key,
        capability: 'materializer',
        backend: _backend.runtimeType.toString(),
        needed: 'a handle needs a file or a URL to point at',
      );
    }
    return _forCaller(
      () => materializer.materialize(
        backendKey(key),
        decrypt: decrypt,
        privateCopy: privateCopy,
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
