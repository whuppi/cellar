import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:web/web.dart' as web;

import 'package:cellar/src/backends/indexed_db/web_locks_coordination.dart';
import 'package:cellar/src/decorators/chunked/chunk_coordination.dart';
import 'package:cellar/src/core/chunk_store_backing.dart';
import 'package:cellar/src/core/conditions.dart';
import 'package:cellar/src/decorators/chunked/chunked_backend.dart';
import 'package:cellar/src/core/backend_capabilities.dart';
import 'package:cellar/src/core/dispose_guard.dart';
import 'package:cellar/src/core/database_file.dart';
import 'package:cellar/src/core/database_file_host.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:cellar/src/core/key_validation.dart';
import 'package:cellar/src/core/list_page.dart';
import 'package:cellar/src/core/storage_backend.dart';
import 'package:cellar/src/core/stored_bytes.dart';
import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/core/object_mover.dart';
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
/// ## Database files
///
/// This backend is an [DatabaseFileHost]. A database file is not an object:
/// it is a whole IndexedDB database cellar names for the key, which an
/// engine with an IndexedDB-backed virtual filesystem opens and pages
/// through. Cellar names, lists, copies and deletes that database and
/// never reads what is inside it. The keys live in a registry object
/// store beside the object records, so `exists`, `head`, `list`,
/// `delete`, `deletePrefix` and `copy` see database files as members of
/// the key space. Object reads of a database-file key throw
/// [FileNotFoundError] — on this substrate a database file has no object
/// body to read.
class IndexedDbBackend extends ChunkedBackend implements DatabaseFileHost {
  /// Create a backend over the IndexedDB database [dbName].
  ///
  /// [durability] is the durability hint every write transaction is opened
  /// with: `relaxed` lets the browser acknowledge a commit before it is on
  /// the disk, `strict` waits for the disk. See [Durability].
  ///
  /// Every window and worker of the origin that opens the same [dbName] is
  /// coordinated through Web Locks, so two tabs on one store never remove
  /// the chunks of a write that is filling or a read that is running. A page
  /// that is not a secure context has no Web Locks: [onNotice] hears, once,
  /// that two tabs on the store are not coordinated.
  ///
  /// Chunk records that a tab left when it died mid-write are removed by the
  /// next commit or delete of their key, or by [sweep]. A `Cellar` starts a
  /// [sweep] for each bucket it opens; a caller that uses this class directly
  /// calls it itself.
  IndexedDbBackend({
    required String dbName,
    Durability durability = Durability.relaxed,
    super.chunkSize = ChunkedBackend.defaultChunkSize,
    void Function(String message)? onNotice,
  }) : super(
         backing: _RawIndexedDbBackend(dbName: dbName, durability: durability),
         coordination: _coordinationOf(dbName, onNotice),
       );

  /// The coordination of the database [dbName]: Web Locks when the global
  /// scope has them, else this instance alone, which [onNotice] is told.
  static ChunkCoordination _coordinationOf(
    String dbName,
    void Function(String message)? onNotice,
  ) {
    final locks = globalLockManager();
    if (locks != null) return WebLocksCoordination(dbName, locks);
    try {
      onNotice?.call(
        'Web Locks are not available here (a page that is not a secure '
        'context, or an old browser): other tabs and workers on the '
        'database "$dbName" are not coordinated with this one.',
      );
    } catch (_) {
      // A notice is told, never a reason to fail the constructor.
    }
    return MemoryChunkCoordination();
  }

  @override
  String get disposeLabel => 'IndexedDbBackend';

  /// This backend hosts database files itself, through its registry; the
  /// raw store beneath it is not offered, since the chunk layer above it is
  /// this class.
  @override
  BackendCapabilities get capabilities => _capabilities;

  // The chunk layer's mover: the raw store has a chunk store, so a move
  // copies the chunk records and then commits in one step that keeps the
  // time the object was written.
  late final BackendCapabilities _capabilities = BackendCapabilities(
    databaseFiles: this,
    chunkStore: null,
    move: _IndexedDbMover(this, super.capabilities.move!),
    // The chunk layer's reports of objects, and this class's own of database
    // files, which the engine writes without telling cellar.
    storedBytes: _MergedStoredBytes([
      super.capabilities.storedBytes!,
      _databaseFileReports,
    ]),
    // The chunk layer's: the version of an object is the version of its
    // manifest record, and a database file has none.
    conditions: super.capabilities.conditions,
    // The raw store's: every commit of an object is one of its transactions.
    otherWriters: super.capabilities.otherWriters,
  );

  final StoredBytesReports _databaseFileReports = StoredBytesReports();

  @override
  Future<void> dispose() async {
    // The chunk layer first: a cleanup it has running still needs the
    // backing. Then this class disposes the raw backing it constructed —
    // that closes the IDBDatabase connection, unblocking deleteDatabase and
    // version upgrades from other tabs.
    await super.dispose();
    await backing.dispose();
  }

  // ══════════════════════════════════════════════════════════════════════
  // DATABASE FILES — a whole IndexedDB database per key
  // ══════════════════════════════════════════════════════════════════════
  //
  // These override [ChunkedBackend]'s forwarding: a database file on this
  // substrate is not a record in the backing store, it is a database of
  // its own with a registry entry beside the objects.

  _RawIndexedDbBackend get _raw => backing as _RawIndexedDbBackend;

  /// The database cellar owns for [key]. Deterministic, and derived from
  /// the bucket's own database name, so the same key in two buckets
  /// is two databases.
  String _databaseFileDbName(String key) => '${_raw.dbName}__engine__$key';

  @override
  Future<DatabaseFile> databaseFile(String key) async {
    final databaseName = _databaseFileDbName(key);
    // Registering does not create the database — the engine does that on
    // its first open. Until then the key exists with a size of zero.
    await _raw.registerDatabaseFile(key, databaseName);
    _databaseFileReports.unknown(key);
    return DatabaseFileIndexedDb(key: key, databaseName: databaseName);
  }

  @override
  Future<bool> isDatabaseFile(String key) async =>
      await _raw.databaseFileRecord(key) != null;

  @override
  Future<void> copyDatabaseFile(
    String sourceKey,
    DatabaseFileHost dest,
    String destKey,
  ) async {
    final source = await _raw.databaseFileRecord(sourceKey);
    if (source == null) throw FileNotFoundError(sourceKey);

    // Asking the destination host resolves destKey through whatever
    // decorators wrap it and registers the key there. What comes back
    // must be an IndexedDB database — a copy across substrates is a
    // wiring mistake, not a conversion this can perform.
    final target = await dest.databaseFile(destKey);
    if (target is! DatabaseFileIndexedDb) {
      throw ArgumentError.value(
        dest,
        'dest',
        'an IndexedDB database file can only be copied to a host that '
            'answers an IndexedDB database',
      );
    }
    // A copy onto the database itself would delete it before rewriting it,
    // and a tab that dies between the two loses the file.
    if (target.databaseName == source.databaseName) return;
    await _copyDatabaseFileDb(
      source.databaseName,
      sourceKey,
      target.databaseName,
      destKey,
      _raw._durability,
    );
    if (dest is IndexedDbBackend) dest._databaseFileReports.unknown(destKey);
  }

  // ── The key space — database files are members of it ──

  @override
  Future<bool> exists(String key) async =>
      await super.exists(key) || await isDatabaseFile(key);

  @override
  Future<ObjectInfo?> head(String key) async {
    final object = await super.head(key);
    if (object != null) return object;
    final record = await _raw.databaseFileRecord(key);
    if (record == null) return null;
    return _databaseFileInfo(record);
  }

  @override
  Future<List<ObjectInfo>> list(String prefix) async {
    final results = await super.list(prefix);
    final listed = {for (final info in results) info.key};
    for (final record in await _raw.databaseFilesWithPrefix(prefix)) {
      // A key written as an object AND registered as a database file is
      // caller confusion; list it once, as the object it can be read as.
      if (listed.add(record.key)) results.add(await _databaseFileInfo(record));
    }
    return results;
  }

  // A walk covers two sources, objects first and then the database-file
  // registry, with one cursor: its first character says which source the
  // walk is in. `o<cursor of the chunk layer>` is in the objects. `d<key>` is
  // in the registry and resumes after that registry key; a bare `d` is the
  // start of the registry. A page whose objects end inside it goes on into
  // the registry for the room it has left; when it has none left, its cursor
  // is the bare `d`. A registry key that is also an object is returned with
  // the objects, as [list] returns it, and skipped here.
  static const String _objectsTag = 'o';
  static const String _registryTag = 'd';

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  }) async {
    checkNotDisposed();
    validatePageLimit(limit);
    var entries = <ObjectEntry>[];
    var after = '';
    if (cursor == null || cursor.startsWith(_objectsTag)) {
      final page = await super.listPage(
        prefix,
        cursor: cursor?.substring(_objectsTag.length),
        limit: limit,
      );
      final next = page.cursor;
      if (next != null) {
        return ListPage(entries: page.entries, cursor: '$_objectsTag$next');
      }
      if (page.entries.length >= limit) {
        return ListPage(entries: page.entries, cursor: _registryTag);
      }
      entries = [...page.entries];
    } else if (!cursor.startsWith(_registryTag)) {
      throw ArgumentError.value(
        cursor,
        'cursor',
        'not a cursor this backend made for the prefix "$prefix"',
      );
    } else {
      after = cursor.substring(_registryTag.length);
      if (after.isNotEmpty && !after.startsWith(prefix)) {
        throw ArgumentError.value(
          cursor,
          'cursor',
          'not a cursor this backend made for the prefix "$prefix"',
        );
      }
    }
    final room = limit - entries.length;
    final records = await _raw.databaseFilesPage(
      prefix,
      after: after.isEmpty ? null : after,
      limit: room,
    );
    for (final record in records) {
      if (await super.exists(record.key)) continue;
      entries.add(
        ObjectEntry(
          key: record.key,
          storedBytes: await _databaseFileDbSize(
            record.databaseName,
            record.key,
          ),
          lastModified: record.openedAt,
        ),
      );
    }
    return ListPage(
      entries: entries,
      cursor: records.length < room ? null : '$_registryTag${records.last.key}',
    );
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    await super.delete(key, ifMatch: ifMatch);
    final record = await _raw.databaseFileRecord(key);
    if (record == null) return;
    await _deleteDatabase(record.databaseName, key);
    await _raw.unregisterDatabaseFile(key);
    _databaseFileReports.unknown(key);
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    await super.deletePrefix(prefix);
    for (final record in await _raw.databaseFilesWithPrefix(prefix)) {
      await _deleteDatabase(record.databaseName, record.key);
      await _raw.unregisterDatabaseFile(record.key);
    }
    _databaseFileReports.unknown(prefix);
  }

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    if (await isDatabaseFile(sourceKey)) {
      await copyDatabaseFile(sourceKey, this, destKey);
      return;
    }
    await super.copy(sourceKey, destKey);
  }

  // Object reads (read, readStream, readRange, materialize,
  // updateMetadata) need no override: each starts from the chunk
  // manifest, a database-file key has none, and every one of them already
  // throws FileNotFoundError when the manifest is missing. That IS the
  // documented behavior for a database-file key — do not add overrides that
  // restate it.

  // Sizing opens the engine's database and cursors it: the engine writes
  // without telling cellar, so there is nowhere cheaper to read from.
  // This is why head and list cost a connection per database-file key.
  Future<ObjectInfo> _databaseFileInfo(_DatabaseFileRecord record) async =>
      ObjectInfo(
        key: record.key,
        size: await _databaseFileDbSize(record.databaseName, record.key),
        contentType: null,
        metadata: const {},
        lastModified: record.openedAt,
        encrypted: false,
      );

  // ══════════════════════════════════════════════════════════════════════
  // MATERIALIZE — Blob URL from chunked records
  // ══════════════════════════════════════════════════════════════════════

  /// Materialize on IndexedDB — returns a **Blob URL**.
  ///
  /// Web has no filesystem, so [MaterializedFile.localPath] is an object
  /// URL (e.g. `blob:https://app.example.com/uuid`). Usable with most
  /// browser APIs (`<audio src=...>`, `<img src=...>`, `fetch(url)`,
  /// anchor downloads). NOT usable with native FFI — which doesn't run
  /// on web anyway.
  ///
  /// ## Memory
  ///
  /// Reads each chunk record once (O(chunk size) in JS heap per
  /// iteration) and hands it off to the `Blob` constructor as one of N
  /// parts. The browser keeps blob parts in IndexedDB-backed memory
  /// rather than concatenating them in the JS heap. End-to-end memory
  /// is O(chunk size), regardless of total file size.
  ///
  /// ## Decrypt + exclusive
  ///
  /// [decrypt] is a no-op at this layer — the
  /// `EncryptedBackend` decorator intercepts upstream. If
  /// this code is reached on encrypted bytes, the blob URL exposes the
  /// ciphertext.
  ///
  /// [exclusive] is also a no-op: every call creates a fresh blob URL
  /// pointing at independent buffers, so callers always get an
  /// independent handle. [MaterializedFile.release] revokes the URL.
  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool exclusive = false,
  }) async {
    // A reader of the object, so an overwrite meanwhile leaves the chunks
    // this call is reading in place until the blob is built.
    return readingObject(key, (manifest) async {
      // Read each chunk via the backing's raw record API, building a
      // JSAny[] for the Blob constructor. Per the Blob spec, parts are
      // referenced — not concatenated — until the blob's bytes are
      // actually requested. End-to-end memory stays O(chunkSize). A failure
      // names the object, not the chunk record.
      final parts = <JSAny>[];
      for (var i = 0; i < manifest.chunkCount; i++) {
        final bytes = await readChunk(key, manifest.generation, i);
        parts.add(bytes.toJS);
      }

      // The browser refusing to build the blob or its URL is a failed read.
      final url = await _reading(key, () async {
        final blob = manifest.contentType != null
            ? web.Blob(
                parts.toJS,
                web.BlobPropertyBag(type: manifest.contentType!),
              )
            : web.Blob(parts.toJS);
        return web.URL.createObjectURL(blob);
      });

      return MaterializedFile(
        localPath: url,
        key: key,
        release: () async {
          web.URL.revokeObjectURL(url);
        },
      );
    });
  }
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

/// The reports of every reporter in [_sources], as one.
final class _MergedStoredBytes implements StoredBytesReporter {
  _MergedStoredBytes(this._sources);

  final List<StoredBytesReporter> _sources;

  @override
  void Function() listen(void Function(StoredBytesReport report) onReport) {
    final stops = [for (final source in _sources) source.listen(onReport)];
    return () {
      for (final stop in stops) {
        stop();
      }
    };
  }
}

/// The mover [IndexedDbBackend] offers: the chunk layer's for an object, and a
/// whole-database copy then deletion for a database file, which has no
/// manifest and chunk records for the chunk layer to move.
final class _IndexedDbMover implements ObjectMover {
  _IndexedDbMover(this._backend, this._objects);

  final IndexedDbBackend _backend;
  final ObjectMover _objects;

  @override
  Future<void> move(String sourceKey, String destKey) async {
    if (await _backend.isDatabaseFile(sourceKey)) {
      await _backend.copy(sourceKey, destKey);
      await _backend.delete(sourceKey);
      return;
    }
    return _objects.move(sourceKey, destKey);
  }
}

class _RawIndexedDbBackend
    with DisposeGuard
    implements StorageBackend, ChunkStoreBacking, OtherWriters {
  _RawIndexedDbBackend({required String dbName, required Durability durability})
    : _dbName = dbName,
      _durability = durability;
  final String _dbName;
  final Durability _durability;

  /// The two object stores: objects, and the registry of database files.
  /// Both identifiers track the store names already written to every
  /// user's browser — rename either and the stores go missing.
  static const _storeName = 'files';
  static const _enginesStore = 'engines';

  // The current schema version — the last rung of _upgrade.
  static const _dbVersion = 2;

  /// The bucket's database name — the stem every database file this
  /// bucket owns is named from.
  String get dbName => _dbName;

  web.IDBDatabase? _db;
  bool _swept = false;

  @override
  String get disposeLabel => 'IndexedDbBackend';

  @override
  late final BackendCapabilities capabilities = BackendCapabilities(
    databaseFiles: null,
    chunkStore: this,
    // IndexedDB has no rename.
    move: null,
    storedBytes: null,
    // Every record has a version, and a condition is checked inside the
    // transaction of the change.
    conditions: true,
    otherWriters: this,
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
      request = _indexedDb.open(_dbName, _dbVersion);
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
        failed(request.error ?? 'Failed to open IndexedDB "$_dbName"'),
      );
    }).toJS;

    final db = await completer.future;
    await _sweepOrphanDatabaseFiles();
    return db;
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
    if (oldVersion < 2) db.createObjectStore(_enginesStore);
  }

  /// Deletes database files this bucket names that no registry
  /// record claims — the residue of a crash between registering a key
  /// and writing its record, or of a build that predates the registry.
  /// Runs once per instance, right after the connection opens, in the
  /// spirit of the filesystem backend's tombstone sweep.
  Future<void> _sweepOrphanDatabaseFiles() async {
    if (_swept) return;
    // Set before the first await: the registry read below re-enters
    // _getDb, which must not start a second sweep.
    _swept = true;

    final prefix = '${_dbName}__engine__';
    final orphans = <String, String>{};
    for (final name in await _databaseNames('')) {
      if (!name.startsWith(prefix)) continue;
      final key = name.substring(prefix.length);
      if (await databaseFileRecord(key) == null) orphans[name] = key;
    }
    for (final orphan in orphans.entries) {
      await _deleteDatabase(orphan.key, orphan.value);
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
  /// the transaction has completed, the count is told to [_commitCounted],
  /// and then [onCommitted] runs; both before the returned future completes.
  Future<T> _write<T>(
    List<String> stores,
    String key,
    T Function(_WriteTx tx) body, {
    bool counts = true,
    void Function()? onCommitted,
  }) async {
    final db = await _getDb((failure) => _writeFailed(key, failure));
    int? others;
    final result = await _commit(
      db,
      [...stores, if (counts && !stores.contains(_storeName)) _storeName],
      key,
      (tx) {
        if (counts) {
          final files = tx.store(_storeName);
          tx.read(files.get(_commitsKey.toJS), (current) {
            final count = current == null ? 0 : (current as JSNumber).toDartInt;
            others = count - _own;
            files.put((count + 1).toJS, _commitsKey.toJS);
          });
        }
        return body(tx);
      },
      durability: _durability,
      failed: _writeFailed,
      onCommitted: () {
        if (counts) _commitCounted(others);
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

  /// The key of the number of commits. No object key can be this one: a
  /// segment of a key starts with a letter or a digit.
  static const String _commitsKey = '$reservedFolderName/commits';

  /// The commits of this instance that have completed and were counted.
  int _own = 0;

  /// What [mark] answered, or the last counted commit read, last: the commits
  /// of other instances. Null before this instance has looked.
  int? _othersSeen;

  final OtherWritersListeners _otherWriterListeners = OtherWritersListeners();

  /// A counted commit of this instance completed; [others] is what it read
  /// of the commits of other instances, null when it read nothing.
  void _commitCounted(int? others) {
    _own++;
    if (others == null) return;
    final seen = _othersSeen != null && _othersSeen != others;
    _othersSeen = others;
    if (seen) _otherWriterListeners.seen();
  }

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
      onCommitted: () => others = _othersSeen = count! - _own,
    );
    return others!;
  }

  /// A commit counts and becomes visible in one transaction, so there is
  /// nothing to wait for.
  @override
  Future<void> settle() async {
    checkNotDisposed();
  }

  @override
  void Function() listen(void Function() onSeen) =>
      _otherWriterListeners.add(onSeen);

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
    if (result == null) throw FileNotFoundError(key);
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
            tx.fail(FileNotFoundError(sourceKey));
            return;
          }
          // A new record: it gets a version of its own.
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
  Future<void> updateMetadata(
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
  /// The number of commits ([_commitsKey]) sorts before every key an object
  /// record can have, so a range that would begin at or before it begins after
  /// it: no listing shows it, and a page of records is never one short.
  web.IDBKeyRange _recordRange(String prefix, String? after) {
    if (_commitsKey.startsWith(prefix) &&
        (after == null || after.compareTo(_commitsKey) < 0)) {
      after = _commitsKey;
    }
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
    return _write([_storeName, if (checked) _enginesStore], errorKey, (tx) {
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
            false,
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
              tx.fail(FileNotFoundError(name));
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
      // The versions come first: a step that lost a race reports that, and
      // never a conflict decided from a view that is stale. The answers come
      // in the order the requests were placed, so the first record named
      // that differs is the one reported.
      var pending = unchanged.length;
      for (final MapEntry(:key, value: expected) in unchanged.entries) {
        tx.read(files.get(key.toJS), (current) {
          final actual = current == null ? null : _recordVersion(key, current);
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

  /// Places, inside [tx] (which spans the objects and the registry of database
  /// files), the requests that check the key rule for the object or database
  /// file named by the error key [key]: none of the objects named by the
  /// manifest records [absent] may exist, as an object or as a database
  /// file, and no manifest record or registry key may begin with
  /// [noManifestUnder]. A violation aborts the transaction with a
  /// [KeyConflictError], so nothing the transaction wrote becomes visible.
  /// The requests are placed nearest ancestor first, and their results are
  /// delivered in that order, so the first violation is the nearest.
  ///
  /// A violation is waived when [unlessExists] exists in the store the write
  /// is for: the manifest record of the object in the objects store, or the
  /// key of the database file in the registry, when [inRegistry]. The waiver
  /// is by kind: replacing an object creates no conflict, and neither does
  /// reopening a database file, but a database file at the key does not waive
  /// an object written there, nor an object a database file. That lookup is
  /// placed only when a violation is found.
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
    bool inRegistry,
    void Function() whenFree,
  ) {
    const suffix = ChunkedBackend.manifestSuffix;
    String objectOf(String record) => record.endsWith(suffix)
        ? record.substring(0, record.length - suffix.length)
        : record;
    bool found(JSAny? count) => (count! as JSNumber).toDartInt > 0;
    final files = tx.store(_storeName);
    final engines = tx.store(_enginesStore);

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
      final store = inRegistry ? engines : files;
      ask(store.count(own.toJS), (count) {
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
      ask(engines.count(object.toJS), (count) {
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
      ask(engines.getAllKeys(range, 1), (keys) {
        final first = (keys! as JSArray<JSAny?>).toDart.firstOrNull;
        if (first != null) conflict((first as JSString).toDart);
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
        tx.fail(FileNotFoundError(key));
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

  // ── Materialize — never called on this layer ──

  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool exclusive = false,
  }) {
    // The chunking layer above provides the real materialize. This raw
    // backend is internal and shouldn't be reached directly.
    throw UnsupportedError(
      '_RawIndexedDbBackend.materialize must not be called — go through '
      'IndexedDbBackend, which produces a Blob URL from chunks.',
    );
  }

  // ── Database-file registry — the keys this bucket hosts database files for ──

  Future<void> registerDatabaseFile(String key, String databaseName) =>
      _write([_enginesStore, _storeName], key, (tx) {
        _requireFreeKey(
          tx,
          key,
          [
            for (final ancestor in keyAncestors(key))
              '$ancestor${ChunkedBackend.manifestSuffix}',
          ],
          '$key/',
          key,
          true,
          () {
            final record =
                <String, Object?>{
                      'databaseName': databaseName,
                      // Refreshed on every resolve, and reported as the
                      // engine file's lastModified — IndexedDB tracks no
                      // timestamps of its own, and the engine writes without
                      // telling cellar.
                      'openedAt': DateTime.now().toUtc().millisecondsSinceEpoch,
                    }.jsify()
                    as JSObject;
            tx.store(_enginesStore).put(record, key.toJS);
          },
        );
      });

  Future<void> unregisterDatabaseFile(String key) =>
      _write([_enginesStore], key, (tx) {
        tx.store(_enginesStore).delete(key.toJS);
      });

  Future<_DatabaseFileRecord?> databaseFileRecord(String key) =>
      _reading(key, () async {
        final store = await _readStoreNamed(_enginesStore, key);
        final result = await _readRequest(store.get(key.toJS), key);
        if (result == null) return null;
        return _parseDatabaseFileRecord(key, result);
      });

  Future<List<_DatabaseFileRecord>> databaseFilesWithPrefix(String prefix) =>
      _reading(prefix, () => _databaseFilesWithPrefix(prefix));

  /// At most [limit] registry records whose key begins with [prefix] and
  /// comes after [after], in key order. The keys and the values come from two
  /// requests of one transaction over the same range and count.
  Future<List<_DatabaseFileRecord>> databaseFilesPage(
    String prefix, {
    required String? after,
    required int limit,
  }) => _reading(prefix, () async {
    final range = _recordRange(prefix, after);
    final store = await _readStoreNamed(_enginesStore, prefix);
    final keysRequest = store.getAllKeys(range, limit);
    final valuesRequest = store.getAll(range, limit);
    final keys = (await _readRequest(keysRequest, prefix))! as JSArray<JSAny?>;
    final values =
        (await _readRequest(valuesRequest, prefix))! as JSArray<JSAny?>;
    final dartKeys = keys.toDart;
    final dartValues = values.toDart;
    return [
      for (var i = 0; i < dartKeys.length; i++)
        _parseDatabaseFileRecord(
          (dartKeys[i]! as JSString).toDart,
          dartValues[i]!,
        ),
    ];
  });

  Future<List<_DatabaseFileRecord>> _databaseFilesWithPrefix(
    String prefix,
  ) async {
    final range = web.IDBKeyRange.bound(prefix.toJS, '$prefix\uffff'.toJS);
    final store = await _readStoreNamed(_enginesStore, prefix);
    final cursorRequest = store.openCursor(range);

    final results = <_DatabaseFileRecord>[];
    final completer = Completer<List<_DatabaseFileRecord>>();
    StorageError failed(Object? failure) => mapReadFailure(prefix, failure);
    cursorRequest.onsuccess = _guarded(completer, failed, (web.Event event) {
      final cursor = cursorRequest.result;
      if (cursor == null) {
        completer.complete(results);
        return;
      }
      final valueCursor = cursor as web.IDBCursorWithValue;
      final key = (valueCursor.key! as JSString).toDart;
      final value = valueCursor.value;
      if (value != null) results.add(_parseDatabaseFileRecord(key, value));
      valueCursor.continue_();
    }).toJS;
    cursorRequest.onerror = _guarded(completer, failed, (web.Event event) {
      completer.completeError(
        failed(cursorRequest.error ?? 'the cursor failed'),
      );
    }).toJS;
    return completer.future;
  }

  _DatabaseFileRecord _parseDatabaseFileRecord(String key, JSAny record) {
    final entry = record as _DatabaseFileIdbRecord;
    final databaseName = entry.databaseName;
    final openedAt = entry.openedAt;
    if (!databaseName.isA<JSString>() || !openedAt.isA<JSNumber>()) {
      // Here the record IS the truth — there is no body to rebuild it
      // from, so a malformed one is corruption rather than a compat case.
      throw CorruptedFileError(
        key,
        cause: 'Database-file registry record missing databaseName or openedAt',
      );
    }
    return _DatabaseFileRecord(
      key: key,
      databaseName: (databaseName! as JSString).toDart,
      openedAt: DateTime.fromMillisecondsSinceEpoch(
        (openedAt! as JSNumber).toDartInt,
        isUtc: true,
      ),
    );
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

  /// A version no record has had: `r` and 96 random bits as 24 lowercase hex
  /// digits. Two instances on one database draw theirs apart, so they never
  /// need to agree on a counter.
  static String _newVersion() {
    final digits = StringBuffer('r');
    for (var i = 0; i < 12; i++) {
      digits.write(_random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return digits.toString();
  }

  /// The version of [record]: its `rev`, or for a record written without one
  /// (by a release before versions) `t` and its written time in milliseconds.
  static String _recordVersion(String key, JSAny record) {
    final rec = record as _IdbRecord;
    final rev = rec.rev;
    if (rev.isA<JSString>()) return (rev! as JSString).toDart;
    final writtenAt = rec.writtenAt;
    if (writtenAt.isA<JSNumber>()) {
      return 't${(writtenAt! as JSNumber).toDartInt}';
    }
    throw CorruptedFileError(
      key,
      cause: 'IndexedDB record missing writtenAt — wipe and rewrite.',
    );
  }

  /// Throws [PreconditionFailedError] unless [current], the record at [key]
  /// (null when there is none), meets the condition: no record for
  /// [ifAbsent], the version [ifMatch] for that.
  static void _checkCondition(
    String key,
    JSAny? current, {
    required bool ifAbsent,
    required String? ifMatch,
  }) {
    final actual = current == null ? null : _recordVersion(key, current);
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
          // New on every put and every metadata change: it is the version.
          'rev': _newVersion().toJS,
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
    throw CorruptedFileError(key, cause: 'Unexpected record body format');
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
      throw CorruptedFileError(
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
      version: _recordVersion(key, record),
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
// The IndexedDB database behind a database file — naming, sizing,
// copying, deleting.
//
// Cellar owns the NAME of a database file and its lifecycle in the key
// space. What lives inside is the engine's own schema, so everything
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

/// A key this bucket hosts a database file for.
class _DatabaseFileRecord {
  const _DatabaseFileRecord({
    required this.key,
    required this.databaseName,
    required this.openedAt,
  });

  final String key;
  final String databaseName;
  final DateTime openedAt;
}

/// Typed view of an engine registry record. External getters compile to
/// direct property access under both dart2js and dart2wasm; dynamic
/// member access on a JS value crashes under dart2wasm.
@JS()
extension type _DatabaseFileIdbRecord._(JSObject _) implements JSObject {
  external JSAny? get databaseName;
  external JSAny? get openedAt;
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
/// "does this database file exist yet" WITHOUT opening it, since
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

/// Deletes the database [name], the one behind the database file [key]. A
/// failure is a write failure for [key].
Future<void> _deleteDatabase(String name, String key) {
  final completer = Completer<void>();
  final web.IDBOpenDBRequest request;
  try {
    request = _indexedDb.deleteDatabase(name);
  } catch (error) {
    return Future<void>.error(mapWriteFailure(key, error));
  }
  // A `blocked` event means another connection still holds the database.
  // It is not a refusal: IndexedDB completes the delete once that
  // connection closes, and `success` fires then. Nothing to handle here —
  // close the engine before deleting its file, or this waits for it.
  StorageError failed(Object? failure) => mapWriteFailure(key, failure);
  request.onsuccess = _guarded(completer, failed, (web.Event event) {
    completer.complete();
  }).toJS;
  request.onerror = _guarded(completer, failed, (web.Event event) {
    completer.completeError(
      failed(request.error ?? 'Failed to delete IndexedDB'),
    );
  }).toJS;
  return completer.future;
}

/// Opens [name] at its current version, without triggering an upgrade. A
/// failure is a read failure for [key], the database file it belongs to.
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

/// The bytes a database file holds, summed over every record of every
/// object store. Zero when the engine has not created the database yet.
///
/// This is a byte count, not the engine's own notion of file size: a
/// virtual filesystem keeps a file's contents in one store and its
/// bookkeeping in another, and both are counted. A record counts as its
/// `byteLength`
/// when it is an ArrayBuffer or a view of one, as its UTF-16 code units
/// times two when it is a string, and as zero otherwise — deterministic
/// and documented, never a guess dressed as precision.
///
/// [key] is the database file, named in the [ReadError] of a failure.
Future<int> _databaseFileDbSize(String name, String key) async {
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

/// Copies the whole database [source] onto [dest], replacing whatever
/// [dest] held. Nothing happens when [source] does not exist yet: a key
/// registered but never opened has no database, and the destination gets
/// one when its own engine first opens it.
///
/// [sourceKey] is the database file the copy reads, named in the
/// [ReadError] of a failed read; [destKey] is the database file it writes,
/// named in the errors of a failed write; [durability] is the level of the
/// destination's write transactions.
///
/// Memory is one object store's records at a time — a database of N bytes
/// costs about N bytes of JS heap while its largest store is in flight.
Future<void> _copyDatabaseFileDb(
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

  await _deleteDatabase(dest, destKey);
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
