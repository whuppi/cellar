import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:web/web.dart' as web;

import 'package:cellar/src/backends/indexed_db/browser_persistence.dart';
import 'package:cellar/src/backends/indexed_db/browser_storage.dart';
import 'package:cellar/src/backends/indexed_db/web_locks_coordination.dart';
import 'package:cellar/src/decorators/chunked/chunk_coordination.dart';
import 'package:cellar/src/core/chunk_store.dart';
import 'package:cellar/src/core/conditions.dart';
import 'package:cellar/src/decorators/chunked/chunked_backend.dart';
import 'package:cellar/src/core/backend_capabilities.dart';
import 'package:cellar/src/core/dispose_guard.dart';
import 'package:cellar/src/core/volume.dart';
import 'package:cellar/src/core/volume_host.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:cellar/src/core/key_validation.dart';
import 'package:cellar/src/core/list_page.dart';
import 'package:cellar/src/core/storage_backend.dart';
import 'package:cellar/src/core/materialized_object.dart';
import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/core/object_materializer.dart';
import 'package:cellar/src/core/other_writers.dart';
import 'package:cellar/src/core/write_options.dart';
import 'package:cellar/src/core/errors.dart';

/// Web file storage using IndexedDB.
///
/// Layered on [ChunkedBackend] (which owns the
/// chunk-and-manifest algorithm) over a thin [_RawIndexedDbBackend]
/// (which owns the JS-interop / IndexedDB primitives). This means:
///
/// - The chunking logic is shared with any other backend that wants
///   it; tests against `ChunkedBackend` over an in-memory
///   backing prove the algorithm without needing a browser.
/// - This file owns ONLY the web-specific bits: opening a database,
///   reading/writing single records, and producing Blob URLs from
///   chunked records (the only operation that genuinely cannot be
///   abstracted across native and web).
///
/// Default chunk size is 64 KiB — see [ChunkedBackend] for the
/// rationale; override via the constructor to change it.
///
/// ## Volumes
///
/// This backend offers a [VolumeHost] as `capabilities.volumes`. A volume is
/// not an object: it is a whole IndexedDB database cellar names for the key,
/// which an engine with an IndexedDB-backed virtual filesystem opens and pages
/// through. Cellar names, sizes, copies and deletes that database and never
/// reads what is inside it. The keys live in a registry object store beside
/// the object records, which no object operation reads, so no listing, count
/// or lifecycle pass sees a volume. A delete never waits for the engine:
/// see [sweepTombstones].
class IndexedDbBackend extends ChunkedBackend implements ObjectMaterializer {
  /// Create a backend over the IndexedDB database [databaseName].
  ///
  /// [durability] is the durability hint every write transaction is opened
  /// with: `relaxed` lets the browser acknowledge a commit before it is on
  /// the disk, `strict` waits for the disk. See [Durability].
  ///
  /// Every window and worker of the origin that opens the same [databaseName] is
  /// coordinated through Web Locks, so two tabs on one store never remove
  /// the chunks of a write that is filling or a read that is running. A page
  /// that is not a secure context has no Web Locks: [onNotice] hears, once,
  /// that two tabs on the store are not coordinated. A page that cannot keep
  /// a materialized object as a file of the origin private file system makes
  /// it a Blob in memory instead: [onNotice] hears that, once, too.
  ///
  /// Chunk records that a tab left when it died mid-write are removed by the
  /// next commit or delete of their key, or by [sweep]. A `Cellar` starts a
  /// [sweep] for each bucket it opens; a caller that uses this class directly
  /// calls it itself.
  IndexedDbBackend({
    required String databaseName,
    Durability durability = Durability.relaxed,
    super.chunkSize = ChunkedBackend.defaultChunkSize,
    super.checksum,
    super.verifyReads,
    void Function(String message)? onNotice,
  }) : _onNotice = onNotice,
       super(
         inner: _RawIndexedDbBackend(
           databaseName: databaseName,
           durability: durability,
         ),
         coordination: _coordinationOf(databaseName, onNotice),
       );

  final void Function(String message)? _onNotice;

  /// The coordination of the database [databaseName]: Web Locks when the global
  /// scope has them, else this instance alone, which [onNotice] is told.
  static ChunkCoordination _coordinationOf(
    String databaseName,
    void Function(String message)? onNotice,
  ) {
    final locks = globalLockManager();
    if (locks != null) return WebLocksCoordination(databaseName, locks);
    try {
      onNotice?.call(
        'Web Locks are not available here (a page that is not a secure '
        'context, or an old browser): other tabs and workers on the '
        'database "$databaseName" are not coordinated with this one.',
      );
    } catch (_) {
      // A notice is told, never a reason to fail the constructor.
    }
    return MemoryChunkCoordination();
  }

  @override
  String get disposeLabel => 'IndexedDbBackend';

  /// The volumes are this backend's own, through its registry; the raw store
  /// beneath it is not offered, since the chunk layer above it is this class.
  @override
  BackendCapabilities get capabilities => _capabilities;

  // The chunk layer's mover: the raw store has a chunk store, so a move
  // copies the chunk records and then commits in one step that keeps the
  // time the object was written.
  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: _IndexedDbVolumes(this),
    chunkStore: null,
    mover: super.capabilities.mover,
    // The chunk layer's reports of objects: a volume is no object, and the
    // engine's writes are no change of one.
    storedBytes: super.capabilities.storedBytes,
    // The chunk layer's: the etag of an object is the etag of its
    // manifest record.
    conditions: super.capabilities.conditions,
    // The raw store's: every commit of an object is one of its transactions,
    // and a change of a volume is none.
    otherWriters: super.capabilities.otherWriters,
    verifier: super.capabilities.verifier,
    materializer: this,
    // The grant covers the whole origin, so every database of it.
    persistence: _persistence,
  );

  final BrowserPersistence _persistence = browserPersistence();

  @override
  Future<void> dispose() async {
    // The chunk layer first: a cleanup it has running still needs the
    // backing. Then this class disposes the raw backing it constructed —
    // that closes the IDBDatabase connection, unblocking deleteDatabase and
    // version upgrades from other tabs.
    await super.dispose();
    await inner.dispose();
  }

  // ══════════════════════════════════════════════════════════════════════
  // VOLUMES — a whole IndexedDB database per key
  // ══════════════════════════════════════════════════════════════════════
  //
  // A volume is a database of its own with a registry record beside the
  // objects. The registry is a store no object operation reads, so nothing
  // here changes what a listing, a count or a lifecycle pass sees.

  _RawIndexedDbBackend get _raw => inner as _RawIndexedDbBackend;

  /// Asks for the deletion of the database [name] and completes when the
  /// browser has answered or says the request is blocked by an open
  /// connection, whichever comes first. A blocked request is not given up:
  /// the browser completes it when the connection closes, and the tombstone
  /// of [name] is removed then. A page that closes first drops the request
  /// and leaves the tombstone, which [sweepTombstones] retries.
  Future<void> _discard(String name) {
    final settled = Completer<void>();
    void settle() {
      if (!settled.isCompleted) settled.complete();
    }

    final web.IDBOpenDBRequest request;
    try {
      request = _indexedDb.deleteDatabase(name);
    } catch (_) {
      return Future<void>.value();
    }
    request.onblocked = (web.Event event) {
      settle();
    }.toJS;
    request.onerror = (web.Event event) {
      settle();
    }.toJS;
    request.onsuccess = (web.Event event) {
      settle();
      unawaited(_forget(name));
    }.toJS;
    return settled.future;
  }

  /// Removes the tombstone of [name], whose database is gone. A failure
  /// leaves it for the next sweep: the delete of a database that is gone is
  /// a delete of nothing.
  Future<void> _forget(String name) async {
    try {
      await _raw.removeTombstone(name);
    } catch (_) {
      // Retried by the next sweep.
    }
  }

  /// Asks again for the deletion of every database a delete or a copy left a
  /// tombstone for: databases that were open in another connection when the
  /// delete asked, and half copies of a copy that did not commit. Completes
  /// when each has been answered or is blocked, never when a blocked one is
  /// done, so it never waits on an engine. Each database that goes takes its
  /// tombstone with it.
  ///
  /// It also removes the files of materialized objects that a closed tab or
  /// worker left in the origin private file system: an instance folder of
  /// this database whose handle lock nobody holds. A folder whose lock is
  /// held belongs to a live backend object and stays.
  ///
  /// A `Cellar` starts it, without waiting, for each bucket it opens: an
  /// open is never slower for it. A caller that uses this class directly calls
  /// it itself.
  Future<void> sweepTombstones() async {
    checkNotDisposed();
    final cutoff = DateTime.now().toUtc().subtract(_copyLeftoverAge);
    for (final tombstone in await _raw.tombstones()) {
      // A copy puts its tombstone first and removes it in the transaction
      // that commits it, so a young one is a copy another tab is filling:
      // deleting its database would leave a record that names nothing.
      if (tombstone.copy && !tombstone.putAt.isBefore(cutoff)) continue;
      await _discard(tombstone.name);
    }
    await _sweepHandles();
  }

  /// How old the tombstone of a copy must be before the sweep takes it for
  /// a copy that died.
  static const Duration _copyLeftoverAge = Duration(days: 1);

  /// A name for the database of a new volume of this bucket, from the
  /// bucket's own database name, so the same key in two buckets is two
  /// databases, and from 16 random hex digits, so a key that is deleted and
  /// made again is another database.
  String _newVolumeName() =>
      '${_raw.databaseName}__volume__${_newIncarnation()}';

  Future<Volume> _volumeCreate(String key) async {
    checkNotDisposed();
    validateKeyForWrite(key);
    // One transaction reads the record and puts a new one when there is none,
    // so two tabs asking at once are answered one name. The engine creates
    // the database when it first opens it: until then the volume has a size
    // of zero.
    final name = await _raw.volumeCreate(key, _newVolumeName);
    return VolumeIndexedDb(key: key, databaseName: name);
  }

  Future<List<String>> _volumeKeys(String prefix) async {
    checkNotDisposed();
    validatePrefix(prefix);
    return _raw.volumeKeys(prefix);
  }

  Future<int> _volumeSize(String key) async {
    checkNotDisposed();
    validateKey(key);
    final name = await _raw.volumeName(key);
    if (name == null) return 0;
    return _volumeDbSize(name, key);
  }

  Future<void> _volumeDelete(String key) async {
    checkNotDisposed();
    validateKey(key);
    final name = await _raw.deleteVolume(key);
    if (name != null) unawaited(_discard(name));
  }

  Future<void> _volumeCopyTo(
    String key,
    IndexedDbBackend dest,
    String destKey,
  ) async {
    checkNotDisposed();
    dest.checkNotDisposed();
    validateKey(key);
    validateKeyForWrite(destKey);
    final source = await _raw.volumeName(key);
    if (source == null) throw ObjectNotFoundError(key);
    if (await dest._raw.volumeName(destKey) != null) {
      throw KeyConflictError(destKey, conflictsWith: destKey);
    }
    // The tombstone of the copy is put first: a crash before the commit
    // leaves it, and the sweep removes the half copy. The commit puts the
    // destination's record and removes the tombstone in one transaction.
    final name = dest._newVolumeName();
    await dest._raw.putTombstone(name, destKey);
    await _copyVolumeDb(source, key, name, destKey, dest._raw._durability);
    await volumeCopyBeforeCommit?.call(destKey);
    await dest._raw.commitVolumeCopy(destKey, name);
  }

  Future<void> _volumeMoveTo(
    String key,
    IndexedDbBackend dest,
    String destKey,
  ) async {
    checkNotDisposed();
    dest.checkNotDisposed();
    validateKey(key);
    validateKeyForWrite(destKey);
    if (dest._raw.databaseName == _raw.databaseName) {
      // One bucket database: the record is re-keyed and the database is not
      // copied.
      await _raw.moveVolume(key, destKey);
      return;
    }
    await _volumeCopyTo(key, dest, destKey);
    await _volumeDelete(key);
  }

  // ══════════════════════════════════════════════════════════════════════
  // MATERIALIZE — Blob URL from chunked records
  // ══════════════════════════════════════════════════════════════════════

  /// Materialize on IndexedDB — returns a **Blob URL**.
  ///
  /// Web has no filesystem, so [MaterializedUri.uri] is an object
  /// URL (e.g. `blob:https://app.example.com/uuid`). Usable with most
  /// browser APIs (`<audio src=...>`, `<img src=...>`, `fetch(url)`,
  /// anchor downloads). NOT usable with native FFI — which doesn't run
  /// on web anyway.
  ///
  /// ## The file
  ///
  /// The object's chunks are read one at a time and written to a file of the
  /// origin private file system, `cellar-handles/d-<database>/<instance>/<n>`,
  /// and the URL is that file's. A file the browser holds on disk reads back
  /// at any size, and the heap holds one chunk. While a backend object has a
  /// handle it holds the Web Lock `cellar h <database> <instance>`;
  /// [sweepTombstones] removes the folder of an instance whose lock nobody
  /// holds, so a tab that died leaves nothing for long. The file is the
  /// handle's own: [MaterializedObject.dispose] revokes the URL and removes it,
  /// and nothing else does while the handle lives, so an overwrite or a
  /// delete of the key leaves the handle's bytes as they were. The copy uses
  /// the origin's storage until it is released.
  ///
  /// A write the browser refuses for lack of room is a [StorageFullError]; any
  /// other failure of the file is a [ReadError].
  ///
  /// ## Without the file
  ///
  /// A page with no `navigator.storage.getDirectory`, no `createWritable` on
  /// a file handle (Chrome before 86, Firefox before 111, Safari before 26),
  /// no Web Locks, or one that refuses them (a `SecurityError`, a
  /// `NotSupportedError` or a `TypeError` on first use) gets a `Blob` built
  /// from one `Blob` per chunk, and `onNotice` hears of it once. The decision
  /// is made once per object. Such a Blob may not be readable above a few
  /// hundred megabytes: a read of it fails.
  ///
  /// ## Decrypt + exclusive
  ///
  /// [decrypt] is a no-op at this layer — the
  /// `EncryptedBackend` decorator intercepts upstream. If
  /// this code is reached on encrypted bytes, the blob URL exposes the
  /// ciphertext.
  ///
  /// [exclusive] is also a no-op: every call makes a handle of its own, so
  /// callers always get an independent handle.
  @override
  Future<MaterializedUri> materialize(
    String key, {
    bool decrypt = true,
    bool exclusive = false,
  }) async {
    // A reader of the object, so an overwrite meanwhile leaves the chunks
    // this call is reading in place until the handle is built. The browser
    // refusing to make the file, the blob or its URL is a failed read.
    return readingObject(
      key,
      (manifest) => _reading(key, () async {
        final folder = await _takeHandleSlot();
        if (folder == null) return _blobHandle(key, manifest);
        return _fileHandle(key, manifest, folder);
      }),
    );
  }

  /// A Blob built a part at a time: one `Blob` per chunk as it is read, then
  /// one of those.
  Future<MaterializedUri> _blobHandle(
    String key,
    ChunkedManifest manifest,
  ) async {
    final parts = <JSAny>[];
    for (var i = 0; i < manifest.chunkCount; i++) {
      final bytes = await readChunk(key, manifest.generation, i);
      parts.add(web.Blob([bytes.toJS].toJS));
    }
    final blob = manifest.contentType != null
        ? web.Blob(parts.toJS, web.BlobPropertyBag(type: manifest.contentType!))
        : web.Blob(parts.toJS);
    final url = web.URL.createObjectURL(blob);
    return MaterializedUri(
      uri: Uri.parse(url),
      key: key,
      isSnapshot: true,
      dispose: () async {
        web.URL.revokeObjectURL(url);
      },
    );
  }

  /// A file of [folder], written a chunk at a time, and its URL. The slot
  /// [_takeHandleSlot] gave is given back when the handle is released, or
  /// here when the file cannot be made.
  Future<MaterializedUri> _fileHandle(
    String key,
    ChunkedManifest manifest,
    web.FileSystemDirectoryHandle folder,
  ) async {
    final name = '${_nextHandle++}';
    final String url;
    try {
      final file = await folder
          .getFileHandle(name, web.FileSystemGetFileOptions(create: true))
          .toDart;
      final writable = await file.createWritable().toDart;
      try {
        for (var i = 0; i < manifest.chunkCount; i++) {
          final bytes = await readChunk(key, manifest.generation, i);
          await writable.write(bytes.toJS).toDart;
        }
        await writable.close().toDart;
      } catch (_) {
        try {
          await writable.abort().toDart;
        } catch (_) {
          // The write failed already; the file is removed below.
        }
        rethrow;
      }
      final stored = await file.getFile().toDart;
      final contentType = manifest.contentType;
      url = web.URL.createObjectURL(
        contentType == null
            ? stored
            : stored.slice(0, stored.size, contentType),
      );
    } catch (error, stack) {
      await _removeHandleFile(folder, name);
      await _giveBackHandleSlot();
      if (error is! StorageError &&
          _jsErrorName(error) == 'QuotaExceededError') {
        Error.throwWithStackTrace(mapWriteFailure(key, error), stack);
      }
      rethrow;
    }
    return MaterializedUri(
      uri: Uri.parse(url),
      key: key,
      isSnapshot: true,
      dispose: () async {
        web.URL.revokeObjectURL(url);
        await _removeHandleFile(folder, name);
        await _giveBackHandleSlot();
      },
    );
  }

  /// Removes the file [name] of [folder]. A failure is swallowed: the sweep
  /// takes what is left.
  Future<void> _removeHandleFile(
    web.FileSystemDirectoryHandle folder,
    String name,
  ) async {
    try {
      await folder.removeEntry(name).toDart;
    } catch (_) {
      // The sweep of a later backend object takes it.
    }
  }

  /// 16 lowercase hex digits drawn once, naming this object's folder and lock.
  late final String _handleInstance = _newIncarnation();

  int _nextHandle = 0;

  /// The handles this object has made and not yet released.
  int _liveHandles = 0;

  /// Lets go of the handle lock; set while [_liveHandles] is above zero.
  void Function()? _letGoHandleLock;

  /// Whether handles are files: null until the first one decides it.
  bool? _handlesAreFiles;

  /// Forces the fallback of a page that cannot make files, for a test that
  /// sets it before the first handle of an object and restores it after.
  @visibleForTesting
  static bool handlesInBlobs = false;

  /// Handle bookkeeping runs one at a time, so the lock is taken before the
  /// first file is made and let go after the last one is released.
  Future<void> _handleTurn = Future<void>.value();

  Future<T> _inHandleTurn<T>(Future<T> Function() body) {
    final run = _handleTurn.then((_) => body());
    _handleTurn = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  /// Counts one more live handle and answers the folder its file goes in, or
  /// null when handles are Blobs. The first live handle takes the lock.
  Future<web.FileSystemDirectoryHandle?> _takeHandleSlot() =>
      _inHandleTurn(() async {
        if (_handlesAreFiles == false) return null;
        final locks = globalLockManager();
        if (_handlesAreFiles == null &&
            (handlesInBlobs ||
                locks == null ||
                _storageManager() == null ||
                !_canCreateWritable())) {
          _useBlobHandles();
          return null;
        }
        void Function()? taken;
        try {
          if (_liveHandles == 0) {
            taken = await holdLock(
              locks!,
              handleLockName(_raw.databaseName, _handleInstance),
            );
          }
          var folder = await _storageManager()!.getDirectory().toDart;
          for (final name in [
            _handlesFolder,
            _handleDatabaseFolder,
            _handleInstance,
          ]) {
            folder = await folder
                .getDirectoryHandle(
                  name,
                  web.FileSystemGetDirectoryOptions(create: true),
                )
                .toDart;
          }
          if (taken != null) _letGoHandleLock = taken;
          _liveHandles++;
          _handlesAreFiles = true;
          return folder;
        } catch (error) {
          taken?.call();
          if (_handlesAreFiles == null && _pageRefusesFiles(error)) {
            _useBlobHandles();
            return null;
          }
          rethrow;
        }
      });

  Future<void> _giveBackHandleSlot() => _inHandleTurn(() async {
    _liveHandles--;
    if (_liveHandles == 0) {
      final letGo = _letGoHandleLock;
      _letGoHandleLock = null;
      letGo?.call();
    }
  });

  void _useBlobHandles() {
    _handlesAreFiles = false;
    try {
      _onNotice?.call(
        'The origin private file system or Web Locks are not available '
        'here: a materialized object of the database "${_raw.databaseName}" is a '
        'Blob in memory, which may not be readable above a few hundred '
        'megabytes.',
      );
    } catch (_) {
      // A notice is told, never a reason to fail a materialize.
    }
  }

  /// Removes the folder of every instance of this database whose backend
  /// object is gone: one whose handle lock this call is granted. A failure is
  /// swallowed per folder, and for the walk as a whole.
  Future<void> _sweepHandles() async {
    final locks = globalLockManager();
    final storage = _storageManager();
    if (locks == null || storage == null) return;
    try {
      final root = await storage.getDirectory().toDart;
      final handles = await root.getDirectoryHandle(_handlesFolder).toDart;
      final database = await handles
          .getDirectoryHandle(_handleDatabaseFolder)
          .toDart;
      final instances = <String>[];
      final names = database.callMethod<JSObject>('keys'.toJS);
      while (true) {
        final step = await names
            .callMethod<JSPromise<JSObject>>('next'.toJS)
            .toDart;
        if (step.getProperty<JSBoolean>('done'.toJS).toDart) break;
        instances.add(step.getProperty<JSString>('value'.toJS).toDart);
      }
      for (final instance in instances) {
        if (instance == _handleInstance) continue;
        try {
          final letGo = await holdLock(
            locks,
            handleLockName(_raw.databaseName, instance),
            ifAvailable: true,
          );
          if (letGo == null) continue;
          try {
            await database
                .removeEntry(
                  instance,
                  web.FileSystemRemoveOptions(recursive: true),
                )
                .toDart;
          } finally {
            letGo();
          }
        } catch (_) {
          // The next sweep takes it.
        }
      }
    } catch (_) {
      // No folder of handles yet, or the browser refused the walk.
    }
  }

  /// The folder of the origin private file system that holds every handle.
  static const String _handlesFolder = 'cellar-handles';

  /// The folder of this database's handles. The prefix keeps the name a
  /// folder can have whatever the database is called: `.` and `..` are none.
  String get _handleDatabaseFolder =>
      'd-${Uri.encodeComponent(_raw.databaseName)}';

  /// The storage manager of the global scope, or null when it has no
  /// `getDirectory`.
  static web.StorageManager? _storageManager() {
    final navigator = globalContext.getProperty<JSAny?>('navigator'.toJS);
    if (navigator.isUndefinedOrNull) return null;
    final storage = (navigator! as JSObject).getProperty<JSAny?>(
      'storage'.toJS,
    );
    if (storage.isUndefinedOrNull) return null;
    return (storage! as JSObject).has('getDirectory')
        ? storage as web.StorageManager
        : null;
  }

  /// Whether a file handle of this page can be written with `createWritable`.
  static bool _canCreateWritable() {
    final handle = globalContext.getProperty<JSAny?>(
      'FileSystemFileHandle'.toJS,
    );
    if (handle.isUndefinedOrNull) return false;
    final prototype = (handle! as JSObject).getProperty<JSAny?>(
      'prototype'.toJS,
    );
    return !prototype.isUndefinedOrNull &&
        (prototype! as JSObject).has('createWritable');
  }

  /// Whether [error] says the page does not allow files or locks at all.
  static bool _pageRefusesFiles(Object error) => const {
    'SecurityError',
    'NotSupportedError',
    'TypeError',
  }.contains(_jsErrorName(error));
}

// ══════════════════════════════════════════════════════════════════════════
// Raw IndexedDB backend — single-record I/O over IndexedDB.
//
// Implements [StorageBackend] but ONLY for the simple key→bytes
// case. The chunking layer above ([ChunkedBackend]) is what
// makes this usable for arbitrary-size objects. Splitting the two lets
// the chunking algorithm be tested off-web against an in-memory
// backing — no JS runtime required for unit tests.
// ══════════════════════════════════════════════════════════════════════════

/// The volumes an [IndexedDbBackend] hosts. A host of its own, not the backend
/// itself, since the backend's `delete` is an object's.
final class _IndexedDbVolumes implements VolumeHost {
  _IndexedDbVolumes(this._backend);

  final IndexedDbBackend _backend;

  @override
  Future<Volume> create(String key) => _backend._volumeCreate(key);

  @override
  Future<List<String>> keys(String prefix) => _backend._volumeKeys(prefix);

  @override
  Future<int> size(String key) => _backend._volumeSize(key);

  @override
  Future<void> delete(String key) => _backend._volumeDelete(key);

  @override
  Future<void> copyTo(String key, VolumeHost dest, String destKey) async {
    await _backend._volumeCopyTo(key, _destination(dest), destKey);
  }

  @override
  Future<void> moveTo(String key, VolumeHost dest, String destKey) async {
    await _backend._volumeMoveTo(key, _destination(dest), destKey);
  }

  static IndexedDbBackend _destination(VolumeHost dest) {
    if (dest is _IndexedDbVolumes) return dest._backend;
    throw ArgumentError.value(
      dest,
      'dest',
      'an IndexedDB volume can only be copied or moved to an IndexedDB host',
    );
  }
}

/// Called by every volume copy between the fill of its new database and its
/// commit, with the destination key, so a test can hold a copy at the point
/// where it is exposed to another tab's sweep. Not exported by the package.
@visibleForTesting
Future<void> Function(String destKey)? volumeCopyBeforeCommit;

/// 16 random lowercase hex digits: the name of one incarnation of a volume.
String _newIncarnation() => [
  for (var i = 0; i < 8; i++)
    _incarnationRandom.nextInt(256).toRadixString(16).padLeft(2, '0'),
].join();

final Random _incarnationRandom = Random.secure();

class _RawIndexedDbBackend
    with DisposeGuard
    implements StorageBackend, ChunkStore, OtherWriters {
  _RawIndexedDbBackend({
    required String databaseName,
    required Durability durability,
  }) : _databaseName = databaseName,
       _durability = durability;
  final String _databaseName;
  final Durability _durability;

  /// The two object stores: objects, and the registry of volumes. The
  /// objects' identifier tracks the store name already written to every
  /// user's browser — rename it and the store goes missing.
  static const _storeName = 'files';
  static const _volumesStore = 'volumes';

  /// The key a tombstone of a database is put under, followed by the
  /// database's name. No volume key can begin with a dot.
  static const _tombstonePrefix = '.tombstone/';

  // The current schema version — the last rung of _upgrade.
  static const _dbVersion = 3;

  /// The registry store a development build made at version 2; the upgrade to
  /// version 3 deletes it.
  static const _legacyRegistryStore = 'engines';

  /// The bucket's database name — the stem every volume this bucket owns is
  /// named from.
  String get databaseName => _databaseName;

  web.IDBDatabase? _db;

  @override
  String get disposeLabel => 'IndexedDbBackend';

  @override
  late final BackendCapabilities capabilities = BackendCapabilities(
    volumes: null,
    chunkStore: this,
    // IndexedDB has no rename.
    mover: null,
    storedBytes: null,
    // Every record has an etag, and a condition is checked inside the
    // transaction of the change.
    conditions: true,
    otherWriters: this,
    verifier: null,
    materializer: null,
    // The raw store is one database of the origin: the grant is the origin's,
    // which the facade asks through the backend on top of it.
    persistence: null,
  );

  @override
  Future<void> dispose() async {
    markDisposed();
    _db?.close();
    _db = null;
  }

  /// The open connection, opening it first when it is closed. A failure to
  /// open is what [failed] makes of it: the caller says whether the operation
  /// is a read or a write of its key.
  Future<web.IDBDatabase> _getDb(
    StorageError Function(Object? failure) failed,
  ) async {
    // Every operation on this backend goes through _getDb — one guard
    // here covers the whole surface.
    checkNotDisposed();
    if (_db != null) return _db!;

    final completer = Completer<web.IDBDatabase>();
    final web.IDBOpenDBRequest request;
    try {
      request = _indexedDb.open(_databaseName, _dbVersion);
    } catch (error) {
      throw failed(error);
    }

    request.onupgradeneeded = _guarded(
      completer,
      failed,
      (web.IDBVersionChangeEvent event) {
        _upgrade(
          request.result as web.IDBDatabase,
          request.transaction!,
          event.oldVersion,
        );
      },
      // A rung that failed leaves the schema half built: the upgrade must
      // not commit.
      onFailure: () => request.transaction?.abort(),
    ).toJS;

    // A blocked open is not a failure: another connection still holds an
    // older version, and the open proceeds the moment that connection
    // closes. Every connection this package holds closes itself on
    // versionchange, so the wait ends on its own.

    request.onsuccess = _guarded(completer, failed, (web.Event event) {
      final db = request.result as web.IDBDatabase;
      _closeOnVersionChange(db, onClosed: () => _db = null);
      _db = db;
      completer.complete(db);
    }).toJS;

    request.onerror = _guarded(completer, failed, (web.Event event) {
      completer.completeError(
        failed(request.error ?? 'Failed to open IndexedDB "$_databaseName"'),
      );
    }).toJS;

    return completer.future;
  }

  Future<web.IDBDatabase> _getDbToRead(String key) =>
      _getDb((failure) => mapReadFailure(key, failure));

  /// The schema ladder. Every change is one rung, numbered by the version
  /// that introduced it. A database at version N runs rungs N+1 through
  /// [_dbVersion], in order; a fresh one runs all of them. Adding a rung
  /// means appending here and bumping [_dbVersion] — never editing an
  /// earlier rung, which installs have already run.
  ///
  /// [tx] is the versionchange transaction, for a rung that has to
  /// transform records rather than only add a store.
  static void _upgrade(
    web.IDBDatabase db,
    web.IDBTransaction tx,
    int oldVersion,
  ) {
    if (oldVersion < 1) db.createObjectStore(_storeName);
    // Version 2 existed only in development builds, with the registry in a
    // store of another name; a rung of its own would never run on a released
    // database.
    if (oldVersion < 3) {
      if (db.objectStoreNames.contains(_legacyRegistryStore)) {
        db.deleteObjectStore(_legacyRegistryStore);
      }
      db.createObjectStore(_volumesStore);
    }
  }

  // Reads only. A write never reaches these: a request's `success` says
  // nothing about whether its transaction commits, so every write goes
  // through [_write]. [key] is the object or prefix the read is for, named
  // in the [ReadError] of a failure.

  Future<web.IDBObjectStore> _readStore(String key) =>
      _readStoreNamed(_storeName, key);

  Future<web.IDBObjectStore> _readStoreNamed(String name, String key) async {
    final db = await _getDbToRead(key);
    return db.transaction(name.toJS, 'readonly').objectStore(name);
  }

  Future<JSAny?> _readRequest(web.IDBRequest request, String key) {
    final completer = Completer<JSAny?>();
    StorageError failed(Object? failure) => mapReadFailure(key, failure);
    request.onsuccess = _guarded(completer, failed, (web.Event event) {
      completer.complete(request.result);
    }).toJS;
    request.onerror = _guarded(completer, failed, (web.Event event) {
      completer.completeError(failed(request.error ?? 'the request failed'));
    }).toJS;
    return completer.future;
  }

  // ── Write transactions ──

  /// The first failure a write reported since a write last committed, kept as
  /// text. A browser may close every connection of the origin after a
  /// backing-store error (Chrome was observed to), and the writes that follow
  /// then fail with an `InvalidStateError` that says nothing about why. The
  /// failure is forgotten when a write commits: the connection works.
  String? _firstWriteFailure;

  /// The error a failed write to [key] is reported as. Records the first
  /// failure, and says of a later `InvalidStateError` that it may follow from
  /// it: the error alone does not tell the cause.
  WriteError _writeFailed(String key, Object? failure) {
    final mapped = mapWriteFailure(key, failure);
    final earlier = _firstWriteFailure;
    if (earlier != null && _jsErrorName(failure) == 'InvalidStateError') {
      return WriteError(
        key,
        cause:
            'an earlier write failed ($earlier), and this failure might '
            'follow from it: ${mapped.cause}',
      );
    }
    _firstWriteFailure ??= '${mapped.cause}';
    return mapped;
  }

  /// Runs [body] in one read-write transaction over [stores] of this
  /// bucket's database and completes when the transaction has committed
  /// (see [_commit]). [key] names the object the write is for, in the errors.
  ///
  /// [body] is synchronous and must stay so: a body written `async` is
  /// refused at run time.
  ///
  /// A write that [counts] reads the number of commits of the objects store
  /// first and puts it back raised by one, in the same transaction, so a
  /// change that commits is counted and one that does not is not. The read
  /// is placed before the body's own requests, so a prefix delete that wipes
  /// the store still finds the number it read and puts it back, raised, after
  /// its range delete. A counted write opens the objects store as well. When
  /// the transaction has completed, this instance's own count is raised and
  /// [onCommitted] runs, before the returned future completes.
  Future<T> _write<T>(
    List<String> stores,
    String key,
    T Function(_WriteTx tx) body, {
    bool counts = true,
    void Function()? onCommitted,
  }) async {
    final db = await _getDb((failure) => _writeFailed(key, failure));
    final result = await _commit(
      db,
      [...stores, if (counts && !stores.contains(_storeName)) _storeName],
      key,
      (tx) {
        if (counts) {
          final files = tx.store(_storeName);
          tx.read(files.get(_commitsKey.toJS), (current) {
            final count = current == null ? 0 : (current as JSNumber).toDartInt;
            files.put((count + 1).toJS, _commitsKey.toJS);
          });
        }
        return body(tx);
      },
      durability: _durability,
      failed: _writeFailed,
      onCommitted: () {
        if (counts) _own++;
        onCommitted?.call();
      },
    );
    _firstWriteFailure = null;
    return result;
  }

  // ── Other writers ──
  //
  // The objects store holds one more record, at [_commitsKey]: the number of
  // commits ever made to the store by any instance, raised by each commit
  // inside its own transaction. This instance counts its own commits, when
  // their transactions complete, in [_own]. Transactions with overlapping
  // scopes run in the order they were created, and every counted commit
  // opens the objects store, so a commit created before another has
  // completed, and been counted in [_own], before the other reads the number:
  // what a transaction reads less [_own] is the commits of other instances,
  // whatever this instance has in flight, and a commit that fails is in
  // neither.

  /// The key of the number of commits: the empty string. No record key is
  /// empty, and it sorts before every other key, so a range that begins after
  /// it loses no record.
  static const String _commitsKey = '';

  /// The commits of this instance that have completed and were counted.
  int _own = 0;

  @override
  Future<int> mark() async {
    checkNotDisposed();
    int? count;
    int? others;
    // A write transaction that writes nothing: it is ordered among this
    // instance's own commits, which are counted in [_own] when theirs
    // complete, before this one's completes.
    await _write<void>(
      [_storeName],
      '',
      (tx) {
        tx.read(tx.store(_storeName).get(_commitsKey.toJS), (current) {
          count = current == null ? 0 : (current as JSNumber).toDartInt;
        });
      },
      counts: false,
      onCommitted: () => others = count! - _own,
    );
    return others!;
  }

  /// A commit counts and becomes visible in one transaction, so there is
  /// nothing to wait for.
  @override
  Future<void> settle() async {
    checkNotDisposed();
  }

  // ── Write ──

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkConditionsExclusive(options);
    await _write([_storeName], key, (tx) {
      final store = tx.store(_storeName);
      void put() {
        final record = _buildRecord(
          bytes,
          options.contentType,
          options.metadata,
        );
        store.put(record, key.toJS);
      }

      // An unconditional write is one put and reads nothing.
      if (!options.ifAbsent && options.ifMatch == null) {
        put();
        return;
      }
      tx.read(store.get(key.toJS), (current) {
        _checkCondition(
          key,
          current,
          ifAbsent: options.ifAbsent,
          ifMatch: options.ifMatch,
        );
        put();
      });
      // A put of one record is a chunk of a fill, not a commit of an object:
      // nothing a listing shows changes until the commit that names it.
    }, counts: false);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkConditionsExclusive(options);
    // Single-record backend — collect then write. The chunking layer
    // above breaks large inputs into many small records BEFORE they
    // reach this method, so the buffered size here is bounded by the
    // chunking layer's chunkSize (default 64 KiB).
    final collected = BytesBuilder(copy: false);
    await for (final chunk in byteStream) {
      collected.add(chunk);
    }
    await write(key, collected.takeBytes(), options);
  }

  // ── Read ──

  @override
  Future<Uint8List> read(String key) => _reading(key, () async {
    final store = await _readStore(key);
    final result = await _readRequest(store.get(key.toJS), key);
    if (result == null) throw ObjectNotFoundError(key);
    return _extractBody(key, result);
  });

  @override
  Stream<List<int>> readStream(String key) async* {
    yield await read(key);
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    final bytes = await read(key);
    final end = (start + length).clamp(0, bytes.length);
    return bytes.sublist(start, end);
  }

  // ── Metadata ──

  @override
  Future<ObjectInfo?> head(String key) => _reading(key, () async {
    final store = await _readStore(key);
    final result = await _readRequest(store.get(key.toJS), key);
    if (result == null) return null;
    return _parseObjectInfo(key, result);
  });

  @override
  Future<bool> exists(String key) => _reading(key, () async {
    final store = await _readStore(key);
    final result = await _readRequest(store.count(key.toJS), key);
    if (result == null) return false;
    return (result as JSNumber).toDartInt > 0;
  });

  // ── Delete ──

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    await _write([_storeName], key, (tx) {
      final store = tx.store(_storeName);
      if (ifMatch == null) {
        store.delete(key.toJS);
        return;
      }
      tx.read(store.get(key.toJS), (current) {
        _checkCondition(key, current, ifAbsent: false, ifMatch: ifMatch);
        store.delete(key.toJS);
      });
    });
  }

  @override
  Future<void> deletePrefix(String prefix) => _write([_storeName], prefix, (
    tx,
  ) {
    final keyRange = web.IDBKeyRange.bound(prefix.toJS, '$prefix\uffff'.toJS);
    tx.store(_storeName).delete(keyRange);
  });

  // ── List ──

  @override
  Future<List<ObjectInfo>> list(String prefix) => _reading(prefix, () async {
    final keyRange = _recordRange(prefix, null);
    final store = await _readStore(prefix);
    final cursorRequest = store.openCursor(keyRange);

    final results = <ObjectInfo>[];
    final completer = Completer<List<ObjectInfo>>();

    StorageError failed(Object? failure) => mapReadFailure(prefix, failure);
    cursorRequest.onsuccess = _guarded(completer, failed, (web.Event event) {
      final cursor = cursorRequest.result;
      if (cursor != null) {
        final valueCursor = cursor as web.IDBCursorWithValue;
        final key = (valueCursor.key! as JSString).toDart;
        final value = valueCursor.value;
        if (value != null) {
          results.add(_parseObjectInfo(key, value));
        }
        valueCursor.continue_();
      } else {
        completer.complete(results);
      }
    }).toJS;
    cursorRequest.onerror = _guarded(completer, failed, (web.Event event) {
      completer.completeError(
        failed(cursorRequest.error ?? 'the cursor failed'),
      );
    }).toJS;

    return completer.future;
  });

  // ── Copy ──

  @override
  Future<void> copy(String sourceKey, String destKey) =>
      _write([_storeName], destKey, (tx) {
        final store = tx.store(_storeName);
        tx.read(store.get(sourceKey.toJS), (source) {
          if (source == null) {
            tx.fail(ObjectNotFoundError(sourceKey));
            return;
          }
          // A new record: it gets an etag of its own.
          final info = _parseObjectInfo(sourceKey, source);
          store.put(
            _buildRecord(
              _extractBody(sourceKey, source),
              info.contentType,
              info.metadata,
              writtenAt: info.lastModified,
            ),
            destKey.toJS,
          );
        });
      });

  // ── Metadata update ──

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    await changeMetadata(
      key,
      (_, _) => (contentType: contentType, metadata: metadata),
      ifMatch: ifMatch,
    );
  }

  // ── The chunk layer's steps ──

  /// The range of the keys that begin with [prefix] and, when [after] is
  /// given, come after it. The browser keeps keys in UTF-16 code-unit order,
  /// the order Dart compares strings in.
  ///
  /// The number of commits ([_commitsKey]) sorts before every record key, so
  /// a range of the empty prefix begins after it: no listing shows it, and a
  /// page of records is never one short. A range of any other prefix begins
  /// after it already.
  web.IDBKeyRange _recordRange(String prefix, String? after) {
    if (prefix.isEmpty && after == null) after = _commitsKey;
    return after == null
        ? web.IDBKeyRange.bound(prefix.toJS, '$prefix\uffff'.toJS)
        : web.IDBKeyRange.bound(after.toJS, '$prefix\uffff'.toJS, true);
  }

  @override
  Future<List<String>> listKeys(String prefix, {String? after, int? limit}) =>
      _reading(prefix, () async {
        if (limit != null) validatePageLimit(limit);
        final range = _recordRange(prefix, after);
        final store = await _readStore(prefix);
        final request = limit == null
            ? store.getAllKeys(range)
            : store.getAllKeys(range, limit);
        final keys = await _readRequest(request, prefix);
        return [
          for (final key in (keys! as JSArray<JSAny?>).toDart)
            (key! as JSString).toDart,
        ];
      });

  /// Records of this store as entries, `r` plus the last key as the cursor.
  /// The keys and the values come from two requests of one transaction over
  /// the same range and count, so they are the same records in the same
  /// order. Every record is an entry here: this layer knows no suffixes.
  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  }) => _reading(prefix, () async {
    validatePageLimit(limit);
    final range = _recordRange(prefix, cursorKey(cursor, 'r', prefix));
    final store = await _readStore(prefix);
    final keysRequest = store.getAllKeys(range, limit);
    final valuesRequest = store.getAll(range, limit);
    final keys = (await _readRequest(keysRequest, prefix))! as JSArray<JSAny?>;
    final values =
        (await _readRequest(valuesRequest, prefix))! as JSArray<JSAny?>;
    final entries = <ObjectEntry>[];
    final dartKeys = keys.toDart;
    final dartValues = values.toDart;
    for (var i = 0; i < dartKeys.length; i++) {
      final key = (dartKeys[i]! as JSString).toDart;
      final info = _parseObjectInfo(key, dartValues[i]!);
      entries.add(
        ObjectEntry(
          key: key,
          storedBytes: info.size,
          lastModified: info.lastModified,
        ),
      );
    }
    return ListPage(
      entries: entries,
      cursor: dartKeys.length < limit
          ? null
          : 'r${(dartKeys.last! as JSString).toDart}',
    );
  });

  @override
  Future<void> applyAtomically({
    required Map<String, ({Uint8List bytes, WriteOptions options})> puts,
    required List<String> deletes,
    List<String> absent = const [],
    String? noManifestUnder,
    String? unlessExists,
    Map<String, DateTime> writtenAt = const {},
    Map<String, String?> unchanged = const {},
    List<String> present = const [],
  }) async {
    for (final key in writtenAt.keys) {
      if (!puts.containsKey(key)) {
        throw ArgumentError.value(
          key,
          'writtenAt',
          'a time can only be given to a record among the puts',
        );
      }
    }
    final errorKey = puts.keys.firstOrNull ?? deletes.firstOrNull ?? '';
    final checked = absent.isNotEmpty || noManifestUnder != null;
    // The step of the record the lifecycle runner keeps is not a change of an
    // object: every record it puts or deletes belongs to a state key.
    final records = [...puts.keys, ...deletes];
    final isStateStep =
        records.isNotEmpty &&
        records.every((record) {
          final owner = ChunkedBackend.recordOwner(record);
          return owner != null && isStateKey(owner);
        });
    return _write([_storeName], errorKey, (tx) {
      void place() {
        final store = tx.store(_storeName);
        for (final entry in puts.entries) {
          final record = _buildRecord(
            entry.value.bytes,
            entry.value.options.contentType,
            entry.value.options.metadata,
            writtenAt: writtenAt[entry.key],
          );
          store.put(record, entry.key.toJS);
        }
        for (final key in deletes) {
          store.delete(key.toJS);
        }
      }

      void checkKeyRule() {
        if (checked) {
          _requireFreeKey(
            tx,
            errorKey,
            absent,
            noManifestUnder,
            unlessExists,
            place,
          );
        } else {
          place();
        }
      }

      final files = tx.store(_storeName);

      // One request for every name: the keys from the smallest to the largest
      // name, in the store's own order, and each name must be among them.
      void checkPresent() {
        if (present.isEmpty) {
          checkKeyRule();
          return;
        }
        final sorted = [...present]..sort();
        final range = web.IDBKeyRange.bound(
          sorted.first.toJS,
          sorted.last.toJS,
        );
        tx.read(files.getAllKeys(range), (keys) {
          final have = {
            for (final recordKey in (keys! as JSArray<JSAny?>).toDart)
              (recordKey! as JSString).toDart,
          };
          for (final name in sorted) {
            if (!have.contains(name)) {
              tx.fail(ObjectNotFoundError(name));
              return;
            }
          }
          checkKeyRule();
        });
      }

      if (unchanged.isEmpty) {
        checkPresent();
        return;
      }
      // The etags come first: a step that lost a race reports that, and
      // never a conflict decided from a view that is stale. The answers come
      // in the order the requests were placed, so the first record named
      // that differs is the one reported.
      var pending = unchanged.length;
      for (final MapEntry(:key, value: expected) in unchanged.entries) {
        tx.read(files.get(key.toJS), (current) {
          final actual = current == null ? null : _recordEtag(key, current);
          if (actual != expected) {
            tx.fail(
              PreconditionFailedError(key, expected: expected, actual: actual),
            );
            return;
          }
          pending--;
          if (pending == 0 && !tx.failed) checkPresent();
        });
      }
    }, counts: !isStateStep);
  }

  /// Places, inside [tx], the requests that check the key rule for the object
  /// named by the error key [key]: none of the objects named by the manifest
  /// records [absent] may exist, and no manifest record may begin with
  /// [noManifestUnder]. A violation aborts the transaction with a
  /// [KeyConflictError], so nothing the transaction wrote becomes visible.
  /// The requests are placed nearest ancestor first, and their results are
  /// delivered in that order, so the first violation is the nearest.
  ///
  /// A violation is waived when [unlessExists], the manifest record of the
  /// object the write is for, exists: replacing an object creates no
  /// conflict. That lookup is placed only when a violation is found.
  ///
  /// [whenFree] places what the transaction writes. It runs after every check
  /// and every waiver lookup has answered and none failed, so the lookup of
  /// [unlessExists] sees the store as it was before this transaction, and
  /// nothing is written before the checks pass. With no violation the checks
  /// are one round of requests, answered together.
  void _requireFreeKey(
    _WriteTx tx,
    String key,
    List<String> absent,
    String? noManifestUnder,
    String? unlessExists,
    void Function() whenFree,
  ) {
    const suffix = ChunkedBackend.manifestSuffix;
    String objectOf(String record) => record.endsWith(suffix)
        ? record.substring(0, record.length - suffix.length)
        : record;
    bool found(JSAny? count) => (count! as JSNumber).toDartInt > 0;
    final files = tx.store(_storeName);

    // Every request goes through [ask], which counts it until its answer has
    // been handled, so the last answer places the writes.
    var pending = 0;
    void answered() {
      pending--;
      if (pending == 0 && !tx.failed) whenFree();
    }

    void ask(web.IDBRequest request, void Function(JSAny? value) then) {
      pending++;
      tx.read(request, (value) {
        then(value);
        answered();
      });
    }

    void conflict(String object) {
      final own = unlessExists;
      if (own == null) {
        tx.fail(KeyConflictError(key, conflictsWith: object));
        return;
      }
      ask(files.count(own.toJS), (count) {
        if (!found(count)) {
          tx.fail(KeyConflictError(key, conflictsWith: object));
        }
      });
    }

    for (final record in absent) {
      final object = objectOf(record);
      ask(files.count(record.toJS), (count) {
        if (found(count)) conflict(object);
      });
    }
    final prefix = noManifestUnder;
    if (prefix != null) {
      final range = web.IDBKeyRange.bound(prefix.toJS, '$prefix\uffff'.toJS);
      // A key cursor holds one key at a time, and stops at the first manifest
      // record: chunk records and leftovers of a write that died have none
      // and are not objects. The request answers once per key, so it counts
      // as pending until the walk ends.
      pending++;
      tx.read(files.openKeyCursor(range), (cursor) {
        if (cursor == null) {
          answered();
          return;
        }
        final recordKey = ((cursor as web.IDBCursor).key! as JSString).toDart;
        if (recordKey.endsWith(suffix)) {
          conflict(objectOf(recordKey));
          answered();
          return;
        }
        cursor.continue_();
      });
    }
    if (pending == 0) whenFree();
  }

  @override
  Future<void> changeMetadata(
    String key,
    ({String? contentType, Map<String, String> metadata}) Function(
      String? contentType,
      Map<String, String> metadata,
    )
    change, {
    String? ifMatch,
  }) => _write([_storeName], key, (tx) {
    final store = tx.store(_storeName);
    tx.read(store.get(key.toJS), (current) {
      if (ifMatch != null) {
        _checkCondition(key, current, ifAbsent: false, ifMatch: ifMatch);
      }
      if (current == null) {
        tx.fail(ObjectNotFoundError(key));
        return;
      }
      final info = _parseObjectInfo(key, current);
      final changed = change(info.contentType, info.metadata);
      store.put(
        _buildRecord(
          _extractBody(key, current),
          changed.contentType,
          changed.metadata,
          writtenAt: info.lastModified,
        ),
        key.toJS,
      );
    });
  });

  // ── Volume registry — the keys this bucket hosts volumes for ──
  //
  // A change of the registry is not a change of an object, so none of its
  // transactions counts as a commit. A record maps a volume key to the name of
  // its database; a tombstone, under a key that begins with a dot, names a
  // database that is to be deleted.

  /// The name of the database of the volume at [key], made by [newName] and
  /// put when the key has none: one transaction reads and puts, so two tabs
  /// asking at once are answered one name.
  Future<String> volumeCreate(String key, String Function() newName) async {
    String? name;
    await _write<void>([_volumesStore], key, (tx) {
      final store = tx.store(_volumesStore);
      tx.read(store.get(key.toJS), (current) {
        if (current != null) {
          name = _parseVolumeRecord(key, current);
          return;
        }
        final fresh = newName();
        name = fresh;
        store.put(_volumeRecord(fresh), key.toJS);
      });
    }, counts: false);
    return name!;
  }

  /// The name of the database of the volume at [key], or null.
  Future<String?> volumeName(String key) => _reading(key, () async {
    final store = await _readStoreNamed(_volumesStore, key);
    final result = await _readRequest(store.get(key.toJS), key);
    return result == null ? null : _parseVolumeRecord(key, result);
  });

  /// The keys of the volumes that begin with [prefix], in key order.
  Future<List<String>> volumeKeys(String prefix) => _reading(prefix, () async {
    // A volume key begins with a letter or a digit, so a range from `0` on
    // leaves out the tombstones, which begin with a dot.
    final range = web.IDBKeyRange.bound(
      (prefix.isEmpty ? '0' : prefix).toJS,
      '$prefix\uffff'.toJS,
    );
    final store = await _readStoreNamed(_volumesStore, prefix);
    final keys = await _readRequest(store.getAllKeys(range), prefix);
    return [
      for (final key in (keys! as JSArray<JSAny?>).toDart)
        (key! as JSString).toDart,
    ];
  });

  /// Removes the record of the volume at [key] and puts a tombstone for its
  /// database, in one transaction, and answers the database's name, or null
  /// when the key had no volume.
  Future<String?> deleteVolume(String key) async {
    String? name;
    await _write<void>([_volumesStore], key, (tx) {
      final store = tx.store(_volumesStore);
      tx.read(store.get(key.toJS), (current) {
        if (current == null) return;
        final found = _parseVolumeRecord(key, current);
        name = found;
        store.delete(key.toJS);
        store.put(
          _tombstoneRecord(found, _deleteKind),
          '$_tombstonePrefix$found'.toJS,
        );
      });
    }, counts: false);
    return name;
  }

  /// Gives the volume at [key] the key [destKey], in one transaction: the
  /// database is not copied. A key with no volume is a [ObjectNotFoundError],
  /// and a [destKey] that has one a [KeyConflictError], with nothing changed.
  Future<void> moveVolume(String key, String destKey) =>
      _write<void>([_volumesStore], key, (tx) {
        final store = tx.store(_volumesStore);
        tx.read(store.get(key.toJS), (current) {
          if (current == null) {
            tx.fail(ObjectNotFoundError(key));
            return;
          }
          final name = _parseVolumeRecord(key, current);
          tx.read(store.count(destKey.toJS), (taken) {
            if ((taken! as JSNumber).toDartInt > 0) {
              tx.fail(KeyConflictError(destKey, conflictsWith: destKey));
              return;
            }
            store.delete(key.toJS);
            store.put(_volumeRecord(name), destKey.toJS);
          });
        });
      }, counts: false);

  /// Puts the tombstone of the database [name], which a copy for [key] is
  /// about to create. It is a copy's: the sweep leaves it alone for a day.
  Future<void> putTombstone(String name, String key) =>
      _write<void>([_volumesStore], key, (tx) {
        tx
            .store(_volumesStore)
            .put(
              _tombstoneRecord(name, _copyKind),
              '$_tombstonePrefix$name'.toJS,
            );
      }, counts: false);

  /// Removes the tombstone of the database [name].
  Future<void> removeTombstone(String name) =>
      _write<void>([_volumesStore], name, (tx) {
        tx.store(_volumesStore).delete('$_tombstonePrefix$name'.toJS);
      }, counts: false);

  /// Puts the record of the volume at [key], naming the database [name], and
  /// removes the tombstone of [name], in one transaction: the copy is whole
  /// from here on. The tombstone must still be there: a copy that ran past a
  /// day may have been swept, and its database deleted, so a record naming
  /// that database is a [WriteError] for [key] and none is put. A [key] that
  /// has a volume is a [KeyConflictError], with the tombstone left for the
  /// sweep.
  Future<void> commitVolumeCopy(String key, String name) =>
      _write<void>([_volumesStore], key, (tx) {
        final store = tx.store(_volumesStore);
        tx.read(store.count('$_tombstonePrefix$name'.toJS), (present) {
          if ((present! as JSNumber).toDartInt == 0) {
            tx.fail(
              WriteError(
                key,
                cause:
                    'the copy was removed before it committed: its '
                    'tombstone is gone',
              ),
            );
            return;
          }
          tx.read(store.count(key.toJS), (taken) {
            if ((taken! as JSNumber).toDartInt > 0) {
              tx.fail(KeyConflictError(key, conflictsWith: key));
              return;
            }
            store.put(_volumeRecord(name), key.toJS);
            store.delete('$_tombstonePrefix$name'.toJS);
          });
        });
      }, counts: false);

  /// The tombstones: the name of each database to delete, what left the
  /// tombstone (a delete or a copy) and when.
  Future<List<({String name, bool copy, DateTime putAt})>> tombstones() =>
      _reading('', () async {
        final range = web.IDBKeyRange.bound(
          _tombstonePrefix.toJS,
          '$_tombstonePrefix\uffff'.toJS,
        );
        final store = await _readStoreNamed(_volumesStore, '');
        final keys =
            (await _readRequest(store.getAllKeys(range), ''))!
                as JSArray<JSAny?>;
        final values =
            (await _readRequest(store.getAll(range), ''))! as JSArray<JSAny?>;
        final dartKeys = keys.toDart;
        final dartValues = values.toDart;
        return [
          for (var i = 0; i < dartKeys.length; i++)
            _parseTombstone(
              (dartKeys[i]! as JSString).toDart.substring(
                _tombstonePrefix.length,
              ),
              dartValues[i]!,
            ),
        ];
      });

  /// A tombstone's kind and time; a record without them (a development
  /// build's) is a delete's, which the sweep removes at once.
  ({String name, bool copy, DateTime putAt}) _parseTombstone(
    String name,
    JSAny record,
  ) {
    final entry = record as _VolumeIdbRecord;
    final kind = entry.kind;
    final putAt = entry.putAt;
    return (
      name: name,
      copy: kind.isA<JSString>() && (kind! as JSString).toDart == _copyKind,
      putAt: putAt.isA<JSNumber>()
          ? DateTime.fromMillisecondsSinceEpoch(
              (putAt! as JSNumber).toDartInt,
              isUtc: true,
            )
          : DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    );
  }

  /// What a tombstone's `kind` says of a copy that filled its database, and of
  /// a delete.
  static const String _copyKind = 'copy';
  static const String _deleteKind = 'delete';

  JSObject _volumeRecord(String databaseName) =>
      <String, Object?>{'databaseName': databaseName}.jsify() as JSObject;

  JSObject _tombstoneRecord(String databaseName, String kind) =>
      <String, Object?>{
            'databaseName': databaseName,
            'kind': kind,
            'putAt': DateTime.now().toUtc().millisecondsSinceEpoch,
          }.jsify()
          as JSObject;

  String _parseVolumeRecord(String key, JSAny record) {
    final databaseName = (record as _VolumeIdbRecord).databaseName;
    if (!databaseName.isA<JSString>()) {
      // Here the record IS the truth — there is no body to rebuild it
      // from, so a malformed one is corruption rather than a compat case.
      throw CorruptedObjectError(
        key,
        cause: 'Volume registry record missing databaseName',
      );
    }
    return (databaseName! as JSString).toDart;
  }

  // ── Internal: compound record helpers ──

  /// [bytes] when they are all of their buffer, otherwise a copy that is. The
  /// browser stores a typed-array view together with its whole underlying
  /// buffer, so a record built from a slice (a chunk cut from a larger
  /// object) would hold the whole object. Every record is built here, so no
  /// caller can hand the browser a slice.
  Uint8List _ownBuffer(Uint8List bytes) =>
      bytes.offsetInBytes == 0 &&
          bytes.lengthInBytes == bytes.buffer.lengthInBytes
      ? bytes
      : Uint8List.fromList(bytes);

  static final Random _random = Random.secure();

  /// An etag no record has had: `r` and 96 random bits as 24 lowercase hex
  /// digits. Two instances on one database draw theirs apart, so they never
  /// need to agree on a counter.
  static String _newEtag() {
    final digits = StringBuffer('r');
    for (var i = 0; i < 12; i++) {
      digits.write(_random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return digits.toString();
  }

  /// The etag of [record]: its `rev`, or for a record written without one
  /// (by a release before etags) `t` and its written time in milliseconds.
  static String _recordEtag(String key, JSAny record) {
    final rec = record as _IdbRecord;
    final rev = rec.rev;
    if (rev.isA<JSString>()) return (rev! as JSString).toDart;
    final writtenAt = rec.writtenAt;
    if (writtenAt.isA<JSNumber>()) {
      return 't${(writtenAt! as JSNumber).toDartInt}';
    }
    throw CorruptedObjectError(
      key,
      cause: 'IndexedDB record missing writtenAt — wipe and rewrite.',
    );
  }

  /// Throws [PreconditionFailedError] unless [current], the record at [key]
  /// (null when there is none), meets the condition: no record for
  /// [ifAbsent], the etag [ifMatch] for that.
  static void _checkCondition(
    String key,
    JSAny? current, {
    required bool ifAbsent,
    required String? ifMatch,
  }) {
    final actual = current == null ? null : _recordEtag(key, current);
    if (ifAbsent ? actual == null : actual == ifMatch) return;
    throw PreconditionFailedError(key, expected: ifMatch, actual: actual);
  }

  JSObject _buildRecord(
    Uint8List bytes,
    String? contentType,
    Map<String, String> metadata, {
    DateTime? writtenAt,
  }) {
    return <String, Object?>{
          'body': _ownBuffer(bytes).toJS,
          // New on every put and every metadata change: it is the etag.
          'rev': _newEtag().toJS,
          'contentType': contentType?.toJS,
          'metadata': metadata.map((k, v) => MapEntry(k, v.toJS)).jsify(),
          // Cellar-maintained write timestamp. IndexedDB has no native
          // last-modified tracking; we write it on every put so ObjectInfo
          // can return a non-null lastModified on web. Stored as ms-since-epoch.
          // A metadata change passes the existing time on: age is the age of
          // the bytes.
          'writtenAt': (writtenAt ?? DateTime.now())
              .toUtc()
              .millisecondsSinceEpoch
              .toJS,
        }.jsify()
        as JSObject;
  }

  Uint8List _extractBody(String key, JSAny record) {
    final body = (record as _IdbRecord).body;
    // _buildRecord stores the body as a Uint8Array (`Uint8List.toJS`);
    // structured clone hands the same shape back. Accept a bare
    // ArrayBuffer too — records imported from other tooling often carry
    // one, and the bytes are identical either way.
    if (body.isA<JSUint8Array>()) {
      return (body! as JSUint8Array).toDart;
    }
    if (body.isA<JSArrayBuffer>()) {
      return (body! as JSArrayBuffer).toDart.asUint8List();
    }
    throw CorruptedObjectError(key, cause: 'Unexpected record body format');
  }

  ObjectInfo _parseObjectInfo(String key, JSAny record) {
    final bytes = _extractBody(key, record);
    final rec = record as _IdbRecord;

    String? contentType;
    final ct = rec.contentType;
    if (ct.isA<JSString>()) {
      contentType = (ct! as JSString).toDart;
    }

    var metadata = const <String, String>{};
    final meta = rec.metadata;
    if (meta != null) {
      final dartMap = meta.dartify();
      if (dartMap is Map) {
        metadata = dartMap.cast<String, String>();
      }
    }

    DateTime? lastModified;
    final wa = rec.writtenAt;
    if (wa.isA<JSNumber>()) {
      lastModified = DateTime.fromMillisecondsSinceEpoch(
        (wa! as JSNumber).toDartInt,
        isUtc: true,
      );
    }

    if (lastModified == null) {
      // ObjectInfo.lastModified is non-null by contract. A record without
      // writtenAt was written by code that didn't maintain the field —
      // treat it as corruption, not a legacy compat case.
      throw CorruptedObjectError(
        key,
        cause: 'IndexedDB record missing writtenAt — wipe and rewrite.',
      );
    }

    return ObjectInfo(
      key: key,
      size: bytes.length,
      contentType: contentType,
      metadata: metadata,
      lastModified: lastModified,
      encrypted: false,
      etag: _recordEtag(key, record),
    );
  }
}

/// Runs [body] in one read-write transaction over [stores] of [db] and
/// completes when the transaction has committed, never earlier: a request's
/// `success` does not mean the transaction will commit, and the transaction
/// can still fail after it.
///
/// [body] is synchronous. It places requests, and may place more from the
/// callback of a request it read with [_WriteTx.read]. Nothing in it can be
/// awaited, so the transaction cannot commit early between two requests. A
/// body that returns a [Future] (one written `async`) is aborted and fails
/// with a [StateError]: it has already let the transaction commit.
///
/// Fails with whatever [failed] makes of a failure of the transaction or of
/// [body] for [key] (the mapping of [mapWriteFailure], a [StorageFullError]
/// when the browser refused the write for lack of quota). An error [body]
/// gives to [_WriteTx.fail] fails the write as it is when it is a
/// [StorageError].
Future<T> _commit<T>(
  web.IDBDatabase db,
  List<String> stores,
  String key,
  T Function(_WriteTx tx) body, {
  required Durability durability,
  required WriteError Function(String key, Object? failure) failed,
  void Function()? onCommitted,
}) {
  final web.IDBTransaction tx;
  try {
    tx = db.transaction(
      [for (final store in stores) store.toJS].toJS,
      'readwrite',
      web.IDBTransactionOptions(durability: durability.name),
    );
  } catch (error) {
    return Future<T>.error(failed(key, error));
  }

  final handle = _WriteTx._(tx);
  final completer = Completer<T>();
  T? result;
  StorageError failedWrite(Object? failure) => failed(key, failure);
  tx.oncomplete = _guarded(completer, failedWrite, (web.Event event) {
    onCommitted?.call();
    completer.complete(result as T);
  }).toJS;
  // A failed request bubbles its error here, then aborts the transaction.
  tx.onerror = _guarded(completer, failedWrite, (web.Event event) {
    handle._requestError ??= (event.target as web.IDBRequest?)?.error;
  }).toJS;
  tx.onabort = _guarded(completer, failedWrite, (web.Event event) {
    final typed = handle._failure;
    completer.completeError(
      typed is StorageError || typed is StateError
          ? typed!
          : failed(
              key,
              typed ??
                  tx.error ??
                  handle._requestError ??
                  'the transaction was aborted',
            ),
    );
  }).toJS;
  try {
    result = body(handle);
    if ((result as Object?) is Future) {
      handle.fail(
        StateError(
          'The body of a write transaction must be synchronous: an await '
          'in it lets the transaction commit before its requests are placed.',
        ),
      );
    }
  } catch (error) {
    handle.fail(error);
  }
  return completer.future;
}

/// The transaction a [_commit] body works in.
class _WriteTx {
  _WriteTx._(this._tx);

  final web.IDBTransaction _tx;

  /// The first error handed to [fail], or thrown out of the body.
  Object? _failure;

  /// Whether the write has been given up: the transaction is aborting.
  bool get failed => _failure != null;

  /// The error of the first request that failed.
  web.DOMException? _requestError;

  /// The object store [name], one of the stores the transaction was opened
  /// over.
  web.IDBObjectStore store(String name) => _tx.objectStore(name);

  /// Calls [then] with the result of [request], which belongs to this
  /// transaction, so a write can depend on what it read without a second
  /// transaction. [then] is synchronous like the body, and may place more
  /// requests. An error it throws fails the write.
  void read(web.IDBRequest request, void Function(JSAny? value) then) {
    request.onsuccess = (web.Event event) {
      try {
        then(request.result);
      } catch (error) {
        fail(error);
      }
    }.toJS;
  }

  /// Gives up the write: aborts the transaction, and the write fails with
  /// [error]: a [StorageError] or a [StateError] as it is, anything else
  /// mapped to a [WriteError]. The first error wins.
  void fail(Object error) {
    if (_failure != null) return;
    _failure = error;
    try {
      _tx.abort();
    } on Object {
      // The transaction is already finishing; its own complete or abort
      // event settles the write.
    }
  }
}

/// Typed view of the compound record [_RawIndexedDbBackend] stores.
///
/// External getters compile to direct property access under BOTH dart2js
/// and dart2wasm. Do not read record fields through `dynamic` — dynamic
/// member access on a JS value crashes at runtime under dart2wasm.
@JS()
extension type _IdbRecord._(JSObject _) implements JSObject {
  external JSAny? get body;
  external JSAny? get contentType;
  external JSObject? get metadata;
  external JSAny? get writtenAt;
  external JSAny? get rev;
}

// ══════════════════════════════════════════════════════════════════════════
// The IndexedDB database behind a volume — sizing and copying.
//
// Cellar owns the NAME of a volume's database and its lifecycle. What lives inside is the engine's own schema, so everything
// below is generic: stores, key paths, auto-increment, indexes, records.
// The shapes it must survive are the ones a virtual filesystem builds —
// stores with an in-line key path and a unique index beside out-of-line
// stores keyed by array, holding binary and string values alike.
// ══════════════════════════════════════════════════════════════════════════

// ══════════════════════════════════════════════════════════════════════════
// Write failures — what a failed write is reported as.
// ══════════════════════════════════════════════════════════════════════════

/// The `name` and `message` of a thrown JS value or a request's error.
/// Reads one property each, so it serves a `DOMException`, a JS `Error`
/// and any object that carries them.
@JS()
extension type _NamedJsError._(JSObject _) implements JSObject {
  external JSAny? get name;
  external JSAny? get message;
}

/// The `name` of [error] when it is a JS object with a string `name`.
String? _jsErrorName(Object? error) {
  if (!error.isA<JSObject>()) return null;
  final name = ((error as JSObject) as _NamedJsError).name;
  return name.isA<JSString>() ? (name! as JSString).toDart : null;
}

String? _jsErrorMessage(Object error) {
  final message = ((error as JSObject) as _NamedJsError).message;
  return message.isA<JSString>() ? (message! as JSString).toDart : null;
}

/// Maps the failure of a write to the key [key] to the error the caller
/// sees: [StorageFullError] when the browser refused the write for lack of
/// quota (a JS error whose `name` is `QuotaExceededError`, however it
/// reached us: a `DOMException` from `tx.error`, a request's `error`, or a
/// thrown value), and a [WriteError] carrying what failed for anything else.
@visibleForTesting
WriteError mapWriteFailure(String key, Object? failure) {
  final name = _jsErrorName(failure);
  final cause = name == null
      ? failure
      : '$name: ${_jsErrorMessage(failure!) ?? ''}';
  return name == 'QuotaExceededError'
      ? StorageFullError(key, cause: cause)
      : WriteError(key, cause: cause);
}

/// Maps the failure of a read of the key (or prefix) [key] to the
/// [ReadError] the caller sees, carrying what failed: `name: message` for a
/// JS error, the failure itself otherwise.
@visibleForTesting
ReadError mapReadFailure(String key, Object? failure) {
  final name = _jsErrorName(failure);
  return ReadError(
    key,
    cause: name == null ? failure : '$name: ${_jsErrorMessage(failure!) ?? ''}',
  );
}

/// Runs [body], a read for [key]. What the browser fails with, a thrown JS
/// error included, is a [ReadError]; a [StorageError] the body raised passes
/// through, and so do a [StateError] (a use after dispose) and an
/// [ArgumentError] (a bad page limit or cursor), which are a caller's
/// mistakes, never the store's failure.
Future<T> _reading<T>(String key, Future<T> Function() body) async {
  try {
    return await body();
  } on StorageError {
    rethrow;
  } on StateError {
    rethrow;
  } on ArgumentError {
    rethrow;
  } catch (error, stack) {
    Error.throwWithStackTrace(mapReadFailure(key, error), stack);
  }
}

// ── Callbacks ──
//
// Every handler this file attaches to a request or a transaction is built by
// [_guarded], so a throw inside one settles the call that waits on it. Left
// alone, the throw escapes into the page and the call's future never
// completes. The one exception is [_closeOnVersionChange]'s handler, which
// no call waits on, and the callback of [_WriteTx.read], which fails the
// transaction and so its write.

/// The handler of an event of a request or a transaction, running [body].
///
/// What [body] throws completes [completer], once, with the error: a
/// [StorageError] or a [StateError] as it is, anything else as [failed]
/// makes it. [onFailure] runs first, to undo what the handler left half
/// done (it aborts a transaction the browser would otherwise commit).
void Function(E) _guarded<E>(
  Completer<Object?> completer,
  StorageError Function(Object? failure) failed,
  void Function(E event) body, {
  void Function()? onFailure,
}) => (E event) {
  try {
    body(event);
  } catch (error, stack) {
    try {
      onFailure?.call();
    } catch (_) {
      // Already finishing; the error being reported is the handler's.
    }
    if (completer.isCompleted) return;
    completer.completeError(
      error is StorageError || error is StateError ? error : failed(error),
      stack,
    );
  }
};

/// Typed view of a volume registry record. External getters compile to
/// direct property access under both dart2js and dart2wasm; dynamic
/// member access on a JS value crashes under dart2wasm.
@JS()
extension type _VolumeIdbRecord._(JSObject _) implements JSObject {
  external JSAny? get databaseName;
  external JSAny? get kind;
  external JSAny? get putAt;
}

/// The shape of one object store, enough to recreate it identically.
class _StoreSchema {
  const _StoreSchema({
    required this.name,
    required this.keyPath,
    required this.autoIncrement,
    required this.indexes,
  });

  final String name;

  /// Null for an out-of-line store; a string or an array of strings
  /// otherwise. Carried as-is — cellar never interprets it.
  final JSAny? keyPath;
  final bool autoIncrement;
  final List<_IndexSchema> indexes;

  /// Whether records carry their own key. Decides which `put` overload
  /// the copy uses: an out-of-line store needs the key passed beside the
  /// value, an in-line store refuses it.
  bool get hasInlineKeys => keyPath != null;
}

/// The shape of one index on a store.
class _IndexSchema {
  const _IndexSchema({
    required this.name,
    required this.keyPath,
    required this.unique,
    required this.multiEntry,
  });

  final String name;
  final JSAny keyPath;
  final bool unique;
  final bool multiEntry;
}

/// The shape of a whole database.
class _DatabaseSchema {
  const _DatabaseSchema({required this.version, required this.stores});

  final int version;
  final List<_StoreSchema> stores;
}

/// One record as the copy carries it. [key] is null for an in-line store,
/// where the value carries its own key.
class _StoredRecord {
  const _StoredRecord({required this.key, required this.value});

  final JSAny? key;
  final JSAny? value;
}

/// The IndexedDB factory of the global scope, a window's or a worker's: no
/// `window` is named, so the backend loads in a worker.
web.IDBFactory get _indexedDb =>
    globalContext.getProperty<web.IDBFactory>('indexedDB'.toJS);

/// Every IndexedDB database of this origin. Cellar reads it to answer
/// "does this volume's database exist yet" WITHOUT opening it, since
/// opening a name that does not exist creates it.
///
/// [key] is the object the question is for, named in the [ReadError] of a
/// failure ('' when no key is).
Future<List<String>> _databaseNames(String key) => _reading(key, () async {
  final infos = await _indexedDb.databases().toDart;
  return [for (final info in infos.toDart) info.name];
});

Future<bool> _databaseExists(String name, String key) async =>
    (await _databaseNames(key)).contains(name);

/// Closes [db] when another connection needs to upgrade it, so a newer
/// build in another tab is never blocked by this one. Every operation
/// reopens lazily, so a closed connection costs nothing.
void _closeOnVersionChange(web.IDBDatabase db, {void Function()? onClosed}) {
  db.onversionchange = (web.Event event) {
    db.close();
    onClosed?.call();
  }.toJS;
}

/// Opens [name] at its current version, without triggering an upgrade. A
/// failure is a read failure for [key], the volume it belongs to.
Future<web.IDBDatabase> _openDatabaseAtCurrentVersion(String name, String key) {
  final completer = Completer<web.IDBDatabase>();
  final web.IDBOpenDBRequest request;
  try {
    request = _indexedDb.open(name);
  } catch (error) {
    return Future<web.IDBDatabase>.error(mapReadFailure(key, error));
  }
  StorageError failed(Object? failure) => mapReadFailure(key, failure);
  request.onsuccess = _guarded(completer, failed, (web.Event event) {
    final db = request.result as web.IDBDatabase;
    _closeOnVersionChange(db);
    completer.complete(db);
  }).toJS;
  request.onerror = _guarded(completer, failed, (web.Event event) {
    completer.completeError(
      failed(request.error ?? 'Failed to open IndexedDB'),
    );
  }).toJS;
  return completer.future;
}

/// The bytes a volume holds, summed over every record of every object store
/// of its database. Zero when the engine has not created the database yet.
///
/// This is a byte count, not the engine's own notion of file size: a
/// virtual filesystem keeps a file's contents in one store and its
/// bookkeeping in another, and both are counted. A record counts as its
/// `byteLength`
/// when it is an ArrayBuffer or a view of one, as its UTF-16 code units
/// times two when it is a string, and as zero otherwise — deterministic
/// and documented, never a guess dressed as precision.
///
/// [key] is the volume, named in the [ReadError] of a failure.
Future<int> _volumeDbSize(String name, String key) async {
  if (!await _databaseExists(name, key)) return 0;
  final db = await _openDatabaseAtCurrentVersion(name, key);
  try {
    return await _reading(key, () async {
      var total = 0;
      for (final store in _storeNames(db)) {
        total += await _sumStoreBytes(db, store, key);
      }
      return total;
    });
  } finally {
    db.close();
  }
}

/// Copies the whole database [source] into the new database [dest], which
/// must not exist. Nothing happens when [source] does not exist yet: a key
/// made but never opened has no database, and the destination gets one when
/// its own engine first opens it.
///
/// [sourceKey] is the volume the copy reads, named in the [ReadError] of a
/// failed read; [destKey] is the volume it writes, named in the errors of a
/// failed write; [durability] is the level of the destination's write
/// transactions. A copy of a database an engine is writing is not
/// consistent.
///
/// Memory is one object store's records at a time — a database of N bytes
/// costs about N bytes of JS heap while its largest store is in flight.
Future<void> _copyVolumeDb(
  String source,
  String sourceKey,
  String dest,
  String destKey,
  Durability durability,
) async {
  if (!await _databaseExists(source, sourceKey)) return;

  final from = await _openDatabaseAtCurrentVersion(source, sourceKey);
  final _DatabaseSchema schema;
  final records = <String, List<_StoredRecord>>{};
  try {
    schema = await _reading(sourceKey, () async {
      final read = _readSchema(from);
      for (final store in read.stores) {
        records[store.name] = await _readAllRecords(
          from,
          store.name,
          sourceKey,
        );
      }
      return read;
    });
  } finally {
    // A connection left open turns the next deleteDatabase on this name
    // into an indefinite wait.
    from.close();
  }

  final to = await _createDatabase(dest, schema, destKey);
  try {
    for (final store in schema.stores) {
      await _writeAllRecords(
        to,
        store,
        records[store.name]!,
        destKey,
        durability,
      );
    }
  } finally {
    to.close();
  }
}

/// Reads the shape of every store in [db]. Synchronous on purpose: it
/// runs inside one transaction, and awaiting anything would let that
/// transaction commit out from under it.
_DatabaseSchema _readSchema(web.IDBDatabase db) {
  final names = _storeNames(db);
  if (names.isEmpty) {
    return _DatabaseSchema(version: db.version, stores: const []);
  }

  final tx = db.transaction(
    names.map((name) => name.toJS).toList().toJS,
    'readonly',
  );
  final stores = <_StoreSchema>[];
  for (final name in names) {
    final store = tx.objectStore(name);
    final indexes = <_IndexSchema>[];
    for (final indexName in _stringList(store.indexNames)) {
      final index = store.index(indexName);
      indexes.add(
        _IndexSchema(
          name: indexName,
          keyPath: index.keyPath!,
          unique: index.unique,
          multiEntry: index.multiEntry,
        ),
      );
    }
    stores.add(
      _StoreSchema(
        name: name,
        keyPath: store.keyPath,
        autoIncrement: store.autoIncrement,
        indexes: indexes,
      ),
    );
  }
  return _DatabaseSchema(version: db.version, stores: stores);
}

/// Creates the database [name] with [schema], the one behind the database
/// file [key]. A failure is a write failure for [key].
Future<web.IDBDatabase> _createDatabase(
  String name,
  _DatabaseSchema schema,
  String key,
) {
  final completer = Completer<web.IDBDatabase>();
  StorageError failed(Object? failure) => mapWriteFailure(key, failure);
  final web.IDBOpenDBRequest request;
  try {
    request = _indexedDb.open(name, schema.version);
  } catch (error) {
    return Future<web.IDBDatabase>.error(failed(error));
  }
  request.onupgradeneeded = _guarded(
    completer,
    failed,
    (web.IDBVersionChangeEvent event) {
      final db = request.result as web.IDBDatabase;
      for (final store in schema.stores) {
        final created = db.createObjectStore(
          store.name,
          web.IDBObjectStoreParameters(
            keyPath: store.keyPath,
            autoIncrement: store.autoIncrement,
          ),
        );
        for (final index in store.indexes) {
          created.createIndex(
            index.name,
            index.keyPath,
            web.IDBIndexParameters(
              unique: index.unique,
              multiEntry: index.multiEntry,
            ),
          );
        }
      }
    },
    // A store that failed to build leaves a copy that must not commit.
    onFailure: () => request.transaction?.abort(),
  ).toJS;
  request.onsuccess = _guarded(completer, failed, (web.Event event) {
    final db = request.result as web.IDBDatabase;
    _closeOnVersionChange(db);
    completer.complete(db);
  }).toJS;
  request.onerror = _guarded(completer, failed, (web.Event event) {
    completer.completeError(
      failed(request.error ?? 'Failed to create IndexedDB "$name"'),
    );
  }).toJS;
  return completer.future;
}

Future<List<_StoredRecord>> _readAllRecords(
  web.IDBDatabase db,
  String storeName,
  String key,
) {
  final tx = db.transaction(storeName.toJS, 'readonly');
  final request = tx.objectStore(storeName).openCursor();

  final records = <_StoredRecord>[];
  final completer = Completer<List<_StoredRecord>>();
  StorageError failed(Object? failure) => mapReadFailure(key, failure);
  request.onsuccess = _guarded(completer, failed, (web.Event event) {
    final cursor = request.result;
    if (cursor == null) {
      completer.complete(records);
      return;
    }
    final valueCursor = cursor as web.IDBCursorWithValue;
    records.add(_StoredRecord(key: valueCursor.key, value: valueCursor.value));
    valueCursor.continue_();
  }).toJS;
  request.onerror = _guarded(completer, failed, (web.Event event) {
    completer.completeError(failed(request.error ?? 'the cursor failed'));
  }).toJS;
  return completer.future;
}

/// Writes [records] into [store] of [db], the database behind the database
/// file [key], in one transaction, and completes when it has committed.
Future<void> _writeAllRecords(
  web.IDBDatabase db,
  _StoreSchema store,
  List<_StoredRecord> records,
  String key,
  Durability durability,
) {
  if (records.isEmpty) return Future<void>.value();

  return _commit(
    db,
    [store.name],
    key,
    (tx) {
      final objectStore = tx.store(store.name);
      for (final record in records) {
        if (store.hasInlineKeys) {
          objectStore.put(record.value);
        } else {
          objectStore.put(record.value, record.key);
        }
      }
    },
    durability: durability,
    failed: mapWriteFailure,
  );
}

Future<int> _sumStoreBytes(web.IDBDatabase db, String storeName, String key) {
  final tx = db.transaction(storeName.toJS, 'readonly');
  final request = tx.objectStore(storeName).openCursor();

  var total = 0;
  final completer = Completer<int>();
  StorageError failed(Object? failure) => mapReadFailure(key, failure);
  request.onsuccess = _guarded(completer, failed, (web.Event event) {
    final cursor = request.result;
    if (cursor == null) {
      completer.complete(total);
      return;
    }
    final valueCursor = cursor as web.IDBCursorWithValue;
    total += _valueByteLength(valueCursor.value);
    valueCursor.continue_();
  }).toJS;
  request.onerror = _guarded(completer, failed, (web.Event event) {
    completer.completeError(failed(request.error ?? 'the cursor failed'));
  }).toJS;
  return completer.future;
}

int _valueByteLength(JSAny? value) {
  if (value == null) return 0;
  if (value.isA<JSArrayBuffer>()) {
    return (value as JSArrayBuffer).toDart.lengthInBytes;
  }
  if (_isArrayBufferView(value)) return (value as _ArrayBufferView).byteLength;
  if (value.isA<JSString>()) return (value as JSString).toDart.length * 2;
  return 0;
}

List<String> _storeNames(web.IDBDatabase db) =>
    _stringList(db.objectStoreNames);

List<String> _stringList(web.DOMStringList list) => [
  for (var i = 0; i < list.length; i++) list.item(i)!,
];

@JS('ArrayBuffer.isView')
external bool _isArrayBufferView(JSAny value);

/// Any typed-array view over an ArrayBuffer, for its byte length alone.
@JS()
extension type _ArrayBufferView._(JSObject _) implements JSObject {
  external int get byteLength;
}
