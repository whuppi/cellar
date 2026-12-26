import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_key_locks.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/helper_isolate.dart';
import 'package:cellar/src/backends/file_system/store/backup_setting.dart';
import 'package:cellar/src/backends/file_system/store/commit_clock.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/failure_mapping.dart';
import 'package:cellar/src/backends/file_system/store/handles.dart';
import 'package:cellar/src/backends/file_system/store/leftover_sweep.dart';
import 'package:cellar/src/backends/file_system/store/name_conflicts.dart';
import 'package:cellar/src/backends/file_system/store/names_upgrade.dart';
import 'package:cellar/src/backends/file_system/store/object_commit.dart';
import 'package:cellar/src/backends/file_system/store/object_deletes.dart';
import 'package:cellar/src/backends/file_system/store/object_listing.dart';
import 'package:cellar/src/backends/file_system/store/object_metadata.dart';
import 'package:cellar/src/backends/file_system/store/object_pairs.dart';
import 'package:cellar/src/backends/file_system/store/object_reads.dart';
import 'package:cellar/src/backends/file_system/store/object_transfers.dart';
import 'package:cellar/src/backends/file_system/store/own_files.dart';
import 'package:cellar/src/backends/file_system/store/owners.dart';
import 'package:cellar/src/backends/file_system/store/store_clear.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_flush.dart';
import 'package:cellar/src/backends/file_system/store/store_opening.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/backends/file_system/store/volume_folders.dart';
import 'package:cellar/src/backends/file_system/store/file_durable_point.dart';
import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
import 'package:cellar/src/contract/capabilities/durable_point.dart';
import 'package:cellar/src/contract/capabilities/age_stamper.dart';
import 'package:cellar/src/contract/capabilities/leftover_sweeper.dart';
import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/capabilities/other_writers.dart';
import 'package:cellar/src/contract/capabilities/storage_persistence.dart';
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
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;
import 'package:meta/meta.dart';

/// Native filesystem [StorageBackend]; every file operation goes through
/// the [FileSystemOs] port, whose implementation for each operating system uses
/// `dart:io` and the system's own calls.
///
/// Keys are `/`-separated paths resolved relative to a base directory:
/// `"device/model/abc/gguf"` → `"{baseDir}/device/model/abc/gguf"`. A name on
/// the disk holds no upper-case letter and no other character that a disk may
/// fold or refuse: the segment `Cat.JPG` is stored as `!cat.!j!p!g`.
///
/// Per-object metadata (content type, custom metadata) lives in sibling
/// `.meta.json` sidecar files next to each object. Sidecars travel with
/// the body on `copy` and `move`; no external database is involved. A `move`
/// renames the body, so it costs no copy of the object's bytes.
///
/// A sidecar names the body it was written with by size, modification time and,
/// when the write kept one (see `checksum`), CRC-32. The sidecar of a replace
/// also keeps the entry of the object it replaced. A replace commits the
/// sidecar first and then renames the body, so after a crash [head] and the
/// listing return the metadata of the bytes that are there: the new object's,
/// or the previous one's, never a mix. A body that matches neither identity
/// (changed or restored from outside) keeps the metadata last written.
///
/// `dart:io` only — this class never compiles on web. The web build
/// gets the throwing stub via the conditional re-export in
/// `file_system_backend.dart` (the plain-named switch is the import point).
///
/// ## Several instances on one folder
///
/// A second instance on the same folder, in another isolate or another
/// process, is coordinated with this one: every change takes the lock file of
/// each key it changes, in the folder `.cellar` at the root, for the length of
/// the commit, and each commit raises the bucket's commit counter. An object's
/// `lastModified` is its body's own modification time, which a commit moves one
/// step later only when it would tie the body it replaces.
/// On a filesystem with no file locks the instances are not coordinated, and
/// `onNotice` hears of it once.
///
/// A write takes its lock once its bytes are in a temp file. So a write of one
/// instance that meets a [deletePrefix] of another over its key may fail with
/// [WriteError], and then nothing of it is stored; write again.
///
/// A condition (`ifAbsent`, `ifMatch`) is checked inside that commit, under
/// the same lock, so it is exact against every isolate and process on the
/// machine: see [ObjectInfo.etag] for what an etag is made of.
///
/// ## Handles
///
/// [materialize] makes a hard link of the object's file, or a copy with
/// `privateCopy: true`, at `.cellar/handles/<instance>/<n>/<name>`: one
/// instance folder per backend object, one folder per handle, and the key's last
/// segment as the name. A segment that the store's name rule changes for more
/// than its letter case (a device name, a dot at its end, more than 245
/// characters) keeps its stored name; of a segment that is stored in pieces,
/// that is the last piece.
/// A delete or a write of the key does not wait for a program that reads the
/// handle, and the handle keeps the bytes it had; `dispose` removes the link.
///
/// Each instance keeps its handles in a folder named by its owner. The [sweep]
/// of another instance removes that folder, with its links, once the owner's
/// lock is free. While a handle is counted, the owner's file stays after
/// [dispose], and the last handle released gives it up. [dispose] does not
/// remove the links.
///
/// On Linux and Android, where links are refused (Android refuses them to
/// apps), the handle is the path of a descriptor the backend keeps open,
/// `/proc/<pid>/fd/<n>`: a snapshot, with no file name of the key and one
/// descriptor per live handle, which `dispose` closes. The path is for this
/// process only.
///
/// A filesystem that makes no links on any other system (FAT, exFAT) gets the
/// object's own path with `isSnapshot` false, a dispose that does nothing, and
/// one `onNotice`: a write of the key changes that file and a delete removes
/// it.
///
/// ## Per-OS behavior
///
/// This class is OS-blind. Everything that differs between operating
/// systems (delete-while-open semantics, rename-over rules, backup
/// exclusion) goes through the [FileSystemOs] seam — common behavior in
/// `DartIoFileSystemOs`, one subclass per OS overriding only its own quirk.
///
/// ## iCloud / Time Machine backup exclusion
///
/// Passing `excludeFromBackup: true` excludes `baseDir` from the platform
/// backup: on iOS and macOS the raw attribute
/// `com.apple.metadata:com_apple_backup_excludeItem`, with the value the
/// system's own property layer writes, read back through
/// `kCFURLIsExcludedFromBackupKey`. The setting is applied at the bucket's
/// opening step, or at its first write when the folder did not exist yet, so a
/// changed setting holds from the next open: `excludeFromBackup: false` takes
/// off the exclusion cellar set, and no other. An exclusion the app or the user
/// set stays, unless the bucket was opened with `true` while it was there:
/// cellar then marks it as its own. When the setting changes, the open or first
/// write makes it hold: `true` excludes the folder, and `false` removes
/// cellar's own exclusion and its mark. When cellar cannot apply the setting,
/// `onNotice` says so and the next open tries again; a backup flag never fails
/// a write. A failed removal leaves the bucket excluded until then, and a
/// failed exclusion leaves it backed up. On Linux, Android and Windows there is
/// no backup exclusion to apply, and `true` tells `onNotice` once.
final class FileSystemBackend
    with DisposeGuard
    implements
        StorageBackend,
        ObjectMaterializer,
        MetadataRewritingMover,
        OtherWriters,
        ObjectVerifier,
        LeftoverSweeper,
        AgeStamper,
        CellarNamesStamper,
        StoreClearer {
  /// Create a backend rooted at `baseDir`.
  ///
  /// `excludeFromBackup` (default `false`) keeps the directory out of OS backup
  /// (iCloud on iOS, Time Machine on macOS). Pass `true` for buckets whose
  /// contents are regenerable (cache, scratch) so they don't waste the user's
  /// backup quota. Changing it holds at the next open or first write: `false`
  /// takes off only an exclusion cellar set, and `true` sets one. Where the
  /// system has no way to exclude a folder, or a change cannot be applied,
  /// `onNotice` says so; the next open retries, and a write still goes on.
  /// `durability` is what a power cut may take back from a write; see
  /// [Durability]. `checksum` stores the CRC-32 of every body with the object.
  /// Without it only an object written with a content type or with metadata
  /// holds a checksum, and a [copy] holds none. `verifyReads` checks a whole
  /// [read] and [readStream] against the checksum kept with the object, when it
  /// has one. [purgeable] says the folder is placed where the system may
  /// reclaim it to free space; [capabilities].persistence answers `bestEffort`
  /// only when the system cleans that place file by file. [onNotice] hears,
  /// once, that the filesystem has no file locks, so instances on it are not
  /// coordinated with each other. A throw of [onNotice] goes once to the zone's
  /// uncaught-error handler and fails nothing.
  FileSystemBackend(
    String baseDir, {
    bool excludeFromBackup = false,
    Durability durability = Durability.relaxed,
    bool checksum = false,
    bool verifyReads = false,
    bool purgeable = false,
    void Function(StorageNotice notice)? onNotice,
  }) : this._seamed(
         baseDir,
         port: currentFileSystemOs(),
         excludeFromBackup: excludeFromBackup,
         durability: durability,
         checksum: checksum,
         verifyReads: verifyReads,
         purgeable: purgeable,
         onNotice: onNotice,
       );

  /// The public constructor with its test seam: the OS, the lock wait, the
  /// temp names and the owner id. [fileSystemBackendWithSeams] is the only
  /// caller that passes them.
  FileSystemBackend._seamed(
    String baseDir, {
    required bool excludeFromBackup,
    required Durability durability,
    required bool checksum,
    required bool verifyReads,
    required this._purgeable,
    required FileSystemOs port,
    String Function()? tempName,
    String? ownerId,
    Duration lockWait = storeLockWait,
    Duration disposeWait = const Duration(seconds: 5),
    void Function(StorageNotice notice)? onNotice,
  }) {
    _disposeWait = disposeWait;
    final context = _context = StoreContext(
      port: port,
      baseDir: port.baseOf(baseDir),
      durability: durability,
      checksum: checksum,
      verifyReads: verifyReads,
      lockWait: lockWait,
      onNotice: onNotice,
      checkNotDisposed: checkNotDisposed,
      checkNotStopped: _checkNotStopped,
      isDisposed: () => isDisposed,
    );
    final failures = _failures = FailureMapping(context: context);
    final paths = _paths = StorePaths(context: context);
    final gate = _gate = CommitGate(context: context, paths: paths);
    final backup = BackupSetting(
      context: context,
      gate: gate,
      excludeFromBackup: excludeFromBackup,
    );
    final names = NamesUpgrade(context: context, gate: gate, paths: paths);
    final flusher = StoreFlush(context: context, paths: paths);
    final owners = _owners = Owners(
      context: context,
      flusher: flusher,
      paths: paths,
      nonce: tempName ?? Owners.countingNonce(),
      id: ownerId ?? Owners.randomName(),
    );
    final pairs = ObjectPairs(context: context, owners: owners, paths: paths);
    final ownFiles = OwnFiles(
      context: context,
      gate: gate,
      pairs: pairs,
      paths: paths,
    );
    final leftovers = _leftovers = LeftoverSweep(
      context: context,
      flusher: flusher,
      gate: gate,
      names: names,
      owners: owners,
      pairs: pairs,
      paths: paths,
      ownFiles: ownFiles,
    );
    final opening = _opening = StoreOpening(
      backup: backup,
      context: context,
      flusher: flusher,
      gate: gate,
      leftovers: leftovers,
      names: names,
      owners: owners,
      paths: paths,
      failures: failures,
    );
    final clock = _clock = CommitClock(
      context: context,
      gate: gate,
      opening: opening,
      paths: paths,
    );
    _handles = Handles(
      context: context,
      failures: failures,
      gate: gate,
      opening: opening,
      owners: owners,
      pairs: pairs,
      paths: paths,
      ownFiles: ownFiles,
    );
    final listing = _listing = ObjectListing(
      context: context,
      failures: failures,
      gate: gate,
      opening: opening,
      pairs: pairs,
      paths: paths,
      ownFiles: ownFiles,
    );
    final commits = _commits = ObjectCommit(
      backup: backup,
      clock: clock,
      conflicts: NameConflicts(
        context: context,
        leftovers: leftovers,
        listing: listing,
        ownFiles: ownFiles,
        paths: paths,
      ),
      context: context,
      flusher: flusher,
      gate: gate,
      opening: opening,
      owners: owners,
      pairs: pairs,
      paths: paths,
    );
    final deletes = _deletes = ObjectDeletes(
      clock: clock,
      context: context,
      flusher: flusher,
      gate: gate,
      listing: listing,
      opening: opening,
      pairs: pairs,
      paths: paths,
      ownFiles: ownFiles,
    );
    _metadata = ObjectMetadata(
      clock: clock,
      context: context,
      flusher: flusher,
      gate: gate,
      opening: opening,
      pairs: pairs,
      paths: paths,
      ownFiles: ownFiles,
    );
    _reads = ObjectReads(
      context: context,
      gate: gate,
      opening: opening,
      pairs: pairs,
      paths: paths,
      failures: failures,
      ownFiles: ownFiles,
    );
    _transfers = ObjectTransfers(
      commits: commits,
      context: context,
      gate: gate,
      opening: opening,
      owners: owners,
      pairs: pairs,
      paths: paths,
      ownFiles: ownFiles,
    );
    final volumes = _volumes = VolumeFolders(
      backup: backup,
      clock: clock,
      context: context,
      flusher: flusher,
      gate: gate,
      opening: opening,
      owners: owners,
      paths: paths,
    );
    _clearing = StoreClear(
      clock: clock,
      context: context,
      deletes: deletes,
      flusher: flusher,
      gate: gate,
      opening: opening,
      paths: paths,
      failures: failures,
      volumes: volumes,
    );
    offerDurablePoint(
      this,
      FileDurablePoint(context: context, failures: failures, flusher: flusher),
    );
    helperIsolate.acquire();
  }

  final bool _purgeable;

  /// What a power cut may take back from this backend's writes.
  Durability get durability => _context.durability;

  /// Whether every object is stored with the CRC-32 of its body.
  bool get checksum => _context.checksum;

  /// Whether a whole read is checked against the checksum of the object.
  bool get verifyReads => _context.verifyReads;

  late final StoreContext _context;
  late final FailureMapping _failures;
  late final StorePaths _paths;
  late final CommitGate _gate;
  late final Owners _owners;
  late final LeftoverSweep _leftovers;
  late final StoreOpening _opening;
  late final CommitClock _clock;
  late final Handles _handles;
  late final ObjectListing _listing;
  late final ObjectCommit _commits;
  late final ObjectDeletes _deletes;
  late final ObjectMetadata _metadata;
  late final ObjectReads _reads;
  late final ObjectTransfers _transfers;
  late final VolumeFolders _volumes;
  late final StoreClear _clearing;

  /// Suffix marking Windows delete-while-open leftovers — see
  /// `currentFileSystemOs`, which picks the Windows class, the quirk's home.
  static const String tombstoneSuffix = keys.tombstoneSuffix;

  /// Suffix for in-flight write temp files. A body is filled into a temp
  /// and renamed over the destination only when it is whole, so a failed
  /// or interrupted write never leaves a readable partial object.
  /// Filtered from listings like tombstones; a crash leftover is removed
  /// by [sweep].
  static const String writeTempSuffix = keys.writeTempSuffix;

  @override
  String get disposeLabel => 'FileSystemBackend';

  @override
  late final BackendCapabilities capabilities = BackendCapabilities(
    volumes: _volumeHost,
    mover: this,
    storedBytes: _context.reports,
    conditions: true,
    encryption: false,
    otherWriters: this,
    verifier: this,
    materializer: this,
    persistence: _persistence,
    leftovers: this,
    ageStamps: this,
    clearer: this,
    keyLocks: _keyLocks,
    // Always free: no other build can hold the files of a native store closed.
    storeAccess: null,
  );

  late final KeyLocks _keyLocks = FileSystemKeyLocks(
    os: _context.os,
    lockWait: _context.lockWait,
    pathOf: _gate.keyLockPath,
    typed: _failures.write,
    opening: _opening.ready,
    noticeMissingLocks: _gate.noticeMissingLocks,
    checkNotDisposed: checkNotDisposed,
  );

  late final PersistencePermission _persistence = _FileSystemPersistence(this);

  /// The commits of every other instance on this bucket's folder, as a
  /// number that is different when one has committed (see
  /// [OtherWriters.commitToken]). Reads the clock's file under its lock, in the order
  /// of this instance's own commits of the clock. A folder that does not exist
  /// answers 0 and is not created.
  @override
  Future<int> commitToken() => _clock.commitToken();

  /// Passes through every stripe's lock, so that each commit that was counted
  /// before the last [commitToken] has ended: a commit holds its stripe from before it
  /// counts until its change is visible. A folder that does not exist has no
  /// commit to wait for and is not created.
  @override
  Future<void> settle() => _clock.settle();

  /// Sweep up tombstone files (Windows delete-while-open leftovers), and what a
  /// crash left behind: write temps, and metadata files whose object is gone. A
  /// metadata file whose object is there is never removed, and neither is a
  /// file that is not recognisably cellar's own: a name that only resembles a
  /// temp's, or a metadata file whose content is not a sidecar as cellar writes
  /// one. A metadata file goes only under the lock of its key. A write temp
  /// goes only when a lock proves that its writer is gone, or, with a
  /// [deletionNow], when its owner's file is missing and it has not changed for
  /// 24 hours before that time. On a store with no locks neither goes during a
  /// run.
  ///
  /// It also empties the folders where a delete of a volume and a copy of one
  /// work, which hold only what a crash left, and the handle folders: the trash
  /// at once, and a staging folder or a handle folder by the rule of the write
  /// temps. A folder named as a volume that holds no marker goes at the opening,
  /// under the volume lock, and never here, except on a store with no locks,
  /// where it goes here once nothing in it changed for 24 hours before
  /// [deletionNow].
  ///
  /// A failure is a [WriteError] with an empty key: no object is the cause.
  @override
  Future<void> sweep({DateTime? deletionNow}) async {
    checkNotDisposed();
    await _opening.writing(
      '',
      () => _leftovers.sweep(atOpen: false, deletionNow: deletionNow),
    );
  }

  // ── Write ──

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) => _commits.writeStream(key, byteStream, options);

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) => _commits.write(key, bytes, options);

  // ── Read ──

  @override
  Stream<List<int>> readStream(String key) => _reads.readStream(key);

  @override
  Future<Uint8List> read(String key) => _reads.read(key);

  @override
  Future<VerifyOutcome> verify(String key) => _reads.verify(key);

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) => _reads.readRange(key, start: start, length: length);

  // ── Metadata ──

  @override
  Future<ObjectInfo?> head(String key) => _reads.head(key);

  @override
  Future<bool> exists(String key) => _reads.exists(key);

  // ── Delete ──

  @override
  Future<void> delete(String key, {String? ifMatch}) =>
      _deletes.delete(key, ifMatch: ifMatch);

  @override
  Future<void> deletePrefix(String prefix) => _deletes.deletePrefix(prefix);

  /// Removes every object and the reserved space, strangers and the files of
  /// live handles included, except the lock files and the owners folder that
  /// live instances hold; the commit counter is kept and counts this clear, and
  /// the format mark stays as it is. A file in the bucket's folder whose name
  /// is no key's stays too. A volume that cannot be removed stays and is named
  /// in one [VolumeInUseError] after everything else is gone. A store whose
  /// format mark is newer than this build is refused with
  /// [IncompatibleStoreError] before anything changes: this build does not know
  /// what a newer major keeps in the reserved folder, so it would leave those
  /// files beside its own mark.
  @override
  Future<void> clear() => _clearing.clear();

  // ── List ──

  /// A page walks the tree: within a folder, entry names sorted by code unit,
  /// files and folders together, a folder's content where its name falls.
  /// No order is promised on a walk or a page.
  ///
  /// The cursor is `k` and the key of the last entry examined. A resumed walk
  /// compares that key with the names of each folder it reaches, one
  /// component at a time: names before it are skipped without being entered,
  /// the folder it passes through is entered, names after it are taken.
  /// Folders that lie wholly before the cursor are never listed, so a resumed
  /// page lists the folders on the path to the cursor, each once, plus the
  /// folders it enters to fill the page.
  ///
  /// The cost is one `statFile` for each entry returned, issued in bounded
  /// batches, and no sidecar is read; with `withInfo`, each entry that has a
  /// sidecar also reads it, in the same batch. The memory is the names of one
  /// folder for each level of depth the walk is in: a single folder that holds
  /// a very large number of objects is held as that many names while it is
  /// walked.
  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) => _listing.listPage(
    prefix,
    cursor: cursor,
    limit: limit,
    withInfo: withInfo,
  );

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) =>
      _listing.walk(prefix, withInfo: withInfo);

  // ── Copy ──

  @override
  Future<void> copy(String sourceKey, String destKey) =>
      _transfers.copy(sourceKey, destKey);

  // ── Move ──

  /// Renames the object at [sourceKey] to [destKey], which is another key.
  /// The object keeps its own modification time, unless that would tie the
  /// object it replaces at [destKey] by size and time: then the time moves one
  /// step later, and a filesystem that keeps no distinct time fails the move.
  /// The body is not read, written or flushed: it goes through the commit
  /// step of a write, which commits the destination's sidecar first, renames
  /// the body over the destination, flushes both folders and then deletes the
  /// source's sidecar. A crash leaves the source whole, the destination
  /// whole, or both names for the one body; [head] then answers the object's
  /// own content type and metadata under each. The queue and the lock files of
  /// both keys are held from the stat of the source to the end of the commit,
  /// so a write of either key, by this instance or another, lands before the
  /// move or after it.
  @override
  Future<void> move(String sourceKey, String destKey) =>
      moveRewritingMetadata(sourceKey, destKey, (metadata) => metadata);

  /// [move], where the destination's sidecar holds what [rewrite] answers for
  /// the source's metadata. It is asked once, under the locks of both keys and
  /// before anything on the disk changes. A crash leaves the source with its
  /// own metadata, the destination with the rewritten one, or both names for
  /// the one body, each with its own.
  @override
  @internal
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) => _transfers.moveRewritingMetadata(sourceKey, destKey, rewrite);

  // ── Metadata update ──

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) => _metadata.replace(
    key,
    contentType: contentType,
    metadata: metadata,
    ifMatch: ifMatch,
  );

  // ── Age stamp ──

  /// Writes [agedFrom] into the sidecar of the object at [key] without
  /// changing its rev or etag, its body or `lastModified`, and reports
  /// nothing. Conditional on [ifMatch]: a missing object or another etag is a
  /// [PreconditionFailedError] and changes nothing.
  ///
  /// For an object with no rev, or one whose body was changed from outside, the
  /// sidecar keeps its own modification time (the epoch when the object had no
  /// sidecar), so the object keeps the weak etag it had before the stamp.
  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) => _metadata.stamp(key, agedFrom: agedFrom, ifMatch: ifMatch);

  /// Writes the names that begin `cellar.` into the sidecar as [stamp] writes
  /// the age: the etag, `lastModified`, the body and the age stamp stay, and
  /// nothing is reported. With [durable] a power cut after the call returned
  /// does not bring the old names back, whatever the bucket's durability. On a
  /// volume that has no full flush a stamp promises what a write of the same
  /// bucket does: a `relaxed` one keeps its own level and is told nothing, and a
  /// `strict` one fails with [WriteError].
  ///
  /// A damaged sidecar throws [CorruptedObjectError], whatever [ifMatch] is:
  /// nothing is written, and [rewrite] is not asked.
  @override
  @internal
  Future<void> stampCellarNames(
    String key,
    Map<String, String> Function(Map<String, String> metadata) rewrite, {
    String? ifMatch,
    bool durable = true,
  }) => _metadata.stampCellarNames(
    key,
    rewrite,
    ifMatch: ifMatch,
    durable: durable,
  );

  // ── Materialize ──

  /// Materialize on the local filesystem.
  ///
  /// This backend stores raw bytes and knows nothing about encryption —
  /// the [decrypt] flag is accepted for interface compliance but has no
  /// effect here. When an `EncryptedBackend` wraps this backend it
  /// intercepts [materialize] and applies the decrypt semantics BEFORE
  /// delegating. Callers holding a bare [FileSystemBackend] always get the
  /// raw on-disk bytes back.
  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) => _handles.materialize(key, decrypt: decrypt, privateCopy: privateCopy);

  /// Makes a handle of [stream] in a new folder of the handles folder, named as
  /// [materialize] names one. A stream that fails leaves no file.
  @override
  Future<MaterializedFile> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) => _handles.materializeStream(stream, key: key);

  late final VolumeHost _volumeHost = FileSystemVolumes(_volumes);

  // ── Lifecycle ──

  /// How long [dispose] waits for the calls in flight before it gives the owner
  /// file up for the sweep; five seconds, and a test seam only.
  late final Duration _disposeWait;

  /// Set when dispose's wait has ended: no change starts after it. A change
  /// that holds its locks already runs to its end.
  bool _stopped = false;

  void _checkNotStopped() {
    if (_stopped) throw StateError('FileSystemBackend has been disposed');
  }

  /// Waits at most five seconds for the calls in flight.
  ///
  /// On Windows a store's folder cannot be deleted or moved until every backend
  /// on it is disposed and every handle of theirs is disposed too: each backend
  /// holds the lock of its owner file until then.
  @override
  Future<void> dispose() => _disposing ??= _disposeOnce();

  /// The one dispose: the backend is marked disposed, the calls in flight end
  /// within [_disposeWait] or the owner file is left for the sweep, then the
  /// owner lock and the helper are given up.
  Future<void>? _disposing;

  Future<void> _disposeOnce() async {
    markDisposed();
    final idle = await _opening.waitIdle(_disposeWait);
    _stopped = true;
    // A handle outlives this backend: the owner stays while one is live, and
    // the last handle's release gives it up (see _uncountHandle).
    try {
      if (_handles.live == 0) {
        await _failures.write('', () => _owners.giveUp(keepFile: !idle));
      }
    } finally {
      await helperIsolate.release();
    }
  }
}

/// The commits the clock file of [backend] holds, as [FileSystemBackend]'s
/// `commitToken` counts them. Only the VM tests call it, through this file's src
/// path: the public libraries never export it, and the conditional pair's stub
/// does not declare it.
@visibleForTesting
Future<int> fileSystemBackendReadClock(FileSystemBackend backend) =>
    backend._clock.commits();

/// Completes when [count] jobs wait in [backend]'s key queue on [key]'s
/// mapped path. Only the tests call it, through this library's src path.
@visibleForTesting
Future<void> fileSystemBackendQueued(Object backend, String key, int count) {
  final target = backend as FileSystemBackend;
  return keyQueueWhenWaiting(
    target._gate.queue,
    target._paths.file(key),
    count,
  );
}

/// Whether the owner [owner] of [backend]'s bucket is gone by the open sweep's
/// own check. It changes the bucket when the owner is gone: its lock is
/// released and its owner file removed, so a test calls it only after an open
/// sweep has run. Only the VM tests call it, through this file's src path, as
/// the other test members of this file do.
@visibleForTesting
Future<bool> fileSystemBackendOwnerIsGone(
  FileSystemBackend backend,
  String owner,
) => backend._owners.removeIfDead(owner);

/// The owner a leftover's [name] carries, by the open sweep's own rule; null
/// when the name carries none. Only the VM tests call it, as
/// [fileSystemBackendOwnerIsGone] is called.
@visibleForTesting
String? fileSystemOwnerOfName(String name) => Owners.ownerOf(name);

/// A [FileSystemBackend] whose OS seam, lock wait, temp names and owner id are
/// the caller's. Only the VM tests call it, through this file's src path: the
/// public libraries never export it, and the conditional pair's stub does not
/// declare it.
///
/// [ownerId] supplies the 16 lower-case hex characters that name this
/// instance's owner, and [tempName] the 16 that follow it in each write temp's
/// name; tests fix both, the defaults are random. A name of another shape is
/// not recognised as a temp by the sweep, which then never removes it.
/// [os] overrides the per-OS behavior seam: tests inject a specific OS to
/// exercise its paths on any machine. [lockWait] is how long a commit waits
/// for a lock another instance holds before it fails with a [WriteError].
@visibleForTesting
FileSystemBackend fileSystemBackendWithSeams(
  String baseDir, {
  bool excludeFromBackup = false,
  Durability durability = Durability.relaxed,
  bool checksum = false,
  bool verifyReads = false,
  bool purgeable = false,
  FileSystemOs? os,
  Duration? lockWait,
  String Function()? tempName,
  String? ownerId,
  void Function(StorageNotice notice)? onNotice,
  Duration disposeWait = const Duration(seconds: 5),
}) => FileSystemBackend._seamed(
  baseDir,
  excludeFromBackup: excludeFromBackup,
  durability: durability,
  checksum: checksum,
  verifyReads: verifyReads,
  purgeable: purgeable,
  port: os ?? currentFileSystemOs(),
  lockWait: lockWait ?? storeLockWait,
  tempName: tempName,
  ownerId: ownerId,
  onNotice: onNotice,
  disposeWait: disposeWait,
);

/// What a [FileSystemBackend]'s placement says about the system deleting its
/// bytes: `bestEffort` only where it was placed in a purgeable folder and the
/// OS seam says the system cleans that folder file by file.
final class _FileSystemPersistence implements PersistencePermission {
  _FileSystemPersistence(this._backend);

  final FileSystemBackend _backend;

  @override
  Future<StoragePersistence> state() async =>
      _backend._purgeable && _backend._context.os.cacheRootIsCleanedFileByFile
      ? StoragePersistence.bestEffort
      : StoragePersistence.persistent;

  @override
  Future<StoragePersistence> request() => state();
}
