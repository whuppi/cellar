import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/browser/browser_persistence.dart';
import 'package:cellar/src/backends/indexed_db/browser/browser_storage.dart';
import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_format.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_ladder.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_ranges.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_record.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_schema.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_door.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_key_locks.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_opening.dart';
import 'package:cellar/src/backends/indexed_db/whole_number.dart';
import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/capabilities/age_stamper.dart';
import 'package:cellar/src/contract/capabilities/leftover_sweeper.dart';
import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/capabilities/other_writers.dart';
import 'package:cellar/src/contract/capabilities/store_clearer.dart';
import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/capabilities/volume_host.dart';
import 'package:cellar/src/contract/dispose_guard.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/key_locks.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/store_access.dart';
import 'package:cellar/src/contract/volume.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/format/specs/indexed_db/format_2_0.dart'
    show indexedDbTombstoneRow2_0, indexedDbVolumeRow2_0;
import 'package:cellar/src/foundation/background_work.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/foundation/rev.dart';
import 'package:cellar/src/rules/key_validation.dart';
import 'package:cellar/src/rules/write_conditions.dart';
import 'package:meta/meta.dart';
import 'package:web/web.dart' as web;

part 'indexed_db_store.dart';

/// Web file storage using IndexedDB.
///
/// Each bucket is one database: an `objects` store holding one small record
/// per object (size, etag, content type, metadata, dates, generation, part
/// count) and a `parts` store holding its body as Blob parts of 4 MiB, keyed
/// by generation. A listing reads `objects` only; a read takes the parts of
/// one generation under a shared Web Lock on that generation's lease, and a
/// write fills a fresh generation part by part under its own exclusive lock
/// and switches the record in its last transaction.
///
/// The `durability` argument is the durability hint every write transaction is opened
/// with. Every window and worker of the origin that opens the same database
/// is coordinated through Web Locks. A page that is not a secure context has
/// no Web Locks: `onNotice` hears, once, that two tabs on the store are not
/// coordinated. A page that cannot keep a materialized stream as a file of
/// the origin private file system makes it a Blob in memory instead:
/// `onNotice` hears that, once, too.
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
/// see [sweep].
class IndexedDbBackend
    with DisposeGuard
    implements
        StorageBackend,
        ObjectMaterializer,
        LeftoverSweeper,
        StoreClearer {
  /// Create a backend over the IndexedDB database [databaseName].
  IndexedDbBackend({
    required String databaseName,
    Durability durability = Durability.relaxed,
    bool checksum = false,
    bool verifyReads = false,
    void Function(String message)? onNotice,
    Clock? clock,
    Duration? heldStoreWait = const Duration(seconds: 10),
  }) : _onNotice = onNotice,
       _raw = _RawIndexedDbBackend(
         databaseName: databaseName,
         durability: durability,
         clock: clock ?? systemClock,
         checksum: checksum,
         verifyReads: verifyReads,
         onNotice: onNotice,
         heldStoreWait: heldStoreWait,
       ) {
    _raw.onFirstOperation = _startOpening;
    if (globalLockManager() == null) {
      try {
        onNotice?.call(
          'Web Locks are not available here (a page that is not a secure '
          'context, or an old browser): other tabs and workers on the '
          'database "$databaseName" are not coordinated with this one.',
        );
      } catch (_) {
        // A notice is told, never a reason to fail the constructor.
      }
    }
  }

  final void Function(String message)? _onNotice;
  final _RawIndexedDbBackend _raw;

  /// The one-time opening step, started at the first operation and not
  /// awaited by it.
  Future<void>? _opening;

  /// The storage removals of deleted volumes the browser finishes on its own.
  final BackgroundWork _released = BackgroundWork();

  Future<void> _trackOpening(Future<void> run) {
    final tracked = run.then<void>((_) {}, onError: (Object _) {});
    _raw.background.add(tracked);
    return tracked;
  }

  void _startOpening() {
    if (_opening != null) return;
    _opening = _trackOpening(_sweepLeftovers());
  }

  /// Starts the open sweep: tombstone retries, handle folders of gone
  /// instances, the older-layout check once, and the parts no record names.
  /// A failure is ignored: the next commit or delete of a key removes what a
  /// sweep would have.
  Future<void> _sweepLeftovers({DateTime? deletionNow}) async {
    await _raw.ensureOlder();
    await _sweepTombstones(deletionNow: deletionNow);
    await _raw.sweepGenerations();
  }

  /// The same sweep as [sweep], on the long run.
  @override
  Future<void> sweep({DateTime? deletionNow}) async {
    checkNotDisposed();
    final opening = _opening;
    if (opening == null) {
      final run = _sweepLeftovers(deletionNow: deletionNow);
      _opening = _trackOpening(run);
      return run;
    }
    await opening;
    await _sweepLeftovers(deletionNow: deletionNow);
  }

  /// Removes every object, volume and the whole reserved store, strangers
  /// included, leaving the database at this build's format mark. A database
  /// whose format is newer than this build is refused with
  /// [IncompatibleStoreError] before anything changes: this build does not know
  /// what a newer major keeps in the reserved store.
  @override
  Future<void> clear() async {
    checkNotDisposed();
    await _raw.ensureOlder();
    final keys = await _raw.volumeKeys('');
    final tombstones = await _raw.tombstones();
    for (final key in keys) {
      try {
        await _volumeDelete(key);
      } on CorruptedMetadataError {
        // A volume of a form this build cannot read stays for the clear below.
      }
    }
    for (final tombstone in tombstones) {
      await _discardAny(tombstone.name, tombstone.form);
    }
    await _raw.clearStore();
  }

  @override
  String get disposeLabel => 'IndexedDbBackend';

  /// The volumes are this backend's own, through its registry.
  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: _IndexedDbVolumes(this),
    mover: _raw,
    storedBytes: _raw,
    conditions: true,
    otherWriters: _raw,
    verifier: _raw,
    materializer: this,
    persistence: _persistence,
    leftovers: this,
    ageStamps: _raw,
    clearer: this,
    keyLocks: _keyLocksOffer(),
    storeAccess: _storeAccess,
  );

  late final StoreAccessReporter _storeAccess = _IndexedDbStoreAccess(_raw);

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

  @override
  Future<void> dispose() async {
    markDisposed();
    await _inHandleTurn(() async {
      if (_liveHandles != 0) return;
      final letGo = _letGoHandleLock;
      _letGoHandleLock = null;
      await letGo?.call();
    });
    await _raw.dispose();
  }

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
    validateBackendKey(key);
    return _raw.write(key, bytes, options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) {
    checkNotDisposed();
    validateBackendKey(key);
    return _raw.writeStream(key, byteStream, options);
  }

  @override
  Stream<List<int>> readStream(String key) {
    validateBackendKey(key);
    return _raw.readStream(key);
  }

  @override
  Future<Uint8List> read(String key) {
    checkNotDisposed();
    validateBackendKey(key);
    return _raw.read(key);
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) {
    checkNotDisposed();
    validateBackendKey(key);
    return _raw.readRange(key, start: start, length: length);
  }

  @override
  Future<ObjectInfo?> head(String key) {
    checkNotDisposed();
    validateBackendKey(key);
    return _raw.head(key);
  }

  @override
  Future<bool> exists(String key) {
    checkNotDisposed();
    validateBackendKey(key);
    return _raw.exists(key);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) {
    checkNotDisposed();
    validateBackendKey(key);
    return _raw.delete(key, ifMatch: ifMatch);
  }

  @override
  Future<void> deletePrefix(String prefix) {
    checkNotDisposed();
    validateBackendPrefix(prefix);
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
    validateBackendPrefix(prefix);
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
    validateBackendPrefix(prefix);
    return _raw.walk(prefix, withInfo: withInfo);
  }

  @override
  Future<void> copy(String sourceKey, String destKey) {
    checkNotDisposed();
    validateBackendKey(sourceKey);
    validateBackendKey(destKey);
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
    validateBackendKey(key);
    return _raw.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    );
  }

  // ══════════════════════════════════════════════════════════════════════
  // VOLUMES — a whole IndexedDB database per key
  // ══════════════════════════════════════════════════════════════════════

  ({Future<void> settled, Future<void> removed}) _discard(String name) {
    final settled = Completer<void>();
    final removed = Completer<void>();
    _released.add(removed.future);
    void settle() {
      if (!settled.isCompleted) settled.complete();
    }

    void finishRemoved() {
      if (!removed.isCompleted) removed.complete();
    }

    void send() {
      final web.IDBOpenDBRequest request;
      try {
        request = _indexedDb.deleteDatabase(name);
      } catch (_) {
        settle();
        finishRemoved();
        return;
      }
      request.onblocked = (web.Event event) {
        settle();
      }.toJS;
      request.onerror = (web.Event event) {
        settle();
        finishRemoved();
      }.toJS;
      request.onsuccess = (web.Event event) {
        unawaited(
          _forget(name).whenComplete(() {
            settle();
            finishRemoved();
          }),
        );
      }.toJS;
    }

    // At once, or after the page's closed connections of this name are gone,
    // as an open does.
    if (hasClosedConnections(name)) {
      unawaited(awaitClosedConnections(name).then((_) => send()));
    } else {
      send();
    }
    return (settled: settled.future, removed: removed.future);
  }

  Future<void> _forget(String name) async {
    try {
      await _raw.removeTombstone(name);
    } catch (_) {
      // Retried by the next sweep.
    }
  }

  Future<void> _sweepTombstones({DateTime? deletionNow}) async {
    checkNotDisposed();
    for (final tombstone in await _raw.tombstones()) {
      if (tombstone.copy) {
        await _sweepCopy(
          tombstone.name,
          tombstone.putAt,
          tombstone.form,
          deletionNow: deletionNow,
        );
      } else {
        await _discardAny(tombstone.name, tombstone.form);
      }
    }
    await _sweepHandles();
  }

  Future<void> _sweepCopy(
    String name,
    DateTime putAt,
    VolumeForm form, {
    DateTime? deletionNow,
  }) async {
    final locks = globalLockManager();
    if (locks == null) {
      if (deletionNow == null) return;
      if (putAt.toUtc().isBefore(
        deletionNow.toUtc().subtract(_copyLeftoverAge),
      )) {
        await _discardAny(name, form);
      }
      return;
    }
    final release = await holdLock(
      locks,
      copyLockName(_raw.databaseName, name),
      ifAvailable: true,
    );
    if (release == null) return;
    try {
      if (await _raw.hasTombstone(name)) await _discardAny(name, form);
    } finally {
      await release();
    }
  }

  static const Duration _copyLeftoverAge = Duration(days: 1);

  String _newVolumeName() =>
      '${_raw.databaseName}__volume__${_newIncarnation()}';

  String _newFolderName() => 'v${_newIncarnation()}';

  static String _folderPath(String database, String name) =>
      '$_volumesFolder/d-${Uri.encodeComponent(database)}/$name';

  static const String _volumesFolder = 'cellar-volumes';

  static Future<web.FileSystemDirectoryHandle?> _folderAt(
    String path, {
    bool create = false,
  }) async {
    final storage = _storageManager();
    if (storage == null) return null;
    var folder = await storage.getDirectory().toDart;
    for (final segment in path.split('/')) {
      try {
        folder = await folder
            .getDirectoryHandle(
              segment,
              web.FileSystemGetDirectoryOptions(create: create),
            )
            .toDart;
      } catch (error, stack) {
        if (create) Error.throwWithStackTrace(error, stack);
        return null;
      }
    }
    return folder;
  }

  static Future<List<({String name, bool folder, JSObject handle})>> _entriesOf(
    web.FileSystemDirectoryHandle folder,
  ) async {
    final entries = <({String name, bool folder, JSObject handle})>[];
    final iterator = folder.callMethod<JSObject>('values'.toJS);
    while (true) {
      final next = await iterator
          .callMethod<JSPromise<JSObject>>('next'.toJS)
          .toDart;
      if (next.getProperty<JSBoolean>('done'.toJS).toDart) break;
      final handle = next.getProperty<JSObject>('value'.toJS);
      entries.add((
        name: handle.getProperty<JSString>('name'.toJS).toDart,
        folder: handle.getProperty<JSString>('kind'.toJS).toDart == 'directory',
        handle: handle,
      ));
    }
    return entries;
  }

  static Future<web.File> _readableFile(JSObject handle, String key) async {
    try {
      return await (handle as web.FileSystemFileHandle).getFile().toDart;
    } catch (_) {
      throw VolumeInUseError([key]);
    }
  }

  static Future<int> _folderBytes(
    web.FileSystemDirectoryHandle folder,
    String key,
  ) async {
    var total = 0;
    for (final entry in await _entriesOf(folder)) {
      if (entry.folder) {
        total += await _folderBytes(
          entry.handle as web.FileSystemDirectoryHandle,
          key,
        );
      } else {
        total += (await _readableFile(entry.handle, key)).size;
      }
    }
    return total;
  }

  static Future<Map<String, String>> _stampsOf(
    web.FileSystemDirectoryHandle folder,
    String key, [
    String prefix = '',
  ]) async {
    final stamps = <String, String>{};
    for (final entry in await _entriesOf(folder)) {
      final path = '$prefix${entry.name}';
      if (entry.folder) {
        stamps.addAll(
          await _stampsOf(
            entry.handle as web.FileSystemDirectoryHandle,
            key,
            '$path/',
          ),
        );
      } else {
        final file = await _readableFile(entry.handle, key);
        stamps[path] = '${file.size}:${file.lastModified}';
      }
    }
    return stamps;
  }

  static Future<void> _copyEntries(
    web.FileSystemDirectoryHandle from,
    web.FileSystemDirectoryHandle to,
    String key,
  ) async {
    for (final entry in await _entriesOf(from)) {
      if (entry.folder) {
        final sub = await to
            .getDirectoryHandle(
              entry.name,
              web.FileSystemGetDirectoryOptions(create: true),
            )
            .toDart;
        await _copyEntries(
          entry.handle as web.FileSystemDirectoryHandle,
          sub,
          key,
        );
      } else {
        final file = await _readableFile(entry.handle, key);
        final written = await to
            .getFileHandle(
              entry.name,
              web.FileSystemGetFileOptions(create: true),
            )
            .toDart;
        final writable = await written.createWritable().toDart;
        try {
          await file
              .stream()
              .pipeTo(writable, web.StreamPipeOptions(preventAbort: true))
              .toDart;
        } catch (error, stack) {
          try {
            await writable.abort().toDart;
          } catch (_) {
            // Nothing more to undo: the copy's folder is removed by its sweep.
          }
          Error.throwWithStackTrace(error, stack);
        }
      }
    }
  }

  Future<void> _copyVolumeFolder(
    String key,
    String sourceName,
    IndexedDbBackend dest,
    String destName,
    String destKey,
  ) async {
    final source = await _folderAt(_folderPath(_raw.databaseName, sourceName));
    if (source == null) {
      throw CorruptedMetadataError(
        key,
        cause: 'the folder of this volume is missing; its record names it',
      );
    }
    final target = await _folderAt(
      _folderPath(dest._raw.databaseName, destName),
      create: true,
    );
    if (target == null) {
      throw CapabilityMissingError(
        key: destKey,
        capability: 'volumes',
        backend: 'IndexedDbBackend',
        needed: 'the origin private file system, which this page does not have',
      );
    }
    final before = await _stampsOf(source, key);
    await _copyEntries(source, target, key);
    await volumeCopyBeforeCommit?.call(destKey);
    final after = await _stampsOf(source, key);
    if (before.length == after.length &&
        before.entries.every((entry) => after[entry.key] == entry.value)) {
      return;
    }
    await dest._discardFolder(destName);
    throw VolumeInUseError([key]);
  }

  Future<void> _removeVolumeFolder(String name) async {
    final parent = await _folderAt(
      '$_volumesFolder/d-${Uri.encodeComponent(_raw.databaseName)}',
    );
    if (parent == null) return;
    await parent
        .removeEntry(name, web.FileSystemRemoveOptions(recursive: true))
        .toDart;
  }

  ({Future<void> settled, Future<void> removed}) _discardFolderEnds(
    String name,
  ) {
    late final Future<void> run;
    run = () async {
      try {
        await _removeVolumeFolder(name);
      } catch (_) {
        return;
      }
      await _forget(name);
    }();
    _released.add(run);
    return (settled: run, removed: run);
  }

  Future<void> _discardFolder(String name) => _discardFolderEnds(name).settled;

  ({Future<void> settled, Future<void> removed}) _discardAnyEnds(
    String name,
    VolumeForm form,
  ) => form == VolumeForm.directory ? _discardFolderEnds(name) : _discard(name);

  Future<void> _discardAny(String name, VolumeForm form) =>
      _discardAnyEnds(name, form).settled;

  Future<Volume> _volumeCreate(String key, VolumeForm? requested) async {
    checkNotDisposed();
    validateKey(key);
    final form = requested ?? VolumeForm.indexedDb;
    if (form == VolumeForm.directory && !(await _forms()).contains(form)) {
      throw CapabilityMissingError(
        key: key,
        capability: 'volumes',
        backend: 'IndexedDbBackend',
        needed: 'the origin private file system, which this page does not have',
      );
    }
    final made = await _raw.volumeCreate(
      key,
      form == VolumeForm.directory ? _newFolderName : _newVolumeName,
      form,
    );
    if (made.form == VolumeForm.directory) {
      final path = _folderPath(_raw.databaseName, made.name);
      await _folderAt(path, create: true);
      return VolumeOpfsDirectory(key: key, path: path);
    }
    return VolumeIndexedDb(key: key, databaseName: made.name);
  }

  Future<Set<VolumeForm>> _forms() async {
    checkNotDisposed();
    final storage = _storageManager();
    var folder = false;
    if (storage != null) {
      try {
        await storage.getDirectory().toDart;
        folder = true;
      } catch (_) {
        folder = false;
      }
    }
    return {VolumeForm.indexedDb, if (folder) VolumeForm.directory};
  }

  Future<List<String>> _volumeKeys(String prefix) async {
    checkNotDisposed();
    validatePrefix(prefix);
    return _raw.volumeKeys(prefix);
  }

  Future<int> _volumeSize(String key) async {
    checkNotDisposed();
    validateKey(key);
    final record = await _raw.volumeName(key);
    if (record == null) return 0;
    if (record.form == VolumeForm.directory) {
      final folder = await _folderAt(
        _folderPath(_raw.databaseName, record.name),
      );
      return folder == null ? 0 : _folderBytes(folder, key);
    }
    return _volumeDbSize(record.name, key);
  }

  Future<void> _volumeDelete(String key) async {
    checkNotDisposed();
    validateKey(key);
    final record = await _raw.deleteVolume(key);
    if (record != null) unawaited(_discardAny(record.name, record.form));
  }

  Future<void> _volumeCopyTo(
    String key,
    IndexedDbBackend dest,
    String destKey,
  ) async {
    checkNotDisposed();
    dest.checkNotDisposed();
    validateKey(key);
    validateKey(destKey);
    final source = await _raw.volumeName(key);
    if (source == null) throw ObjectNotFoundError(key);
    if (await dest._raw.volumeName(destKey) != null) {
      throw KeyConflictError(destKey, conflictsWith: destKey);
    }
    final form = source.form;
    if (form == VolumeForm.directory && !_canCreateWritable()) {
      throw CapabilityMissingError(
        key: key,
        capability: 'volumes',
        backend: 'IndexedDbBackend',
        needed: 'createWritable, which a copy of a folder volume writes with',
      );
    }
    final name = form == VolumeForm.directory
        ? dest._newFolderName()
        : dest._newVolumeName();
    final locks = globalLockManager();
    final release = locks == null
        ? null
        : await holdLock(locks, copyLockName(dest._raw.databaseName, name));
    try {
      await dest._raw.putTombstone(name, destKey, form);
      if (form == VolumeForm.directory) {
        await _copyVolumeFolder(key, source.name, dest, name, destKey);
      } else {
        await _copyVolumeDb(
          source.name,
          key,
          name,
          destKey,
          dest._raw._durability,
        );
        await volumeCopyBeforeCommit?.call(destKey);
      }
      await dest._raw.commitVolumeCopy(
        destKey,
        name,
        form,
        carried: source.carried,
      );
    } finally {
      await release?.call();
    }
  }

  Future<void> _volumeMoveTo(
    String key,
    IndexedDbBackend dest,
    String destKey,
  ) async {
    checkNotDisposed();
    dest.checkNotDisposed();
    validateKey(key);
    validateKey(destKey);
    if (dest._raw.databaseName == _raw.databaseName) {
      await _raw.moveVolume(key, destKey);
      return;
    }
    await _volumeCopyTo(key, dest, destKey);
    await _volumeDelete(key);
  }

  // ══════════════════════════════════════════════════════════════════════
  // MATERIALIZE
  // ══════════════════════════════════════════════════════════════════════

  /// Materialize on IndexedDB — returns a **Blob URL**.
  ///
  /// The handle is the object URL of a composite Blob of the object's stored
  /// part Blobs: no copy of the bytes, and the URL reads at any size. The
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
    checkNotDisposed();
    validateBackendKey(key);
    return _raw.materializeKey(key);
  }

  /// A handle of [stream]: a file of the origin private file system written as
  /// the stream arrives, or a Blob of its parts where no file can be made.
  /// Nothing is stored under [key]. This is the path decrypted handles take.
  @override
  Future<MaterializedUri> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) async {
    checkNotDisposed();
    validateBackendKey(key);
    final folder = await _takeHandleSlot();
    if (folder == null) return _blobOfBytes(key, stream);
    return _fileOfBytes(key, stream, folder);
  }

  Future<MaterializedUri> _blobOfBytes(
    String key,
    Stream<List<int>> bytes,
  ) async {
    final parts = <JSAny>[];
    await for (final chunk in bytes) {
      parts.add(web.Blob([Uint8List.fromList(chunk).toJS].toJS));
    }
    final url = web.URL.createObjectURL(web.Blob(parts.toJS));
    return MaterializedUri(
      uri: Uri.parse(url),
      key: key,
      isSnapshot: true,
      dispose: () async {
        web.URL.revokeObjectURL(url);
      },
    );
  }

  Future<MaterializedUri> _fileOfBytes(
    String key,
    Stream<List<int>> bytes,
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
        await for (final chunk in bytes) {
          await writable.write(Uint8List.fromList(chunk).toJS).toDart;
        }
        await writable.close().toDart;
      } catch (error, stack) {
        try {
          await writable.abort().toDart;
        } catch (_) {
          // The write failed already; the file is removed below.
        }
        Error.throwWithStackTrace(error, stack);
      }
      url = web.URL.createObjectURL(await file.getFile().toDart);
    } catch (error, stack) {
      await _removeHandleFile(folder, name);
      await _giveBackHandleSlot();
      if (error is! StorageError &&
          _jsErrorName(error) == 'QuotaExceededError') {
        Error.throwWithStackTrace(mapWriteFailure(key, error), stack);
      }
      Error.throwWithStackTrace(error, stack);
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

  late final String _handleInstance = _newIncarnation();

  int _nextHandle = 0;

  int _liveHandles = 0;

  Future<void> Function()? _letGoHandleLock;

  bool? _handlesAreFiles;

  /// Forces the fallback of a page that cannot make files, for a test that
  /// sets it before the first handle of an object and restores it after.
  @visibleForTesting
  static bool handlesInBlobs = false;

  Future<void> _handleTurn = Future<void>.value();

  Future<T> _inHandleTurn<T>(Future<T> Function() body) {
    final run = _handleTurn.then((_) => body());
    _handleTurn = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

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
        Future<void> Function()? taken;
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
        } catch (error, stack) {
          await taken?.call();
          if (_handlesAreFiles == null && _pageRefusesFiles(error)) {
            _useBlobHandles();
            return null;
          }
          Error.throwWithStackTrace(error, stack);
        }
      });

  Future<void> _giveBackHandleSlot() => _inHandleTurn(() async {
    _liveHandles--;
    if (_liveHandles == 0) {
      final letGo = _letGoHandleLock;
      _letGoHandleLock = null;
      await letGo?.call();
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
            await letGo();
          }
        } catch (_) {
          // The next sweep takes it.
        }
      }
    } catch (_) {
      // No folder of handles yet, or the browser refused the walk.
    }
  }

  static const String _handlesFolder = 'cellar-handles';

  String get _handleDatabaseFolder =>
      'd-${Uri.encodeComponent(_raw.databaseName)}';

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

  static bool _pageRefusesFiles(Object error) => const {
    'SecurityError',
    'NotSupportedError',
    'TypeError',
  }.contains(_jsErrorName(error));
}

// ══════════════════════════════════════════════════════════════════════════
// The volumes an IndexedDbBackend hosts.
// ══════════════════════════════════════════════════════════════════════════

final class _IndexedDbVolumes implements VolumeHost {
  _IndexedDbVolumes(this._backend);

  final IndexedDbBackend _backend;

  @override
  Future<Volume> create(String key, {VolumeForm? form}) =>
      _backend._volumeCreate(key, form);

  @override
  Future<Set<VolumeForm>> forms() => _backend._forms();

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

String _newIncarnation() => [
  for (var i = 0; i < 8; i++)
    _incarnationRandom.nextInt(256).toRadixString(16).padLeft(2, '0'),
].join();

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
bool indexedDbBackendCanCreateWritable() =>
    IndexedDbBackend._canCreateWritable();

/// Completes when this backend runs no work of its own: the opening sweep,
/// the drain, and the removal of every deleted volume's storage. Only the
/// tests call it, through this library's src path.
@visibleForTesting
Future<void> indexedDbBackendSettled(Object backend) async {
  final b = backend as IndexedDbBackend;
  while (!b._raw.background.isIdle || !b._released.isIdle) {
    await b._raw.background.idle;
    await b._released.idle;
  }
}

final Random _incarnationRandom = Random.secure();

// ══════════════════════════════════════════════════════════════════════════
// Transactions, errors and the volume database copy.
// ══════════════════════════════════════════════════════════════════════════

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
    tx = transactionOn(
      db,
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

class _WriteTx implements OldTx {
  _WriteTx._(this._tx);

  final web.IDBTransaction _tx;

  Object? _failure;

  bool get failed => _failure != null;

  web.DOMException? _requestError;

  /// The name of the database this transaction runs in.
  String get _database => _tx.db.name;

  @override
  web.IDBObjectStore store(String name) => _tx.objectStore(name);

  /// Writes [value] at [key] of [store], after the row's name passes the
  /// IndexedDB spec: the only raw put of a store write.
  @override
  void put(String store, JSAny? value, JSAny key) {
    checkIndexedDbWrite(_database, store, key.dartify(), call: 'put');
    _tx.objectStore(store).put(value, key);
  }

  /// Writes [value] to [store] at the key the value gives through the store's
  /// own key path, after that key's row name passes the spec. The key path must
  /// be one field name: cellar's stores have no key path, so only a copied
  /// database's store can reach this, and any other key path is refused.
  void putInline(String store, JSAny? value) {
    final objectStore = _tx.objectStore(store);
    final path = objectStore.keyPath;
    if (path == null ||
        !path.isA<JSString>() ||
        value == null ||
        !value.isA<JSObject>()) {
      throw FormatSpecViolation('indexed_db names', [
        '$store writes a value whose key path is not one field name: its row name cannot be checked',
      ]);
    }
    final row = (value as JSObject).dartify();
    final key = row is Map ? row[(path as JSString).toDart] : null;
    checkIndexedDbWrite(_database, store, key, call: 'put');
    objectStore.put(value);
  }

  /// Writes a row copied from a store of a volume, whatever the store's key path:
  /// an out-of-line row at [key], an inline row at the key its own key path gives.
  /// In a volume the spec says only what the store is, `databases/<volume>/<store>`,
  /// so the check is at that level and the row is never named; the bucket's own
  /// database keeps the row check.
  void putCopied(String store, JSAny? value, JSAny? key) {
    if (isVolumeDatabase(_database)) {
      checkIndexedDbStore(_database, store, call: 'put');
      final objectStore = _tx.objectStore(store);
      if (key == null) {
        objectStore.put(value);
      } else {
        objectStore.put(value, key);
      }
      return;
    }
    if (key == null) {
      putInline(store, value);
    } else {
      put(store, value, key);
    }
  }

  /// Deletes the row at [key] of [store], after its name passes the spec.
  @override
  void delete(String store, JSAny key) {
    checkIndexedDbWrite(_database, store, key.dartify(), call: 'delete');
    _tx.objectStore(store).delete(key);
  }

  /// Deletes the rows of [store] in [range], under [prefix], after the prefix
  /// passes the spec.
  @override
  void deletePrefix(String store, String prefix, web.IDBKeyRange range) {
    checkIndexedDbPrefix(_database, store, prefix, call: 'deletePrefix');
    _tx.objectStore(store).delete(range);
  }

  /// Deletes every row of [store], after the store passes the spec.
  @override
  void clear(String store) {
    checkIndexedDbStore(_database, store, call: 'clear');
    _tx.objectStore(store).clear();
  }

  /// Deletes the row the cursor [cursor] stands on in [store], after its
  /// primary key's name passes the spec.
  @override
  void deleteAt(String store, web.IDBCursorWithValue cursor) {
    checkIndexedDbWrite(
      _database,
      store,
      cursor.primaryKey?.dartify(),
      call: 'deleteAt',
    );
    cursor.delete();
  }

  /// Deletes the parts of generation [generation] of [key] in [range] of the
  /// parts store. The name checked is the generation's first part, which every
  /// part of the generation shares the form of.
  void deleteGeneration(String key, String generation, web.IDBKeyRange range) {
    checkIndexedDbWrite(_database, indexedDbPartsStore, [
      key,
      generation,
      0,
    ], call: 'deleteGeneration');
    _tx.objectStore(indexedDbPartsStore).delete(range);
  }

  @override
  void read(web.IDBRequest request, void Function(JSAny? value) then) {
    request.onsuccess = (web.Event event) {
      try {
        then(request.result);
      } catch (error) {
        fail(error);
      }
    }.toJS;
  }

  @override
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

Future<T> _readTyped<T>(String key, Future<T> Function() body) async {
  try {
    return await body();
  } on StorageError catch (error, stack) {
    Error.throwWithStackTrace(error, stack);
  } on StateError catch (error, stack) {
    Error.throwWithStackTrace(error, stack);
  } on ArgumentError catch (error, stack) {
    Error.throwWithStackTrace(error, stack);
  } catch (error, stack) {
    Error.throwWithStackTrace(mapReadFailure(key, error), stack);
  }
}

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

@JS()
typedef _VolumeRecord = ({String name, VolumeForm form, Carried carried});

extension type _VolumeIdbRecord._(JSObject _) implements JSObject {
  external JSAny? get databaseName;
  external JSAny? get form;
  external JSAny? get kind;
  external JSAny? get putAt;
}

@JS()
extension type _NamedJsError._(JSObject _) implements JSObject {
  external JSAny? get name;
  external JSAny? get message;
}

String? _jsErrorName(Object? error) {
  if (!error.isA<JSObject>()) return null;
  final name = ((error as JSObject) as _NamedJsError).name;
  return name.isA<JSString>() ? (name! as JSString).toDart : null;
}

String? _jsErrorMessage(Object error) {
  final message = ((error as JSObject) as _NamedJsError).message;
  return message.isA<JSString>() ? (message! as JSString).toDart : null;
}

/// Maps a failed write to [key]: a full store when the browser refused for
/// lack of quota, a [WriteError] otherwise.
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

/// Maps a failed read to [key] as a [ReadError] carrying what failed.
@visibleForTesting
ReadError mapReadFailure(String key, Object? failure) {
  final name = _jsErrorName(failure);
  return ReadError(
    key,
    cause: name == null ? failure : '$name: ${_jsErrorMessage(failure!) ?? ''}',
  );
}

web.IDBFactory get _indexedDb =>
    globalContext.getProperty<web.IDBFactory>('indexedDB'.toJS);

/// Opens the database [name] when it exists, or answers null without creating
/// it. Cellar's volume record is the only truth about whether its volume
/// exists; a fresh open (`oldVersion == 0`) aborts so nothing is made.
Future<web.IDBDatabase?> _openExistingDatabase(String name, String key) async {
  await awaitClosedConnections(name);
  final completer = Completer<web.IDBDatabase?>();
  final web.IDBOpenDBRequest request;
  try {
    request = _indexedDb.open(name);
  } catch (error) {
    return Future<web.IDBDatabase?>.error(
      _RawIndexedDbBackend._openFailure(error),
    );
  }
  var missing = false;
  request.onupgradeneeded = ((web.IDBVersionChangeEvent event) {
    if (event.oldVersion != 0) return;
    missing = true;
    request.transaction?.abort();
  }).toJS;
  request.onsuccess = _guarded(
    completer,
    (f) => StoreOpenError(causeMessage: '$f'),
    (web.Event event) {
      final db = request.result as web.IDBDatabase;
      connectionOpened(name, db, onVersionChange: () {});
      completer.complete(db);
    },
  ).toJS;
  request.onerror = ((web.Event event) {
    if (missing) {
      if (!completer.isCompleted) completer.complete(null);
      return;
    }
    if (!completer.isCompleted) {
      completer.completeError(_RawIndexedDbBackend._openFailure(request.error));
    }
  }).toJS;
  return completer.future;
}

Future<int> _volumeDbSize(String name, String key) async {
  final db = await _openExistingDatabase(name, key);
  if (db == null) return 0;
  try {
    return await _readTyped(key, () async {
      var total = 0;
      for (final store in _storeNames(db)) {
        total += await _sumStoreBytes(db, store, key);
      }
      return total;
    });
  } finally {
    connectionClosed(db);
  }
}

class _StoreSchema {
  const _StoreSchema({
    required this.name,
    required this.keyPath,
    required this.autoIncrement,
    required this.indexes,
  });

  final String name;
  final JSAny? keyPath;
  final bool autoIncrement;
  final List<_IndexSchema> indexes;

  bool get hasInlineKeys => keyPath != null;
}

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

class _DatabaseSchema {
  const _DatabaseSchema({required this.version, required this.stores});

  final int version;
  final List<_StoreSchema> stores;
}

class _StoredRecord {
  const _StoredRecord({required this.key, required this.value});

  final JSAny? key;
  final JSAny? value;
}

Future<void> _copyVolumeDb(
  String source,
  String sourceKey,
  String dest,
  String destKey,
  Durability durability,
) async {
  final from = await _openExistingDatabase(source, sourceKey);
  if (from == null) return;
  final _DatabaseSchema schema;
  final records = <String, List<_StoredRecord>>{};
  try {
    schema = await _readTyped(sourceKey, () async {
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
    connectionClosed(from);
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
    connectionClosed(to);
  }
}

_DatabaseSchema _readSchema(web.IDBDatabase db) {
  final names = _storeNames(db);
  if (names.isEmpty) {
    return _DatabaseSchema(version: db.version, stores: const []);
  }

  final tx = transactionOn(
    db,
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

Future<web.IDBDatabase> _createDatabase(
  String name,
  _DatabaseSchema schema,
  String key,
) async {
  await awaitClosedConnections(name);
  final completer = Completer<web.IDBDatabase>();
  StorageError failed(Object? failure) => mapWriteFailure(key, failure);
  final web.IDBOpenDBRequest request;
  try {
    request = _indexedDb.open(name, schema.version);
  } catch (error) {
    return Future<web.IDBDatabase>.error(failed(error));
  }
  var created = false;
  request.onupgradeneeded = _guarded(completer, failed, (
    web.IDBVersionChangeEvent event,
  ) {
    created = true;
    final db = request.result as web.IDBDatabase;
    for (final store in schema.stores) {
      checkIndexedDbStore(name, store.name, call: 'createObjectStore');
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
  }, onFailure: () => request.transaction?.abort()).toJS;
  request.onsuccess = _guarded(completer, failed, (web.Event event) {
    final db = request.result as web.IDBDatabase;
    // A database that stands at the copy's version already is kept only when
    // it holds the source's stores: nothing is created in it, and no record is
    // written into a database of another shape.
    final names = db.objectStoreNames;
    if (!created &&
        (names.length != schema.stores.length ||
            !schema.stores.every((store) => names.contains(store.name)))) {
      db.close();
      completer.completeError(
        WriteError(
          key,
          cause:
              'the copy destination $name stands at version ${schema.version} '
              'without the stores of the source',
        ),
      );
      return;
    }
    connectionOpened(name, db, onVersionChange: () {});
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
  final tx = transactionOn(db, storeName.toJS, 'readonly');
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
      for (final record in records) {
        tx.putCopied(
          store.name,
          record.value,
          store.hasInlineKeys ? null : record.key!,
        );
      }
    },
    durability: durability,
    failed: mapWriteFailure,
  );
}

Future<int> _sumStoreBytes(web.IDBDatabase db, String storeName, String key) {
  final tx = transactionOn(db, storeName.toJS, 'readonly');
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

@JS()
extension type _ArrayBufferView._(JSObject _) implements JSObject {
  external int get byteLength;
}
