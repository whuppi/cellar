import 'dart:typed_data';

import 'package:cellar/src/cellar/locked_backend.dart';
import 'package:cellar/src/cellar/cellar_change.dart';
import 'package:cellar/src/cellar/scope_errors.dart';
import 'package:cellar/src/cellar/scope_metadata.dart';
import 'package:cellar/src/cellar/scope_stored_bytes.dart';
import 'package:cellar/src/cellar/scope_volumes.dart';
import 'package:cellar/src/cellar/volumes.dart';
import 'package:cellar/src/contract/capabilities/age_stamper.dart';
import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/capabilities/other_writers.dart';
import 'package:cellar/src/contract/capabilities/storage_persistence.dart';
import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/capabilities/stored_entries.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/rules/encryption_asked.dart';
import 'package:cellar/src/rules/key_validation.dart';
import 'package:cellar/src/rules/metadata_validation.dart';
import 'package:cellar/src/rules/reserved_metadata.dart';
import 'package:meta/meta.dart';

/// Clears the whole store of [backend] for `Cellar.clearBucket` and
/// `Lifecycle.clearOnOpen` of a cellar with no `keyPrefix`: every object and
/// the whole reserved space, strangers included, when the backend offers
/// `capabilities.clearer`; else the objects and the known volumes.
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
/// through it. The scope checks each key and its metadata, prepends
/// [keyPrefix] to the key before delegating to the backend, and takes the
/// prefix off the keys of results and errors. The names and records cellar
/// keeps for itself never reach the caller.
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
/// `WriteOptions` through to the backend and fills in only an absent
/// `agedFrom`; encryption is applied (or not) by an `EncryptedBackend`
/// decorator further down the stack.
//
// DESIGN NOTE — the scope is deliberately thin.
//
// One job: validate keys + prepend the tenant prefix, and strip it again from
// the keys of results and errors. No encryption
// decisions, no key resolution, no content-type guessing. Those live
// in decorators (EncryptedBackend, PartStoreBackend) or in the caller.
// If you're tempted to add behavior here, it almost always belongs in
// a new decorator instead.
final class StorageScope {
  /// Create a scoped view over [backend].
  ///
  /// [keyPrefix] is an optional tenant prefix prepended to every key.
  /// Use it to isolate data contexts (per-user, per-profile, per-device).
  /// Pass null for no prefixing (keys used as-is).
  ///
  /// [purgeableBucket] is the name of the bucket this scope is, when that
  /// bucket lies under `StorageRoots.purgeable`; such a bucket takes no
  /// volume (see [Volumes.create]).
  StorageScope(this._backend, {this.keyPrefix, this.purgeableBucket});

  late final ScopeMetadata _metadataChanges = ScopeMetadata(
    forCaller: _forCaller,
    backendKey: backendKey,
    backend: _backend,
  );
  final StorageBackend _backend;

  /// Optional tenant prefix applied to every key. Null = no prefix.
  ///
  /// When set, every operation goes to the backend at
  /// `'$keyPrefix/$key'`. When null, keys reach the backend unchanged.
  final String? keyPrefix;

  /// The time a new object of this scope ages from; set by the lifecycle runner
  /// for every bucket it registers, with or without rules, so that a rule added
  /// later finds dated objects. Null in a scope no runner registered. Its
  /// writes and copies fill `WriteOptions.agedFrom` with what it answers.
  DateTime? Function()? _writeStamp;

  /// Sets the source of the age stamp a write or a copy of this scope gets,
  /// or clears it. The lifecycle runner calls this when it registers the
  /// bucket.
  @internal
  set writeStamp(DateTime? Function()? stamp) => _writeStamp = stamp;

  bool _agesByStoreDate = false;

  /// Whether an object with no age stamp ages from its store date
  /// (`ObjectInfo.lastModified`): the lifecycle runner sets it when it
  /// registers the bucket, and only without a trusted time source, which never
  /// believes that date.
  @internal
  set agesByStoreDate(bool value) => _agesByStoreDate = value;

  /// The age stamp a move that copies the object of [info] gives its
  /// destination, so the object keeps its age: its own stamp, else the store
  /// date it ages from, which the copy does not keep. Null when it has no age
  /// to keep.
  @internal
  DateTime? ageToKeep(ObjectInfo info) =>
      info.agedFrom ?? (_agesByStoreDate ? info.lastModified.toUtc() : null);

  /// [options] with the scope's write stamp as its `agedFrom` when it names
  /// none.
  WriteOptions _stamped(WriteOptions options) {
    if (options.agedFrom != null) return options;
    final stamp = _writeStamp?.call();
    if (stamp == null) return options;
    return options.copyWith(agedFrom: stamp);
  }

  /// The bucket's name when it lies under `StorageRoots.purgeable`; such a
  /// bucket takes no volume.
  final String? purgeableBucket;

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
    return ScopedStoredBytes(inner, p == null ? '' : '$p/');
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
  /// `verifier` when the backend offers no verifier. On the filesystem a file
  /// that another program rewrote fails the check as any other damage does,
  /// whatever its modification time is.
  Future<VerifyOutcome> verify(String key) {
    validateKey(key);
    final verifier = this.verifier;
    if (verifier == null) {
      throw CapabilityMissingError(
        key: key,
        capability: 'verifier',
        backend: LockedBackend.nameOf(_backend),
        needed: 'it keeps no checksum, so nothing can be verified',
      );
    }
    return _forCaller(() => verifier.verify(backendKey(key)));
  }

  /// The bytes of the bucket's record, or null when there is none.
  @internal
  Future<Uint8List?> readState() async {
    try {
      return await _forCaller(() => _backend.read(backendKey(stateKey)));
    } on ObjectNotFoundError {
      return null;
    }
  }

  /// Replaces the bucket's record with [bytes], unencrypted: it holds no
  /// object's bytes and no key.
  @internal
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
  /// is called, the prefix operations and volumes included. A segment with a
  /// name the filesystem keeps for cellar's own files is refused at once. Null
  /// when there is nothing to wait for: the key is within `maxKeyLength`, so the call goes to
  /// the backend at once, in the order it was made. A longer key is refused
  /// with `KeyTooLongError`, unless an object already stands under it, found by
  /// one lookup, so an older build's keys can be overwritten.
  @internal
  Future<void>? checkCreatable(String key) {
    refuseReservedSegments(key);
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

  /// Refuses a write that asks for encryption when the backend has none, before
  /// the backend is called.
  void _refuseEncryptionAsked(String key, WriteOptions options) {
    if (_backend.capabilities.encryption) return;
    refuseEncryptionAsked(key, options, LockedBackend.nameOf(_backend));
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
    _refuseEncryptionAsked(key, options);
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
    _refuseEncryptionAsked(key, options);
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
  }) => _metadataChanges.replaceMetadata(
    key,
    contentType: contentType,
    metadata: metadata,
    ifMatch: ifMatch,
  );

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
  /// never lost: the patch starts over, and after 16 attempts it
  /// throws a `WriteBusyError`. With [ifMatch] it makes one attempt on that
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
  }) => _metadataChanges.patchMetadata(
    key,
    set: set,
    remove: remove,
    ifMatch: ifMatch,
  );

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

  /// Every scoped key under [prefix] (raw string prefix), with its metadata:
  /// the walk of [listPage] with information. A corrupt encrypted object is
  /// listed with the size it is stored at, and `encrypted` true: [head] names
  /// the corruption.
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
    return _scoped(_backend.walk(backendPrefix(prefix), withInfo: withInfo));
  }

  /// The entries of [walk] under [prefix] for a lifecycle pass, which asks for
  /// stored bytes and ages: see [StoredEntries.walkStored]. An entry of it never
  /// reaches a caller.
  @internal
  Stream<ObjectEntry> walkStored(String prefix) {
    validatePrefix(prefix);
    final full = backendPrefix(prefix);
    return _scoped(switch (_backend) {
      final StoredEntries layer => layer.walkStored(full),
      final backend => backend.walk(full, withInfo: true),
    });
  }

  /// [entries] of the backend with scope-relative keys, without the state
  /// records, and with the scope's errors.
  Stream<ObjectEntry> _scoped(Stream<ObjectEntry> entries) => entries
      .where((entry) => !isStateKey(entry.key))
      .map(_unscopedEntry)
      .handleError((Object error, StackTrace stack) {
        if (error is StorageError) {
          Error.throwWithStackTrace(
            ScopeErrors.of(error, const {}, keyPrefix),
            stack,
          );
        }
        Error.throwWithStackTrace(error, stack);
      });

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
  /// takes a new age stamp, as a write does. A copy onto its own key that
  /// changed no byte of the content (the encryption layer wraps a sealed
  /// object's data key again so) is the same object, and keeps its age.
  Future<void> copy(String fromKey, String toKey) =>
      copyInSteps(ChangeSteps(), fromKey, toKey);

  /// What [copy] does, its commit a step of [steps].
  @internal
  Future<void> copyInSteps(
    ChangeSteps steps,
    String fromKey,
    String toKey,
  ) async {
    validateKey(fromKey);
    validateKey(toKey);
    final check = checkCreatable(toKey);
    if (check != null) await check;
    final (source, dest) = (backendKey(fromKey), backendKey(toKey));
    final before = source == dest && _writeStamp?.call() != null
        ? (await _forCaller(() => _backend.head(source)))?.etag
        : null;
    await steps.step(() => _forCaller(() => _backend.copy(source, dest)));
    await _stampDestination(dest, unless: before);
  }

  /// Writes a new age stamp on the object at [key] (a copy's destination)
  /// when this scope has a write stamp and its backend keeps stamps. A change
  /// of the key that landed between the copy and the stamp wins: its stamp is
  /// the one that counts. An object that still has the etag [unless] was not
  /// written, and keeps the stamp it has.
  Future<void> _stampDestination(String key, {String? unless}) async {
    final stamp = _writeStamp?.call();
    if (stamp == null) return;
    final stamper = _backend.capabilities.ageStamps;
    if (stamper == null) return;
    final info = await _forCaller(() => _backend.head(key));
    final etag = info?.etag;
    if (etag == null || etag == unless) return;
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
  /// A backend that offers `capabilities.mover` moves the object as one
  /// operation, which costs no copy of its bytes where the store can rename an
  /// object, and the object keeps the time it was written. The exceptions are
  /// an encrypted object over a mover of an application's own, and one that an
  /// earlier release encrypted: these are written again. Any other backend copies, then deletes the
  /// source, and a crash between the two steps leaves both: the copy's time is
  /// then its own. Either way a move keeps the object's age, as `Cellar.move`
  /// says. A write of the source that lands between the copy and the delete stays at the source,
  /// the older content is at the destination, and the call ends there with
  /// `PreconditionFailedError` naming that key. A backend that keeps no etags
  /// cannot make that check.
  ///
  /// A move onto the same key does nothing to the object: it stays as it
  /// is, and a missing object still throws `ObjectNotFoundError`.
  Future<void> move(String fromKey, String toKey) =>
      moveInSteps(ChangeSteps(), fromKey, toKey);

  /// What [move] does, each of its commits a step of [steps].
  @internal
  Future<void> moveInSteps(
    ChangeSteps steps,
    String fromKey,
    String toKey,
  ) async {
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
      await steps.manyCommits(
        () => _forCaller(
          () => mover is AgeKeepingMover
              ? mover.moveKeepingAge(source, dest, ageToKeep)
              : mover.move(source, dest),
        ),
        _backend.capabilities.storedBytes,
      );
      return;
    }
    final sourceInfo = await _forCaller(() => _backend.head(source));
    final carried = sourceInfo == null ? null : ageToKeep(sourceInfo);
    await steps.step(() => _forCaller(() => _backend.copy(source, dest)));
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
    await steps.step(
      () =>
          _forCaller(() => _backend.delete(source, ifMatch: sourceInfo?.etag)),
    );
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
    return ScopeErrors.map(call, known, scope.keyPrefix);
  }

  /// [source], with the errors it throws, at any point of the stream, naming
  /// the caller's keys.
  Stream<List<int>> _forCallerStream(
    Stream<List<int>> source,
    Map<String, String> known,
  ) {
    if (keyPrefix == null) return source;
    return ScopeErrors.mapStream(source, known, keyPrefix);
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
        backend: LockedBackend.nameOf(_backend),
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
