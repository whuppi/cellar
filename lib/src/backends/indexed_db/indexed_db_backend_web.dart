import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/browser/browser_persistence.dart';
import 'package:cellar/src/backends/indexed_db/browser/browser_storage.dart';
import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_key_locks.dart';
import 'package:cellar/src/backends/indexed_db/store/handles.dart';
import 'package:cellar/src/backends/indexed_db/store/indexed_db_store.dart';
import 'package:cellar/src/backends/indexed_db/store/volume_host.dart';
import 'package:cellar/src/backends/indexed_db/store/volume_opfs.dart';
import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/capabilities/leftover_sweeper.dart';
import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/capabilities/store_clearer.dart';
import 'package:cellar/src/contract/capabilities/volume_host.dart';
import 'package:cellar/src/contract/dispose_guard.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/key_locks.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/contract/store_access.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/rules/key_validation.dart';
import 'package:meta/meta.dart';

/// Web file storage using IndexedDB.
///
/// Each bucket is one database: an `objects` store holding one small record per
/// object (size, etag, content type, metadata, dates, generation, part count)
/// and a `parts` store holding its body in parts of 4 MiB, keyed by generation:
/// a small part as bytes, a larger one as a Blob. A listing never reads
/// `parts`; a read takes the parts of one generation under a shared Web Lock on
/// that generation's lease, and a write fills a fresh generation part by part
/// under its own exclusive lock, then switches the record in one transaction.
///
/// The `durability` argument is the durability hint every write transaction is
/// opened with. Every window and worker of the origin that opens the same
/// database is coordinated through Web Locks. A page that is not a secure
/// context has no Web Locks: `onNotice` hears, once, that two tabs on the store
/// are not coordinated. There a read may end with `ReadError` when another tab
/// replaced or deleted its object meanwhile, and a materialized handle is good
/// only until then. A page that cannot keep a materialized stream as a file
/// of the origin private file system makes it a Blob in memory instead:
/// `onNotice` hears that, once, too. A throw of `onNotice` goes once to the
/// zone's uncaught-error handler and fails nothing.
///
/// ## Volumes
///
/// This backend offers a [VolumeHost] as `capabilities.volumes`. A volume is
/// not an object: it is a whole IndexedDB database cellar names for the key,
/// which an engine with an IndexedDB-backed virtual filesystem opens and pages
/// through, or, for `VolumeForm.directory`, a folder of the origin private file
/// system. Cellar names, sizes, copies, moves and deletes a volume, and gives
/// no meaning to what is inside it. The keys live in the `reserved` store,
/// apart from the object records, so no listing, count or lifecycle pass sees a
/// volume. A delete never waits for the engine: see `capabilities.leftovers`.
final class IndexedDbBackend with DisposeGuard implements StorageBackend {
  /// Create a backend over the IndexedDB database [databaseName].
  factory IndexedDbBackend({
    required String databaseName,
    Durability durability = Durability.relaxed,
    bool checksum = false,
    bool verifyReads = false,
    void Function(StorageNotice notice)? onNotice,
    Duration? heldStoreWait = const Duration(seconds: 10),
  }) => IndexedDbBackend._seamed(
    databaseName: databaseName,
    durability: durability,
    checksum: checksum,
    verifyReads: verifyReads,
    onNotice: onNotice,
    clock: systemClock,
    heldStoreWait: heldStoreWait,
  );

  /// The constructor the tests reach through [indexedDbBackendWithSeams].
  IndexedDbBackend._seamed({
    required String databaseName,
    required Durability durability,
    required bool checksum,
    required bool verifyReads,
    void Function(StorageNotice notice)? onNotice,
    required Clock clock,
    Duration? heldStoreWait,
  }) : _raw = IndexedDbStore(
         databaseName: databaseName,
         durability: durability,
         clock: clock,
         checksum: checksum,
         verifyReads: verifyReads,
         onNotice: onNotice,
         heldStoreWait: heldStoreWait,
       ) {
    _handles = Handles(
      raw: _raw,
      onNotice: onNotice,
      checkNotDisposed: checkNotDisposed,
    );
    _volumes = VolumeHostStore(
      handles: _handles,
      raw: _raw,
      checkNotDisposed: checkNotDisposed,
      onNotice: onNotice,
    );
    _raw.onFirstOperation = _startOpening;
    if (globalLockManager() == null) {
      tell(
        () => onNotice?.call(
          StorageNotice(
            'Web Locks are not available here (a page that is not a secure '
            'context, or an old browser): other tabs and workers on the '
            'database "$databaseName" are not coordinated with this one, and '
            'storage that a tab left behind is not freed here when it closed in '
            'the middle of a write, or while it still read an object that it '
            'removed. When another tab replaces or deletes an object, a read '
            'of it here may end with ReadError, and a materialized handle of '
            'it must not be used any more: it may fail, or give the bytes of '
            'another object.',
          ),
        ),
      );
    }
  }

  final IndexedDbStore _raw;
  late final Handles _handles;
  late final VolumeHostStore _volumes;

  /// The one-time opening step, started at the first operation and not
  /// awaited by it.
  Future<void>? _opening;

  /// Starts [sweep], the first one of this backend or a later one. A dispose
  /// waits for each. The answer completes when it has ended, however it ends.
  Future<void> _tracked(Future<void> sweep) {
    final ended = sweep.then<void>((_) {}, onError: (Object _) {});
    _raw.background.add(ended);
    return ended;
  }

  void _startOpening() {
    if (_opening != null) return;
    _opening = _tracked(_sweepLeftovers());
  }

  /// Starts the open sweep: tombstone retries, handle folders of gone
  /// instances, the older-layout check once, and the parts no record names. A
  /// failure of the opening's run is ignored: the next sweep removes what this
  /// one did not. A backend that is disposed meanwhile stops it at its next
  /// step.
  Future<void> _sweepLeftovers({DateTime? deletionNow}) async {
    try {
      await _raw.ensureOlder();
      if (_raw.isDisposed) return;
      await _volumes.sweepTombstones(deletionNow: deletionNow);
      if (_raw.isDisposed) return;
      await _raw.sweepGenerations();
    } on IncompatibleStoreError catch (error, stack) {
      // A mark that forbids changes skips the sweep in silence.
      if (!error.readable) Error.throwWithStackTrace(error, stack);
    }
  }

  @override
  String get disposeLabel => 'IndexedDbBackend';

  /// The volumes are this backend's own, through its registry.
  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: IndexedDbVolumes(_volumes),
    mover: _raw,
    storedBytes: _raw,
    conditions: true,
    encryption: false,
    otherWriters: _raw,
    verifier: _raw,
    materializer: _IndexedDbMaterializer(this),
    persistence: _persistence,
    leftovers: _IndexedDbSweeper(this),
    ageStamps: _raw,
    clearer: _IndexedDbClearer(this),
    keyLocks: _keyLocksOffer(),
    storeAccess: _storeAccess,
  );

  late final StoreAccessReporter _storeAccess = IndexedDbStoreAccess(_raw);

  /// The key locks of this database, or null where the page has no lock
  /// manager (a page that is not a secure context, or an old browser).
  KeyLocks? _keyLocksOffer() {
    final locks = globalLockManager();
    if (locks == null) return null;
    return IndexedDbKeyLocks(
      locks: locks,
      databaseName: _raw.databaseName,
      checkNotDisposed: checkNotDisposed,
    );
  }

  final BrowserPersistence _persistence = browserPersistence();

  /// How long [dispose] waits for work the browser does not answer.
  static const Duration _disposeWait = Duration(seconds: 5);

  /// Closes the connection, and waits at most five seconds for the work this
  /// backend started itself: its sweeps, the drain of older objects, and the
  /// removal of a deleted volume's folder. An answer that comes later starts no
  /// further call, and what is left goes with the next sweep of the store.
  /// Calling dispose again waits for the same dispose.
  @override
  Future<void> dispose() => _disposing ??= _disposeOnce();

  Future<void>? _disposing;

  Future<void> _disposeOnce() async {
    markDisposed();
    // A backend at rest has nothing to wait for that the browser might not
    // answer, and makes no timer.
    final atRest = _handles.atRest && _raw.background.isIdle;
    final ended = Future.wait([
      _handles.inTurn(() async {
        if (_handles.live != 0) return;
        final letGo = _handles.letGo;
        _handles.letGo = null;
        await letGo?.call();
      }),
      _raw.dispose(),
    ]);
    await (atRest
        ? ended
        : ended.timeout(_disposeWait, onTimeout: () => const []));
  }

  /// The check for the objects this backend offers in [capabilities].
  void _checkForOffered() => checkNotDisposed();

  // ══════════════════════════════════════════════════════════════════════
  // STORAGE CONTRACT — every call goes to the store, after the older-layout
  // check once at the opening step.
  // ══════════════════════════════════════════════════════════════════════

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) {
    checkNotDisposed();
    validateNewBackendKey(key);
    return _raw.write(key, bytes, options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) {
    checkNotDisposed();
    validateNewBackendKey(key);
    return _raw.writeStream(key, byteStream, options);
  }

  @override
  Stream<List<int>> readStream(String key) {
    return _raw.readStream(key);
  }

  @override
  Future<Uint8List> read(String key) {
    checkNotDisposed();
    return _raw.read(key);
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) {
    checkNotDisposed();
    return _raw.readRange(key, start: start, length: length);
  }

  @override
  Future<ObjectInfo?> head(String key) {
    checkNotDisposed();
    return _raw.head(key);
  }

  @override
  Future<bool> exists(String key) {
    checkNotDisposed();
    return _raw.exists(key);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) {
    checkNotDisposed();
    return _raw.delete(key, ifMatch: ifMatch);
  }

  @override
  Future<void> deletePrefix(String prefix) {
    checkNotDisposed();
    return _raw.deletePrefix(prefix);
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) {
    checkNotDisposed();
    return _raw.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    checkNotDisposed();
    return _raw.walk(prefix, withInfo: withInfo);
  }

  @override
  Future<void> copy(String sourceKey, String destKey) {
    checkNotDisposed();
    validateNewBackendKey(destKey);
    return _raw.copy(sourceKey, destKey);
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) {
    checkNotDisposed();
    return _raw.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    );
  }
}

/// An [IndexedDbBackend] whose clock is the caller's. Only the browser tests
/// call it, through this library's src path: the public libraries never export
/// it, as `fileSystemBackendWithSeams` is not exported.
@visibleForTesting
IndexedDbBackend indexedDbBackendWithSeams({
  required String databaseName,
  Durability durability = Durability.relaxed,
  bool checksum = false,
  bool verifyReads = false,
  void Function(StorageNotice notice)? onNotice,
  Clock? clock,
  Duration? heldStoreWait = const Duration(seconds: 10),
}) => IndexedDbBackend._seamed(
  databaseName: databaseName,
  durability: durability,
  checksum: checksum,
  verifyReads: verifyReads,
  onNotice: onNotice,
  clock: clock ?? systemClock,
  heldStoreWait: heldStoreWait,
);

/// Makes every handle a Blob URL even where the page has files, while
/// [inBlobs] is true. It holds for every backend of the page, so a test puts it
/// back. Only the browser tests call it, through this library's src path.
@visibleForTesting
void indexedDbBackendPutHandlesInBlobs({required bool inBlobs}) =>
    Handles.handlesInBlobs = inBlobs;

/// Completes when the opening step of [backend] has ended, the older-layout
/// check included. Only the browser tests call it, through this library's src
/// path.
@visibleForTesting
Future<void> indexedDbBackendOpening(Object backend) async {
  final b = backend as IndexedDbBackend;
  await b._raw.ensureOlder();
  final opening = b._opening;
  if (opening != null) await opening;
}

/// Whether [backend] holds a rung that still serves objects of an older
/// layout. Only the browser tests call it, through this library's src path.
@visibleForTesting
bool indexedDbBackendHoldsOlderObjects(Object backend) =>
    (backend as IndexedDbBackend)._raw.holdsOlderObjects;

/// Whether this page can make a writable file of the origin private file
/// system (`createWritable`). Only the browser tests call it, through this
/// library's src path.
@visibleForTesting
bool indexedDbBackendCanCreateWritable() => VolumeOpfs.canWrite();

/// Completes when this backend runs no work of its own: the opening sweep,
/// the drain, and the removal of every deleted volume's storage. Only the
/// tests call it, through this library's src path.
@visibleForTesting
Future<void> indexedDbBackendSettled(Object backend) async {
  final b = backend as IndexedDbBackend;
  while (!b._raw.background.isIdle || !b._volumes.released.isIdle) {
    await b._raw.background.idle;
    await b._volumes.released.idle;
  }
}

/// The materializer an [IndexedDbBackend] offers as `capabilities.materializer`.
final class _IndexedDbMaterializer implements ObjectMaterializer {
  _IndexedDbMaterializer(this._backend);

  final IndexedDbBackend _backend;

  /// Materialize on IndexedDB — returns a **Blob URL**.
  ///
  /// The handle is the object URL of a composite Blob of the object's stored
  /// parts: no copy of the bytes of a large one, and the URL reads at any size. The
  /// handle holds a shared lease on the object's generation until its
  /// `dispose`, so a replace, a delete or a sweep leaves the bytes of the
  /// version taken readable until then. An object an older layout still holds
  /// is moved first when there is room; without room the handle is a Blob
  /// built from a copy of its bytes.
  @override
  Future<MaterializedUri> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) async {
    _backend._checkForOffered();
    return _backend._raw.materializeKey(key);
  }

  /// A handle of [stream]: a file of the origin private file system written as
  /// the stream arrives, or a Blob of its parts where no file can be made.
  /// Nothing is stored under [key]. This is the path decrypted handles take.
  @override
  Future<MaterializedUri> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) => _backend._handles.materializeStream(stream, key: key);
}

/// The sweeper an [IndexedDbBackend] offers as `capabilities.leftovers`.
final class _IndexedDbSweeper implements LeftoverSweeper {
  _IndexedDbSweeper(this._backend);

  final IndexedDbBackend _backend;

  /// Removes what dead work left: the databases and folders of deleted volumes,
  /// those of volume copies that never finished, the handle files of instances
  /// that are gone, and the parts that no record names. The first operation of
  /// a backend starts one such sweep by itself.
  ///
  /// Web Locks prove what is dead. On a page without them the parts and the
  /// handle files stay, and an unfinished copy goes only when it began more
  /// than a day before [deletionNow]. Such a page frees the parts of what it
  /// deletes or clears as a part of that change.
  @override
  Future<void> sweep({DateTime? deletionNow}) async {
    _backend._checkForOffered();
    final opening = _backend._opening;
    if (opening == null) {
      final run = _backend._sweepLeftovers(deletionNow: deletionNow);
      _backend._opening = _backend._tracked(run);
      return run;
    }
    final run = _after(opening, deletionNow);
    unawaited(_backend._tracked(run));
    return run;
  }

  Future<void> _after(Future<void> opening, DateTime? deletionNow) async {
    await opening;
    if (_backend._raw.isDisposed) return;
    await _backend._sweepLeftovers(deletionNow: deletionNow);
  }
}

/// The clearer an [IndexedDbBackend] offers as `capabilities.clearer`.
final class _IndexedDbClearer implements StoreClearer {
  _IndexedDbClearer(this._backend);

  final IndexedDbBackend _backend;

  /// Removes every object, volume and the whole reserved store, strangers
  /// included, leaving the database at this build's format mark. The commit
  /// counter is kept and counts this clear. The database of a volume that an
  /// engine holds open goes when the engine closes it: this call waits at most
  /// one second for a database the browser has not removed. A database whose
  /// format is newer than this build is refused with [IncompatibleStoreError]
  /// before anything changes: this build does not know what a newer major keeps
  /// in the reserved store.
  @override
  Future<void> clear() async {
    _backend._checkForOffered();
    await _backend._raw.ensureOlder();
    final keys = await _backend._raw.volumeKeys('');
    final tombstones = await _backend._raw.tombstones();
    for (final key in keys) {
      try {
        await _backend._volumes.delete(key);
      } on CorruptedRecordError {
        // A volume of a form this build cannot read stays for the clear below.
      }
    }
    await Future.wait([
      for (final tombstone in tombstones)
        _backend._volumes.discard(tombstone.name, tombstone.form),
    ]);
    await _backend._raw.clearStore();
  }
}
