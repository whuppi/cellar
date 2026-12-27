import 'dart:async';
import 'dart:js_interop';

import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/backends/indexed_db/store/generation_leases.dart';
import 'package:cellar/src/backends/indexed_db/store/handles.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_requests.dart';
import 'package:cellar/src/backends/indexed_db/store/indexed_db_store.dart';
import 'package:cellar/src/backends/indexed_db/store/volume_databases.dart';
import 'package:cellar/src/backends/indexed_db/store/volume_opfs.dart';
import 'package:cellar/src/backends/indexed_db/store/volume_registry.dart'
    show VolumeRecord;
import 'package:cellar/src/contract/capabilities/volume_host.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/contract/volume.dart';
import 'package:cellar/src/foundation/background_work.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/rules/key_validation.dart';
import 'package:meta/meta.dart';
import 'package:web/web.dart' as web;

/// The volumes an `IndexedDbBackend` hosts: a host of its own, since the
/// backend's `delete` is an object's.
final class IndexedDbVolumes implements VolumeHost {
  /// The host over [VolumeHostStore].
  IndexedDbVolumes(this._backend);

  final VolumeHostStore _backend;

  @override
  Future<Volume> create(String key, {VolumeForm? form}) =>
      _backend._volumeCreate(key, form);

  @override
  Future<Set<VolumeForm>> forms() => _backend._forms();

  @override
  Future<List<String>> keys(String prefix) => _backend._volumeKeys(prefix);

  @override
  Future<int?> size(String key) => _backend._volumeSize(key);

  @override
  Future<void> delete(String key) => _backend.delete(key);

  @override
  Future<void> copyTo(String key, VolumeHost dest, String destKey) async {
    await _backend._volumeCopyTo(key, _destination(dest), destKey);
  }

  @override
  Future<void> moveTo(String key, VolumeHost dest, String destKey) async {
    await _backend._volumeMoveTo(key, _destination(dest), destKey);
  }

  static VolumeHostStore _destination(VolumeHost dest) {
    if (dest is IndexedDbVolumes) return dest._backend;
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

/// Called by every size of a volume between the read of its record and the read
/// of its database or folder, so a test can delete the volume there. Not
/// exported by the package.
@visibleForTesting
Future<void> Function(String key)? volumeSizeBeforeRead;

/// The volumes of a bucket: a database or a folder per key, its copies, and the
/// removal of what a crash left.
final class VolumeHostStore {
  /// Made once by the backend, after the parts it works with.
  VolumeHostStore({
    required this._handles,
    required this._raw,
    required this.checkNotDisposed,
    required this.onNotice,
  });
  final Handles _handles;
  final IndexedDbStore _raw;

  /// Hears of the storage of a deleted volume that could not be removed.
  final void Function(StorageNotice notice)? onNotice;

  /// Throws a [StateError] once the backend is disposed.
  final void Function() checkNotDisposed;

  /// The storage removals of deleted volumes the browser finishes on its own.
  final BackgroundWork released = BackgroundWork();

  /// How long cellar waits for a removal the browser has not answered. A
  /// request queued behind a blocked one answers only when its holder lets go,
  /// so the wait is bounded; the removal itself still happens then.
  static const Duration removalWait = Duration(seconds: 1);

  /// The removal in flight for each database name: one request per name per
  /// instance, until the browser answers it.
  final Map<String, ({Future<void> settled, Future<void> removed})> _removals =
      {};

  ({Future<void> settled, Future<void> removed}) _discard(String name) {
    final inFlight = _removals[name];
    if (inFlight != null) return inFlight;

    final settled = Completer<void>();
    final removed = Completer<void>();
    // Completes when the handler that takes the tombstone off has run to its
    // end, so a settled backend has no tombstone left to remove. A removal the
    // browser has not answered stays tracked until it answers.
    final handled = Completer<void>();
    released.add(handled.future);
    Timer? bound;
    void settle() {
      if (!settled.isCompleted) settled.complete();
    }

    void finishRemoved() {
      if (!removed.isCompleted) removed.complete();
    }

    void answered() {
      bound?.cancel();
      _removals.remove(name);
    }

    void giveUp() {
      settle();
      finishRemoved();
      if (!handled.isCompleted) handled.complete();
    }

    Future<void> send() async {
      // A disposed backend asks for nothing: the volume stays for the next
      // sweep of the store.
      final leave = _raw.isDisposed ? null : await _raw.mayChangeOrNull('');
      if (leave == null || _raw.isDisposed) {
        answered();
        giveUp();
        return;
      }
      final web.IDBOpenDBRequest request;
      try {
        request = deleteDatabaseOf(leave, name);
      } catch (_) {
        answered();
        giveUp();
        return;
      }
      request.onblocked = (web.Event event) {
        settle();
      }.toJS;
      request.onerror = (web.Event event) {
        answered();
        giveUp();
      }.toJS;
      request.onsuccess = (web.Event event) {
        answered();
        unawaited(
          _forget(name).whenComplete(() {
            settle();
            finishRemoved();
            if (!handled.isCompleted) handled.complete();
          }),
        );
      }.toJS;
    }

    final answer = (settled: settled.future, removed: removed.future);
    _removals[name] = answer;
    bound = Timer(removalWait, () {
      settle();
      finishRemoved();
    });
    // Nobody waits for the request itself, and its call may have answered: an
    // error of the store is told, and the volume stays for the next sweep.
    void failed(Object error, StackTrace _) {
      answered();
      giveUp();
      if (_raw.isDisposed) return;
      tell(
        () => onNotice?.call(
          StorageNotice(
            'The storage of a deleted volume, the database "$name", could not '
            'be removed now: $error. The next open of the store removes it.',
          ),
        ),
      );
    }

    // At once, or after the page's closed connections of this name are gone,
    // as an open does.
    final sent = hasClosedConnections(name)
        ? awaitClosedConnections(name).then((_) => send())
        : send();
    unawaited(sent.then<void>((_) {}, onError: failed));
    return answer;
  }

  Future<void> _forget(String name) async {
    if (_raw.isDisposed) return;
    try {
      await _raw.removeTombstone(name);
    } catch (_) {
      // Retried by the next sweep.
    }
  }

  /// Removes the databases and folders that tombstones name, then the handles
  /// of gone instances. A backend that is disposed meanwhile stops it at its
  /// next step.
  Future<void> sweepTombstones({DateTime? deletionNow}) async {
    checkNotDisposed();
    final removals = <Future<void>>[];
    for (final tombstone in await _raw.tombstones()) {
      if (_raw.isDisposed) break;
      if (tombstone.copy) {
        await _sweepCopy(
          tombstone.name,
          tombstone.putAt,
          tombstone.form,
          deletionNow: deletionNow,
        );
      } else {
        removals.add(discard(tombstone.name, tombstone.form));
      }
    }
    await Future.wait(removals);
    if (_raw.isDisposed) return;
    await _handles.sweep();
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
        await discard(name, form);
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
      if (_raw.isDisposed) return;
      if (await _raw.hasTombstone(name)) await discard(name, form);
    } finally {
      await release();
    }
  }

  static const Duration _copyLeftoverAge = Duration(days: 1);

  String _newVolumeName() =>
      '${_raw.databaseName}__volume__${newIncarnation()}';

  String _newFolderName() => 'v${newIncarnation()}';

  Future<void> _copyVolumeFolder(
    String key,
    String sourceName,
    VolumeHostStore dest,
    String destName,
    String destKey,
  ) async {
    final source = await readTyped(
      key,
      () => VolumeOpfs.at(VolumeOpfs.pathOf(_raw.databaseName, sourceName)),
    );
    if (source == null) {
      throw CorruptedRecordError(
        key,
        cause: 'the folder of this volume is missing; its record names it',
      );
    }
    final target = await writeTyped(
      destKey,
      () => VolumeOpfs.at(
        VolumeOpfs.pathOf(dest._raw.databaseName, destName),
        create: true,
      ),
    );
    if (target == null) {
      throw CapabilityMissingError(
        key: destKey,
        capability: 'volumes',
        backend: 'IndexedDbBackend',
        needed: 'the origin private file system, which this page does not have',
      );
    }
    Future<Map<String, String>> stamps() =>
        readTyped(key, () => VolumeOpfs.stampsOf(source, key));
    final before = await stamps();
    await writeTyped(destKey, () => VolumeOpfs.copy(source, target, key));
    await volumeCopyBeforeCommit?.call(destKey);
    final after = await stamps();
    if (before.length == after.length &&
        before.entries.every((entry) => after[entry.key] == entry.value)) {
      return;
    }
    await dest._discardFolder(destName);
    throw VolumeInUseError([key]);
  }

  /// Removes the folder [name], and answers whether it is gone. A backend that
  /// is disposed meanwhile leaves it to the next sweep.
  Future<bool> _removeVolumeFolder(String name) async {
    if (_raw.isDisposed) return false;
    final parent = await VolumeOpfs.at(
      '${VolumeOpfs.root}/d-${Uri.encodeComponent(_raw.databaseName)}',
    );
    if (parent == null) return true;
    if (_raw.isDisposed) return false;
    await parent
        .removeEntry(name, web.FileSystemRemoveOptions(recursive: true))
        .toDart;
    return true;
  }

  ({Future<void> settled, Future<void> removed}) _discardFolderEnds(
    String name,
  ) {
    late final Future<void> run;
    run = () async {
      try {
        if (!await _removeVolumeFolder(name)) return;
      } catch (_) {
        return;
      }
      await _forget(name);
    }();
    released.add(run);
    // No open handle holds a folder back as an engine holds a database, so a
    // dispose waits for this one.
    _raw.background.add(run);
    return (settled: run, removed: run);
  }

  Future<void> _discardFolder(String name) => _discardFolderEnds(name).settled;

  ({Future<void> settled, Future<void> removed}) _discardAnyEnds(
    String name,
    VolumeForm form,
  ) => form == VolumeForm.directory ? _discardFolderEnds(name) : _discard(name);

  /// Removes the database or folder [name] and then its tombstone.
  Future<void> discard(String name, VolumeForm form) =>
      _discardAnyEnds(name, form).settled;

  Future<Volume> _volumeCreate(String key, VolumeForm? requested) async {
    checkNotDisposed();
    validateNewKey(key);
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
      final path = VolumeOpfs.pathOf(_raw.databaseName, made.name);
      await writeTyped(key, () => VolumeOpfs.at(path, create: true));
      return VolumeOpfsDirectory(key: key, path: path);
    }
    return VolumeIndexedDb(key: key, databaseName: made.name);
  }

  Future<Set<VolumeForm>> _forms() async {
    checkNotDisposed();
    final storage = VolumeOpfs.manager();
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

  /// The record and the bytes are in two databases, or a database and a folder,
  /// so no transaction holds both. The record is read again after the bytes: a
  /// name is never used for a second volume, so the same name there says that the
  /// bytes were this volume's. Another name, or none, is looked up anew.
  Future<int?> _volumeSize(String key) async {
    checkNotDisposed();
    validateKey(key);
    while (true) {
      final record = await _raw.volumeName(key);
      if (record == null) return null;
      await volumeSizeBeforeRead?.call(key);
      Future<bool> stands() async =>
          (await _raw.volumeName(key))?.name == record.name;
      final int bytes;
      try {
        bytes = await _bytesOf(record, key);
      } on StorageError catch (error, stack) {
        if (await stands()) Error.throwWithStackTrace(error, stack);
        continue;
      }
      if (await stands()) return bytes;
    }
  }

  /// The bytes of the volume [record] names; 0 when its database or folder does
  /// not exist, as before an engine has opened it.
  Future<int> _bytesOf(VolumeRecord record, String key) async {
    if (record.form != VolumeForm.directory) {
      return volumeDbSize(record.name, key);
    }
    return readTyped(key, () async {
      final folder = await VolumeOpfs.at(
        VolumeOpfs.pathOf(_raw.databaseName, record.name),
      );
      return folder == null ? 0 : await VolumeOpfs.bytesOf(folder, key);
    });
  }

  /// Deletes the volume at [key]. Its database or folder goes after the answer.
  Future<void> delete(String key) async {
    checkNotDisposed();
    validateKey(key);
    final record = await _raw.deleteVolume(key);
    if (record != null) unawaited(discard(record.name, record.form));
  }

  Future<void> _volumeCopyTo(
    String key,
    VolumeHostStore dest,
    String destKey,
  ) async {
    checkNotDisposed();
    dest.checkNotDisposed();
    validateKey(key);
    validateNewKey(destKey);
    final source = await _raw.volumeName(key);
    if (source == null) throw ObjectNotFoundError(key);
    if (await dest._raw.volumeName(destKey) != null) {
      throw KeyConflictError(destKey, conflictsWith: destKey);
    }
    final form = source.form;
    if (form == VolumeForm.directory && !VolumeOpfs.canWrite()) {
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
        final leave = await dest._raw.mayChange(destKey);
        await copyVolumeDb(
          source.name,
          key,
          name,
          destKey,
          dest._raw.durability,
          leave: leave,
          volumeYes: (volume) => dest._raw.mayChangeOfVolume(volume, destKey),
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
    VolumeHostStore dest,
    String destKey,
  ) async {
    checkNotDisposed();
    dest.checkNotDisposed();
    validateKey(key);
    validateNewKey(destKey);
    if (dest._raw.databaseName == _raw.databaseName) {
      await _raw.moveVolume(key, destKey);
      return;
    }
    await _volumeCopyTo(key, dest, destKey);
    await delete(key);
  }
}
