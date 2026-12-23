import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_key_locks.dart';
import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show nameOf, parentOf;
import 'package:cellar/src/backends/file_system/format/file_system_format.dart'
    show
        fileSystemFormatVersion,
        formatMarkTempName,
        readFileSystemFormatMark,
        writeFileSystemFormatMark;
import 'package:cellar/src/backends/file_system/format/file_system_ladder.dart'
    show isCellarOwnedSidecar, runFileSystemSchemaRungs;
import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    as fsnames;
import 'package:cellar/src/backends/file_system/format/file_system_names_rung.dart';
import 'package:cellar/src/backends/file_system/format/sidecar.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/helper_isolate.dart';
import 'package:cellar/src/backends/file_system/os/kept_names_os.dart';
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/capabilities/age_stamper.dart';
import 'package:cellar/src/contract/capabilities/leftover_sweeper.dart';
import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/capabilities/other_writers.dart';
import 'package:cellar/src/contract/capabilities/storage_persistence.dart';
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
import 'package:cellar/src/contract/volume.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/format/binary_layout.dart';
import 'package:cellar/src/format/mark_law.dart' show buildMinorOf;
import 'package:cellar/src/format/record_check.dart' show Carried;
import 'package:cellar/src/format/specs/file_system/format_2_0.dart'
    show fileSystemClockLayout2_0;
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/key_hash.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/foundation/rev.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;
import 'package:cellar/src/rules/write_conditions.dart';
import 'package:meta/meta.dart';

/// What [FileSystemBackend._treeFacts] reads of a tree: its files with their
/// facts, and its folders, each by its path below the tree.
typedef _TreeFacts = ({Map<String, FileFacts> files, Set<String> folders});

/// Native filesystem [StorageBackend]; every file operation goes through
/// the [FileSystemOs] port, whose default implementation uses `dart:io`.
///
/// Keys are `/`-separated paths resolved relative to a base directory:
/// `"device/model/abc/gguf"` → `"{baseDir}/device/model/abc/gguf"`.
///
/// Per-object metadata (content type, custom metadata) lives in sibling
/// `.meta.json` sidecar files next to each object. Sidecars travel with
/// the body on `copy` and `move`; no external database is involved. A `move`
/// renames the body, so it costs no copy of the object's bytes.
///
/// A sidecar names the body it was written with by size, modification time
/// and, for bytes that passed through Dart, CRC-32, and it also keeps the
/// entry of the object it replaced. A replace commits the sidecar first and
/// then renames the body, so after a crash [head] and the listing return the
/// metadata of the bytes that are there: the new object's, or the previous
/// one's, never a mix. A body that matches neither identity (changed or
/// restored from outside) keeps the metadata last written.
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
/// the commit, and each commit takes a time from the bucket's clock that no
/// other commit of the bucket has; the times are the objects' `lastModified`.
/// On a filesystem with no file locks the instances are not coordinated, and
/// `onNotice` hears of it once.
///
/// A condition (`ifAbsent`, `ifMatch`) is checked inside that commit, under
/// the same lock, so it is exact against every isolate and process on the
/// machine: see [ObjectInfo.etag] for what an etag is made of.
///
/// ## Handles
///
/// [materialize] makes a hard link of the object's file, or a copy with
/// `privateCopy: true`, at `.cellar/handles/<instance>/<n>/<name>`: one instance
/// folder per backend object, one folder per handle, the key's last segment as
/// the name. A write, a delete or an eviction of the key leaves the link
/// reading the bytes it had, and `dispose` removes it.
///
/// While any handle is held, the file `lease` in the instance folder is
/// touched every ten minutes. The sweep ([sweep]) of another backend
/// object removes an instance folder, with its links, when its owner's lock is
/// free; a held handle keeps a `Timer` alive until it is released or the
/// backend is disposed. [dispose] does not remove the links.
///
/// On Linux and Android, where links are refused (Android refuses them to
/// apps), the handle is the path of a descriptor the backend keeps open,
/// `/proc/<pid>/fd/<n>`: a snapshot, with no file name of the key and one
/// descriptor per live handle, which `dispose` closes.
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
/// [DefaultFileSystemOs], one subclass per OS overriding only its own
/// quirk. Inject a specific OS in tests to exercise its paths anywhere.
///
/// ## iCloud / Time Machine backup exclusion
///
/// Passing `excludeFromBackup: true` excludes `_baseDir` from the platform
/// backup: on iOS and macOS the raw attribute
/// `com.apple.metadata:com_apple_backup_excludeItem`, with the value the
/// system's own property layer writes, read back through
/// `kCFURLIsExcludedFromBackupKey`. On Android / Linux / Windows the flag is a
/// no-op. The folder carries the setting at the bucket's
/// opening step and again on its first write, so a changed
/// setting holds from the next open: `excludeFromBackup: false` takes off the exclusion
/// cellar set, and no other. An exclusion the app or the user set stays.
/// When the setting changes, the open or first write makes it hold: `true`
/// excludes the folder, and `false` removes cellar's own exclusion and its
/// mark. When cellar cannot apply the setting, `onNotice` names the failure and
/// the next open tries again; a backup flag never fails a write. A failed
/// removal leaves the bucket excluded until then, and a failed exclusion leaves
/// it backed up. On Linux, Android and Windows there is no backup exclusion to
/// apply, and `true` tells `onNotice` once.
class FileSystemBackend
    with DisposeGuard
    implements
        StorageBackend,
        ObjectMaterializer,
        ObjectMover,
        OtherWriters,
        ObjectVerifier,
        LeftoverSweeper,
        AgeStamper,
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
  /// [durability] is what a power cut may take back from a write; see
  /// [Durability].
  /// [checksum] stores the CRC-32 of every body with the object: every commit
  /// writes a sidecar, also for an object with no content type and no
  /// metadata, which costs one more small file, with its temp and rename, per
  /// such object. Without it only an object that has a sidecar anyway holds a
  /// checksum.
  /// [verifyReads] checks a whole [read] and [readStream] against the
  /// checksum kept with the object, when it has one.
  /// [purgeable] says the folder is placed where the system may reclaim it
  /// to free space; [capabilities].persistence answers `bestEffort` only
  /// when the system cleans that place file by file.
  /// [onNotice] hears, once, that the filesystem has no file locks, so
  /// instances on it are not coordinated with each other.
  FileSystemBackend(
    String baseDir, {
    bool excludeFromBackup = false,
    Durability durability = Durability.relaxed,
    bool checksum = false,
    bool verifyReads = false,
    bool purgeable = false,
    void Function(String message)? onNotice,
  }) : this._seamed(
         baseDir,
         port: FileSystemOs.current(),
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
    required this._excludeFromBackup,
    required this.durability,
    required this.checksum,
    required this.verifyReads,
    required this._purgeable,
    required FileSystemOs port,
    String Function()? tempName,
    String? ownerId,
    this._lockWait = storeLockWait,
    this._onNotice,
  }) : _baseDir = port.baseOf(baseDir),
       _kept = KeptNamesOs(port, durability: durability),
       _nonce = tempName ?? _countingNonce(),
       _ownerId = ownerId ?? _randomTempName() {
    _os = SpecCheckedFileSystemOs(_kept, base: _baseDir);
    nativeIo.acquire();
  }

  final bool _purgeable;

  /// Suffix marking Windows delete-while-open leftovers — see
  /// [FileSystemOs.current], which picks the Windows class, the quirk's home.
  static const String tombstoneSuffix = keys.tombstoneSuffix;

  /// Suffix for in-flight write temp files. A body is filled into a temp
  /// and renamed over the destination only when it is whole, so a failed
  /// or interrupted write never leaves a readable partial object.
  /// Filtered from listings like tombstones; a crash leftover is removed
  /// by [sweep].
  static const String writeTempSuffix = keys.writeTempSuffix;

  static final Random _random = Random.secure();

  static String _randomTempName() => [
    for (var i = 0; i < 8; i++)
      _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();

  /// The nonces of one instance: 16 lower-case hex characters counted up from
  /// zero. Within an instance a nonce never repeats; the owner's id tells the
  /// instances apart.
  static String Function() _countingNonce() {
    var next = 0;
    return () => (next++).toRadixString(16).padLeft(16, '0');
  }

  /// The names a write temp takes after the marker: the owner's 16 and a nonce
  /// of 16, or the first build's 16 alone. A file with the marker and any other
  /// ending is not one, and may be a caller's object.
  static final RegExp _writeTempEnd = RegExp(
    '${RegExp.escape(keys.writeTempSuffix)}(?:[0-9a-f]{16}|[0-9a-f]{32})\$',
  );

  bool _isWriteTemp(String path) => _writeTempEnd.hasMatch(path);

  @override
  String get disposeLabel => 'FileSystemBackend';

  @override
  late final BackendCapabilities capabilities = BackendCapabilities(
    volumes: _volumeHost,
    mover: this,
    storedBytes: _reports,
    conditions: true,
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
    os: _os,
    lockWait: _lockWait,
    pathOf: _keyLockPath,
    typed: _writeTyped,
    opening: _startOpening,
    noticeMissingLocks: _noticeMissingLocks,
    checkNotDisposed: checkNotDisposed,
  );

  /// The lock file of a key's hold: the reserved folder's `c` files for the
  /// change space and `p` files for the pins, one of sixteen by [_stripeOf].
  String _keyLockPath(KeyLockSpace space, String key) =>
      '$_reservedFolder/locks/'
      '${space == KeyLockSpace.change ? 'c' : 'p'}'
      '${_stripeOf(key).toRadixString(16)}';

  late final PersistencePermission _persistence = _FileSystemPersistence(this);

  /// What this backend says about the stored bytes of its objects. Each report
  /// is made inside the queue of the key it names, at its commit point.
  final StoredBytesEmitter _reports = StoredBytesEmitter();

  /// What a power cut may take back from this backend's writes.
  final Durability durability;

  /// Whether every object is stored with the CRC-32 of its body.
  final bool checksum;

  /// Whether a whole read is checked against the checksum of the object.
  final bool verifyReads;

  final String _baseDir;
  final bool _excludeFromBackup;
  late final SpecCheckedFileSystemOs _os;

  /// The names an earlier build left plain that the rung could not rename, read
  /// and deleted under their old spelling until a later open renames them.
  final KeptNamesOs _kept;

  final String Function() _nonce;

  /// The name of a new write temp, a staging folder: the owner's id, then a
  /// nonce, 32 lower-case hex characters. See [_ownership].
  String _tempName() => '$_ownerId${_nonce()}';

  /// A new write temp of the file at [path], in its folder. The temp carries
  /// no part of the file's name, so its length never depends on the key's.
  String _tempBeside(String path) =>
      '${parentOf(path)}/$writeTempSuffix${_tempName()}';
  bool _backupSettingApplied = false;

  /// The one-time opening step, started at the first operation. The native
  /// backend's operations wait for it.
  Future<void>? _opening;

  /// Whether this instance has written or read the current format mark.
  bool _formatMarked = false;

  /// Whether the names rung ran during the current opening, so the open sweep
  /// does not run it again over a volume that refused it.
  bool _namesRungRanThisOpen = false;

  /// Whether the opening's schema rungs failed, so the first write must leave
  /// the store at its old version and the next open retries them.
  bool _rungsFailed = false;

  /// The format the store was born at, once its opening read the mark.
  int? _storeBorn;

  /// The minor the mark its opening read records; 0 when it has none.
  int _storeMinor = 0;

  /// The minor a mark this instance writes records: never below the store's,
  /// and never below this build's.
  int get _markMinor {
    final build = buildMinorOf('file_system');
    return _storeMinor > build ? _storeMinor : build;
  }

  /// Unknown fields of the mark its opening read, kept on a rewrite.
  Carried _storeCarried = Carried.none;

  Future<void> _startOpening() => _opening ??= _runOpening();

  /// Runs the schema rungs, the open sweep and applies the backup setting,
  /// once. A failure clears the step so the next operation tries again.
  Future<void> _runOpening() async {
    _namesRungRanThisOpen = false;
    try {
      await _writeTyped('', () async {
        await _runSchemaRungs();
        await _sweepLeftovers(atOpen: true);
        await _applyBackupSetting();
      });
    } catch (error, stack) {
      _opening = null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Runs the schema rungs on an existing store and says whether it already
  /// carries the current format mark. A folder that does not exist yet gets
  /// its mark at its first write. A present mark that cannot be read throws
  /// CorruptedMetadataError: the opening fails and the next operation retries
  /// it, and nothing is written.
  Future<void> _runSchemaRungs() async {
    if (!await _os.folderExists(_baseDir)) return;
    final rungs = await runFileSystemSchemaRungs(
      os: _os,
      folder: _baseDir,
      reservedFolder: _reservedFolder,
      namesRung: _renameNamesRung,
      markRung: _markAfterNames,
    );
    _formatMarked = rungs.marked;
    _storeBorn = rungs.born;
    _storeMinor = rungs.minor;
    _storeCarried = rungs.carried;
    final takeover = rungs.takeoverError;
    if (takeover != null) {
      // A takeover that failed leaves the store at its old version for the
      // next open to try again.
      _rungsFailed = true;
      _onNotice?.call(
        'cellar: could not take over the backup exclusion at ${_os.systemPath(_baseDir)}: $takeover',
      );
    }
  }

  /// How long the names rung waits for a lock: as long as it takes. A dead
  /// holder frees its locks, and a live one is doing this same work.
  static const Duration _rungLockWait = Duration(days: 3650);

  /// The names part of rung 2. The walk runs first, with no lock, and a store
  /// with nothing plain is left as it is. Otherwise the rung takes every stripe
  /// and the volume lock, in index order, reads the mark again, walks again,
  /// renames, flushes the folders it changed and writes the mark. Answers
  /// whether it wrote the mark.
  ///
  /// With [marked] it runs on a store that has its mark: an older build does not
  /// know the mark, so one that was used again after the upgrade leaves its new
  /// objects under plain names. The open sweep finds them and asks for this.
  ///
  /// Answers whether the names are all at their canonical spelling after the
  /// rung, so the mark may be written. A failed walk throws, and fails the
  /// opening. A failure taking the locks (a read-only volume, no room for the
  /// lock file) ends the rung before it starts: the walk still makes the set.
  Future<bool> _renameNamesRung({bool marked = false}) async {
    _namesRungRanThisOpen = true;
    final rung = FileSystemNamesRung(
      os: _os,
      folder: _baseDir,
      durability: durability,
      onNotice: _onNotice,
    );
    // The rung reads the disk as it is, never through the set: an opening that
    // failed after the set was made runs this again, and asks for each rename
    // once more.
    _kept.keep(const {});
    if (await rung.countPlain() == 0) return false;
    var renamed = false;
    var inRung = false;
    var kept = const <String, String>{};
    try {
      await _underStripes(
        [for (var i = 0; i <= _stripeCount; i++) i],
        () async {
          inRung = true;
          final mark = await readFileSystemFormatMark(_os, _reservedFolder);
          if (!marked && mark.version >= fileSystemFormatVersion) return;
          renamed = await rung.renameAll() > 0;
          kept = await rung.keptNames();
        },
        wait: _rungLockWait,
      );
    } on FileSystemException catch (error, stack) {
      if (inRung) Error.throwWithStackTrace(error, stack);
      kept = await rung.keptNames();
    }
    _kept.keep(kept);
    if (kept.isNotEmpty) {
      _onNotice?.call(
        'cellar: ${kept.length} names stay under the names an earlier build gave '
        'them; they are read and deleted under those names, and a later open '
        'renames them. First error: ${rung.firstError}',
      );
    }
    return renamed && kept.isEmpty && !rung.vanished;
  }

  /// The mark part of rung 2, after the names were renamed and the takeover
  /// succeeded. It runs under every stripe and the volume lock, after a re-read
  /// of the mark: a mark another instance wrote meanwhile stands. The renames
  /// were flushed before the locks were released, so the mark never reaches the
  /// disk ahead of a name it would hide. Answers whether the mark is there.
  Future<bool> _markAfterNames() async {
    var marked = false;
    try {
      await _underStripes(
        [for (var i = 0; i <= _stripeCount; i++) i],
        () async {
          final mark = await readFileSystemFormatMark(_os, _reservedFolder);
          if (mark.version < fileSystemFormatVersion) await _ensureFormatMark();
          marked = true;
        },
        wait: _rungLockWait,
      );
    } on FileSystemException catch (error) {
      // The names are in their format: the mark is only a record of it, and a
      // later open or write writes it. A volume that cannot take it still opens.
      _onNotice?.call('cellar: could not write the format mark: $error');
    }
    return marked;
  }

  /// Forgets what this instance knows of the store's mark and format and its
  /// base pass, so the next write reads them afresh and writes the mark again.
  /// [clear] and a bucket made again both use it.
  void _forgetStore() {
    _formatMarked = false;
    _storeBorn = null;
    _storeMinor = 0;
    _storeCarried = Carried.none;
    _baseNamesFlushed = null;
  }

  /// Gives up this instance's owner file and its lock. Only a bucket made
  /// again needs it: the owner file went with the folder. [clear] keeps the
  /// lock, since the owner files of live instances are not its to remove.
  Future<void> _forgetOwnership() async {
    _owning = null;
    final lock = _ownerLock;
    _ownerLock = null;
    await lock?.release();
  }

  /// Writes the current format mark, after the bucket and reserved folders
  /// exist and their names are flushed by [_flushBaseNames]. The commit of an
  /// object calls it under the key's lock, before the object's first rename.
  /// A mark that cannot be written throws, and the commit fails with it.
  Future<void> _ensureFormatMark() async {
    if (!_formatMarked && !_rungsFailed) {
      await _os.createFolder(_baseDir);
      await _os.createFolder(_reservedFolder);
    }
    await _flushBaseNames();
    if (_rungsFailed) return;
    if (_formatMarked) return;
    // A name still under its old spelling is renamed by a later open: no mark
    // may say that every name is already in its format.
    if (!_kept.isEmpty) return;
    // The mark's temp carries this instance's id, so the owner file comes first.
    await _ownership();
    await writeFileSystemFormatMark(
      _os,
      _reservedFolder,
      version: fileSystemFormatVersion,
      born: _storeBorn ?? fileSystemFormatVersion,
      tempName: _tempName(),
      minor: _markMinor,
      durability: durability,
      carried: _storeCarried,
    );
    _formatMarked = true;
  }

  /// Serialises what changes the object at a path and its sidecar, by the
  /// path: a commit, a delete, a metadata change. A body fills and is read
  /// without it.
  final KeyQueue _queue = KeyQueue();

  final Duration _lockWait;
  final void Function(String message)? _onNotice;
  bool _noticed = false;

  /// Serialises this instance's own holders of one lock file, so two commits
  /// of one instance never poll for a lock the instance holds itself.
  final KeyQueue _lockQueue = KeyQueue();

  /// The lock files of a bucket: a key's commit holds the file of its stripe.
  static const int _stripeCount = 16;

  String get _reservedFolder => '$_baseDir/${keys.reservedFolderName}';

  String _stripePath(int stripe) =>
      '$_reservedFolder/locks/${stripe.toRadixString(16)}';

  String get _clockPath => '$_reservedFolder/$_clockName';

  static const String _clockName = 'clock';

  int _stripeOf(String key) => keyHash(key) & (_stripeCount - 1);

  /// Runs [body] holding the lock file of each of [stripes], taken in index
  /// order, after this instance's own earlier holders of them; the locks are
  /// released on every way out. A lock that stays held by another instance for
  /// the bucket's wait fails with a [FileSystemException] before [body] runs.
  ///
  /// With [ifAbsent], a bucket whose folder does not exist answers
  /// [ifAbsent] instead: there is nothing to change in it, and a lock file
  /// would create it. [body] never runs without its locks.
  ///
  /// A caller holds the key queue for what it changes first, so the order is
  /// always: key queue, stripe locks, then the commit counter's lock ([_countCommit]), and no
  /// two holders can wait on each other.
  Future<T> _underStripes<T>(
    Iterable<int> stripes,
    Future<T> Function() body, {
    FutureOr<T> Function()? ifAbsent,
    Duration? wait,
  }) async {
    if (ifAbsent != null && !await _os.folderExists(_baseDir)) {
      return ifAbsent();
    }
    final sorted = stripes.toSet().toList()..sort();
    return _lockQueue.runAll(
      [for (final s in sorted) _stripePath(s)],
      () async {
        final held = <StoreLock>[];
        try {
          for (final stripe in sorted) {
            held.add(
              await _os.lockFile(_stripePath(stripe), wait: wait ?? _lockWait),
            );
          }
          _noticeMissingLocks();
          try {
            return await body();
          } on _Contended catch (signal) {
            // Nothing can change the pair under these locks it is read
            // under by its writers, so a pair that changes here is an error.
            throw _contendedError(signal);
          }
        } finally {
          for (final lock in held.reversed) {
            await lock.release();
          }
        }
      },
    );
  }

  /// Reads a key's pair with [read], which signals [_Contended] when the pair
  /// changes in each of its rounds. Without the key's stripe the read runs
  /// again under it, once: a writer holds that stripe for every change it makes
  /// to the pair, so under it the pair is stable, and the read ends. A read
  /// under the stripe is never run again, so a caller that holds its stripe
  /// never waits on its own lock. [ifAbsent] is as [_underStripes] takes it.
  Future<T> _readingPair<T>(
    String key,
    Future<T> Function() read, {
    FutureOr<T> Function()? ifAbsent,
  }) async {
    try {
      return await read();
    } on _Contended {
      // The read runs again under the stripe, below.
    }
    return _underStripes({_stripeOf(key)}, read, ifAbsent: ifAbsent);
  }

  /// The error of a pair that changed in each round, including under its
  /// stripe. With no file locks no writer is coordinated, so that is the
  /// cause: the filesystem does not coordinate its writers.
  ReadError _contendedError(_Contended signal) => ReadError(
    signal.key,
    cause: _os.lockSupported
        ? signal.cause
        : 'the filesystem coordinates no writers, so ${signal.cause}',
  );

  /// Tells `onNotice`, once, that the filesystem has no file locks.
  void _noticeMissingLocks() {
    if (_os.lockSupported || _noticed) return;
    _noticed = true;
    try {
      _onNotice?.call(
        'The filesystem of ${_os.systemPath(_baseDir)} has no file locks: other processes or '
        'isolates that write to it are not coordinated with this one.',
      );
    } catch (_) {
      // A notice is told, never a reason to fail a write.
    }
  }

  /// Serialises this instance's own reads and writes of the commit counter.
  final KeyQueue _clockQueue = KeyQueue();

  /// The commit counter's file is sixteen bytes: the first eight are unused
  /// and zero, and the second eight hold the number of commits, least
  /// significant first. Frozen: stored files carry this shape.

  /// Counts one commit in the commit counter, which another writer reads
  /// through [mark]. The caller holds its stripe locks. A commit that [counts]
  /// raises the number of commits, and this instance's own share of it; a
  /// commit that does not (the record of the lifecycle runner) leaves it.
  Future<void> _countCommit({bool counts = true}) =>
      _clockQueue.run(_clockPath, () async {
        final lock = await _os.lockFile(_clockPath, wait: _lockWait);
        try {
          final commits = (await _readClockFile()).commits;
          final raised = counts ? commits + 1 : commits;
          final bytes = encodeLayout(fileSystemClockLayout2_0, {
            'commits': raised,
          });
          try {
            await _os.overwriteFile(_clockPath, bytes);
          } on FileSystemException catch (error, stack) {
            // Only a counter file that is gone is made again, with its folder.
            // Any other failure is the error to report.
            if (await _os.fileExists(_clockPath)) {
              Error.throwWithStackTrace(error, stack);
            }
            await _os.createFolder(_reservedFolder);
            await _os.writeFile(_clockPath, bytes);
          }
          if (counts) _own++;
        } finally {
          await lock.release();
        }
      });

  /// The commits this instance has counted in the clock's file.
  int _own = 0;

  /// The commits of every other instance on this bucket's folder, as a
  /// number that is different when one has committed (see
  /// [OtherWriters.mark]). Reads the clock's file under its lock, in the order
  /// of this instance's own commits of the clock. A folder that does not exist
  /// answers 0 and is not created.
  @override
  Future<int> mark() async {
    checkNotDisposed();
    return _reading('', () async {
      if (!await _os.folderExists(_baseDir)) return 0;
      return _clockQueue.run(_clockPath, () async {
        final lock = await _os.lockFile(_clockPath, wait: _lockWait);
        try {
          final clock = await _readClockFile();
          return clock.commits - _own;
        } finally {
          await lock.release();
        }
      });
    });
  }

  /// Passes through every stripe's lock, so that each commit that was counted
  /// before the last [mark] has ended: a commit holds its stripe from before it
  /// counts until its change is visible. A folder that does not exist has no
  /// commit to wait for and is not created.
  @override
  Future<void> settle() async {
    checkNotDisposed();
    await _writing(
      '',
      () => _underStripes(
        [for (var i = 0; i < _stripeCount; i++) i],
        () async {},
        ifAbsent: () {},
      ),
    );
  }

  /// The commits the counter holds, zero when the file is missing or short.
  /// The caller holds the counter's lock.
  Future<({int commits})> _readClockFile() async {
    final Uint8List bytes;
    try {
      bytes = await _os.readFile(_clockPath);
    } on FileSystemException catch (error, stack) {
      // A counter file that is not there counts zero commits.
      if (await _os.fileExists(_clockPath)) {
        Error.throwWithStackTrace(error, stack);
      }
      return (commits: 0);
    }
    if (bytes.length < fileSystemClockLayout2_0.length!) return (commits: 0);
    return (commits: decodeLayout(fileSystemClockLayout2_0, bytes)['commits']!);
  }

  /// How many commits this bucket has had, as its counter holds them. Another
  /// instance has written since a count was read when the count is different
  /// now.
  Future<int> _readClock() async {
    checkNotDisposed();
    return _reading('', () async {
      if (!await _os.folderExists(_baseDir)) return 0;
      return _clockQueue.run(_clockPath, () async {
        final lock = await _os.lockFile(_clockPath, wait: _lockWait);
        try {
          return (await _readClockFile()).commits;
        } finally {
          await lock.release();
        }
      });
    });
  }

  /// The path of [key]. Every operation that takes a key reaches its file here,
  /// so the key check runs once for all of them.
  String _file(String key) {
    keys.validateBackendKey(key);
    return _pathOfNames(fsnames.pathOf(key));
  }

  /// The path under the bucket of the names [names] (a folder chain, then the
  /// object's own file).
  String _pathOfNames(List<String> names) => [_baseDir, ...names].join('/');

  /// The folder of the names [names], with its trailing separator, the form a
  /// walk and a subtree delete name a folder by.
  String _folderOfNames(List<String> names) => '${_pathOfNames(names)}/';

  String _sidecarOf(String path) => '$path${keys.sidecarSuffix}';

  /// The key of the file at [path], a path made by [_file].
  String _keyOfPath(String path) {
    final key = _keyOfListedPath(path);
    if (key == null) throw StateError('no key is named by the path $path');
    return key;
  }

  /// The key of the path [path] under the bucket, or null when its names are no
  /// key (a stranger's, or a name a listing found). A caller that passes a path
  /// made by [_file] uses [_keyOfPath] instead.
  String? _keyOfListedPath(String path) {
    final below = path.substring(_baseDir.length + 1);
    return fsnames.keyOf(below.split('/'));
  }

  /// The nearest ancestor of [key] that is an object, or null. Called only
  /// after a write found a name on the way to be a file, so the common path
  /// never pays for it.
  Future<String?> _objectAbove(String key) async {
    for (final ancestor in keys.keyAncestors(key)) {
      if (await _os.fileExists(_file(ancestor))) return ancestor;
    }
    return null;
  }

  /// The first object under the folder of [key], or null. Called only after a
  /// write found the key's path to be a folder.
  Future<String?> _objectBelow(String key) async {
    await for (final below in _walkKeys('$key/')) {
      return below.key;
    }
    return null;
  }

  /// Removes [folder] and the folders under it when none holds a file, and
  /// answers null when it did, else the path that stopped it. A file of any
  /// kind (a temp another writer is filling, a metadata file a move has just
  /// prepared) stops it where it is, unless it is a leftover of a crash that a
  /// lock proves dead: [_removeLeftover] removes that.
  Future<String?> _removeEmptyFolders(
    String folder, {
    int? lockedStripe,
  }) async {
    final entries = await _os.listFolder(folder, recursive: false).toList();
    for (final entry in entries) {
      if (entry.isFile) {
        if (await _removeLeftover(
          entry.path,
          atOpen: false,
          lockedStripe: lockedStripe,
        )) {
          continue;
        }
        return entry.path;
      }
      final stopped = await _removeEmptyFolders(
        entry.path,
        lockedStripe: lockedStripe,
      );
      if (stopped != null) return stopped;
    }
    try {
      await _os.deleteFolder(folder, recursive: false);
    } on FileSystemException {
      // Gone already, removed by another instance: that is the outcome wanted.
      if (await isGoneNow(_os, folder)) return null;
      return folder;
    }
    return null;
  }

  /// Removes the file at [path] when it is a write temp or a metadata file
  /// with no object beside it and a lock proves its owner gone. Answers
  /// whether the file is gone. A file cellar cannot tell is its own is never
  /// removed; see [_removeIfOld].
  Future<bool> _removeLeftover(
    String path, {
    required bool atOpen,
    int? lockedStripe,
  }) async {
    final isTemp = _isWriteTemp(path);
    final isOrphanMetadata =
        !isTemp &&
        path.endsWith(keys.sidecarSuffix) &&
        !await _os.fileExists(
          path.substring(0, path.length - keys.sidecarSuffix.length),
        );
    if (!isTemp && !isOrphanMetadata) return false;
    return _removeIfOld(
      path,
      isMetadata: isOrphanMetadata,
      atOpen: atOpen,
      lockedStripe: lockedStripe,
    );
  }

  /// Removes the file at [path], a write temp or a metadata file with no
  /// object beside it, when a lock proves it dead. A metadata file is read
  /// first, and removed only when its whole content is a sidecar as cellar
  /// writes one: a caller's object another program stored under such a key
  /// is kept. Answers whether the file is gone.
  Future<bool> _removeIfOld(
    String path, {
    required bool isMetadata,
    required bool atOpen,
    int? lockedStripe,
  }) async {
    final facts = await _os.statFile(path);
    if (facts == null) return true;
    if (!isMetadata) {
      return _removeTempIfOld(
        path,
        facts,
        atOpen: atOpen,
        lockedStripe: lockedStripe,
      );
    }
    final body = path.substring(0, path.length - keys.sidecarSuffix.length);
    if (!body.startsWith('$_baseDir/')) return false;
    if (!_os.lockSupported) {
      if (!atOpen) return false;
      if (await _os.fileExists(body)) return false;
      final bytes = await _readFileIfPresent(path);
      if (bytes == null) return true;
      if (!isCellarOwnedSidecar(bytes)) return false;
      await _os.deleteFile(path);
      return true;
    }
    final seen = await _readFileIfPresent(path);
    if (seen == null) return true;
    if (!isCellarOwnedSidecar(seen)) return false;
    final bodyKey = _keyOfListedPath(body);
    if (bodyKey == null) return false;
    final release = await _holdStripeIfFree(bodyKey, alreadyHeld: lockedStripe);
    if (release == null) return false;
    try {
      // Every commit and every delete of the key holds the same stripe lock
      // while it moves body and sidecar; under it they are a pair or leftover.
      if (await _os.fileExists(body)) return false;
      final again = await _readFileIfPresent(path);
      if (again == null) return true;
      if (!_sameBytes(seen, again)) return false;
      await _os.deleteFile(path);
      return true;
    } finally {
      await release();
    }
  }

  /// Removes a temp whose [owner] is gone: its lock is free, and the file is
  /// still the one [facts] describe. An owner that is alive, and this instance
  /// itself, keep their temps. Object temps and mark temps share this rule.
  Future<bool> _removeOwnedTempIfGone(
    String path,
    FileFacts facts,
    String owner,
  ) async {
    if (owner == _ownerId) return false;
    // A name that carries an owner whose owner file is missing is not provably
    // this build's: it stays.
    if (!await _ownerIsGone(owner)) return false;
    final dead = _sweepOwners;
    final again = await _os.statFile(path);
    if (again == null) return true;
    if (!_sameBody(facts, again)) {
      dead?.kept.add(owner);
      return false;
    }
    await _os.deleteFile(path);
    return true;
  }

  /// Whether the owner [owner] is provably gone: its owner file exists and its
  /// lock is free. A sweep that finds one records it in [_sweepOwners], and
  /// the sweep removes its file once every leftover of it is gone
  /// ([_forgetDeadOwners]). A missing owner file is never gone.
  Future<bool> _ownerIsGone(String owner) async {
    if (!await _os.fileExists('$_ownersFolder/$owner')) return false;
    if (!await _ownerIsFree(owner)) return false;
    _sweepOwners?.owners.add(owner);
    return true;
  }

  /// Whether the owner [owner]'s lock is free. It leaves the owner file in
  /// place: the sweep removes the file ([_forgetDeadOwners]).
  Future<bool> _ownerIsFree(String owner) async {
    final StoreLock lock;
    try {
      lock = await _os.lockFile('$_ownersFolder/$owner', wait: Duration.zero);
    } on FileSystemException {
      return false;
    }
    await lock.release();
    return true;
  }

  /// The dead owners of the sweep that runs now, null outside a sweep.
  _DeadOwners? _sweepOwners;

  /// Removes the owner file of each dead owner that has no temp left, once the
  /// sweep is done with them all.
  Future<void> _forgetDeadOwners(_DeadOwners dead) async {
    for (final owner in dead.owners.difference(dead.kept)) {
      try {
        await _os.deleteFile('$_ownersFolder/$owner');
      } on FileSystemException {
        // Left for the next sweep: the file has no lock and no temp.
      }
    }
  }

  /// Removes a write temp when its owner is gone, or, for a temp with no
  /// owner, while holding the key's stripe lock and seeing the same file.
  Future<bool> _removeTempIfOld(
    String path,
    FileFacts facts, {
    required bool atOpen,
    int? lockedStripe,
  }) async {
    if (!_os.lockSupported) {
      if (!atOpen) return false;
      await _os.deleteFile(path);
      return true;
    }
    final owner = _ownerOf(path);
    if (owner != null) return _removeOwnedTempIfGone(path, facts, owner);
    final key = _keyOfWriteTemp(path);
    if (key == null) return false;
    final release = await _holdStripeIfFree(key, alreadyHeld: lockedStripe);
    if (release == null) return false;
    try {
      final again = await _os.statFile(path);
      if (again == null) return true;
      if (!_sameBody(facts, again)) return false;
      await _os.deleteFile(path);
      return true;
    } finally {
      await release();
    }
  }

  /// The bytes of [path], or null when it is gone.
  Future<Uint8List?> _readFileIfPresent(String path) async {
    try {
      return await _os.readFile(path);
    } on FileSystemException catch (error, stack) {
      if (await _os.fileExists(path)) Error.throwWithStackTrace(error, stack);
      return null;
    }
  }

  /// Takes the stripe lock of [key] without waiting and answers its release,
  /// or null when a writer holds the lock. The caller already holding the
  /// stripe (a commit cleaning its own folder) passes [alreadyHeld].
  Future<Future<void> Function()?> _holdStripeIfFree(
    String key, {
    int? alreadyHeld,
  }) async {
    final stripe = _stripeOf(key);
    if (alreadyHeld == stripe) return () async {};
    final StoreLock lock;
    try {
      lock = await _os.lockFile(_stripePath(stripe), wait: Duration.zero);
    } on FileSystemException {
      return null;
    }
    return lock.release;
  }

  /// The key of the write temp at [path], or null when the path is not one
  /// under this bucket.
  String? _keyOfWriteTemp(String path) {
    final match = _writeTempEnd.firstMatch(path);
    if (match == null) return null;
    final before = path.substring(0, match.start);
    if (!before.startsWith('$_baseDir/') || before.endsWith('/')) return null;
    return _keyOfListedPath(before);
  }

  // ── Typed failures ──
  //
  // The two wrappers below are the only place a [FileSystemException] becomes
  // a [StorageError]; every public method runs its body in one of them. A
  // [StorageError] raised inside passes through, and so does anything that is
  // not a [FileSystemException]: an [ArgumentError] or the [StateError] of the
  // dispose guard is a caller's mistake, not a failure of the store.

  /// Runs [body], a write of the object (or prefix) [key]: a failed
  /// operation is a [StorageFullError] when the OS says the disk is full
  /// or over quota, else a [WriteError].
  Future<T> _writing<T>(String key, Future<T> Function() body) async {
    await _startOpening();
    return _writeTyped(key, body);
  }

  Future<T> _writeTyped<T>(String key, Future<T> Function() body) async {
    try {
      return await body();
    } on FileSystemException catch (error, stack) {
      // A path the system refuses leaves no file: the temp is removed by the
      // write's own cleanup. Empty folders the refused call made stay, as they
      // do after any delete: another write may be about to fill one.
      Error.throwWithStackTrace(
        _os.isStoreFull(error)
            ? StorageFullError(key, cause: error)
            : _os.isPathTooLong(error)
            ? KeyTooLongError(key, length: key.length)
            : WriteError(key, cause: error),
        stack,
      );
    }
  }

  /// Runs [body], a read of [key]: a failed operation is a [ReadError]. A
  /// missing key is the [ObjectNotFoundError] the body decides by existence,
  /// never this.
  Future<T> _reading<T>(String key, Future<T> Function() body) async {
    await _startOpening();
    return _readTyped(key, body);
  }

  Future<T> _readTyped<T>(String key, Future<T> Function() body) async {
    try {
      return await body();
    } on FileSystemException catch (error, stack) {
      Error.throwWithStackTrace(ReadError(key, cause: error), stack);
    }
  }

  /// [source] with the failure of its reads typed as in [_reading], whenever
  /// it happens, so an error in the middle of a stream arrives typed.
  Stream<List<int>> _readingStream(
    String key,
    Stream<List<int>> source,
  ) async* {
    try {
      // Not `yield*`, which forwards an error without raising it here.
      await for (final chunk in source) {
        yield chunk;
      }
    } on FileSystemException catch (error, stack) {
      Error.throwWithStackTrace(ReadError(key, cause: error), stack);
    }
  }

  /// Copies [source] onto [temp]; a source that is gone by then is the
  /// missing key [sourceKey], decided by existence as a read is.
  Future<void> _copyBody(String source, String sourceKey, String temp) async {
    try {
      await _os.copyFile(source, temp);
    } on FileSystemException catch (error, stack) {
      if (!await _os.fileExists(source)) throw ObjectNotFoundError(sourceKey);
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Apply the backup setting to the folder, once the setting has run: excluded
  /// when `excludeFromBackup` is true, and only cellar's own exclusion taken off
  /// when it is false. Called from the opening step and from the first write,
  /// which creates the folder when the setting excludes it. Idempotent.
  ///
  /// The backup flag never fails a write: a failed exclusion or removal is
  /// told through `onNotice`, and a failed removal leaves the flag unset so
  /// the next operation and the next open try again. When a folder cannot be
  /// kept out of backup, `onNotice` says so once, because the system backs the
  /// bucket up anyway; when cellar's own exclusion cannot be taken off, the
  /// notice names the failure and the folder stays excluded.
  Future<void> _ensureBackupAttribute() async {
    if (_backupSettingApplied) return;

    if (_excludeFromBackup) {
      var excluded = false;
      // An OS with no backup exclusion has nothing to retry; the notice below
      // tells the caller once.
      _backupSettingApplied = true;
      try {
        await _os.createFolder(_baseDir);
        excluded = await _os.excludeFromBackup(_baseDir);
      } catch (_) {
        excluded = false;
      }
      if (!excluded) {
        _onNotice?.call(
          'cellar: this system cannot keep the bucket at ${_os.systemPath(_baseDir)} out of its '
          'backup, so the system may back it up',
        );
      }
    } else {
      try {
        await _os.removeOwnExclusion(_baseDir);
        _backupSettingApplied = true;
      } catch (error) {
        _onNotice?.call(
          'cellar: could not return the bucket at ${_os.systemPath(_baseDir)} to the system\'s '
          'backup: $error',
        );
      }
    }
  }

  /// Apply the backup setting as the bucket opens, so a changed setting holds
  /// from the open and not from the next write. A folder that does not exist
  /// yet is left to its first write, which applies the setting.
  Future<void> _applyBackupSetting() async {
    if (!await _os.folderExists(_baseDir)) return;
    await _ensureBackupAttribute();
  }

  /// Flushes the parent of each folder in [created], so the new folders'
  /// own entries are on the disk.
  Future<void> _flushCreated(List<String> created) =>
      _flushFolders({for (final folder in created) parentOf(folder)});

  /// The folders whose entries name [folder] durably: [folder] and each folder
  /// above it up to and including the bucket. A commit that returns success
  /// flushes this chain last, since a folder that exists may have been created
  /// by a call whose flush never finished, so its name is not trusted.
  List<String> _chainOf(String folder) {
    final chain = <String>[];
    var current = folder;
    while (true) {
      if (current != _baseDir && !current.startsWith('$_baseDir/')) {
        throw StateError(
          '${_os.systemPath(folder)} is not inside ${_os.systemPath(_baseDir)}',
        );
      }
      chain.add(current);
      if (current == _baseDir) return chain;
      current = parentOf(current);
    }
  }

  /// Flushes the chain of [folder], see [_chainOf]. A folder of the chain that
  /// is gone fails the flush: a commit must not return success over it.
  Future<void> _flushChain(String folder) =>
      _os.flush(files: const [], folders: _chainOf(folder), level: durability);

  /// The once-per-instance pass of [_flushBaseNames]. It is cleared when it
  /// fails, so the next commit runs it again.
  Future<void>? _baseNamesFlushed;

  /// Flushes the names of the bucket and of each folder above it, and the
  /// entries of the reserved folder, which name the owners and locks folders.
  /// Once per instance and whether or not this instance created the folders,
  /// since an earlier open's folders carry no proof of durability. The pass
  /// runs upward from the bucket's parent and stops, without failing, at the
  /// first folder above the bucket that the system refuses to flush (see
  /// [FileSystemOs.isFlushRefusal]).
  Future<void> _flushBaseNames() async {
    final attempt = _baseNamesFlushed ??= _runBaseNames();
    try {
      await attempt;
    } catch (error, stack) {
      if (identical(_baseNamesFlushed, attempt)) _baseNamesFlushed = null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  Future<void> _runBaseNames() async {
    // The bucket's pair takes one call, strict to its rule. Each folder above
    // the bucket takes its own call: the pass runs once per instance, so each
    // of those device flushes is paid once, not per commit.
    // A folder the store has not made yet has no name to flush: the commit
    // that makes it flushes its chain.
    final pair = [
      for (final folder in [_reservedFolder, _baseDir])
        if (await _os.folderExists(folder)) folder,
    ];
    if (pair.isNotEmpty) {
      await _os.flush(files: const [], folders: pair, level: durability);
    }
    var folder = _baseDir;
    while (true) {
      final parent = parentOf(folder);
      if (parent == folder) return;
      try {
        await _os.flush(files: const [], folders: [parent], level: durability);
      } on FileSystemException catch (error, stack) {
        // Above the bucket only: nothing more can be done for the name of a
        // folder the system refuses to flush. The bucket and below fail with
        // the error.
        if (_os.isFlushRefusal(error)) return;
        Error.throwWithStackTrace(error, stack);
      }
      folder = parent;
    }
  }

  /// Flushes [folders] at the bucket's level, skipping any that is gone:
  /// a folder a delete removed has no entries left to flush.
  Future<void> _flushFolders(Set<String> folders) async {
    final present = [
      for (final folder in folders)
        if (await _os.folderExists(folder)) folder,
    ];
    while (present.isNotEmpty) {
      try {
        await _os.flush(files: const [], folders: present, level: durability);
        return;
      } on FileSystemException catch (error, stack) {
        // A folder another instance removed after the check has nothing to
        // make durable: the others are flushed without it. Any other failure
        // is the flush's own and is thrown.
        final failed = error.path;
        if (failed == null ||
            !present.contains(failed) ||
            !await isGoneNow(_os, failed)) {
          Error.throwWithStackTrace(error, stack);
        }
        present.remove(failed);
      }
    }
  }

  /// Sweep up tombstone files (Windows delete-while-open leftovers), and what
  /// a crash left behind: write temps, and metadata files whose object is
  /// gone. A metadata file whose object is there is never removed, and neither
  /// is a file that is not recognisably cellar's own: a name that only
  /// resembles a temp's, or a metadata file whose content is not a sidecar as
  /// cellar writes one. A leftover goes only when a lock proves its owner gone;
  /// on a store with no locks nothing goes during a run.
  ///
  /// It also empties the folders where a delete of a volume and a copy of one
  /// work, which hold only what a crash left: the trash at once, and a staging
  /// folder whose owner's lock is free.
  ///
  /// A failure is a [WriteError] with an empty key: no object is the cause.
  @override
  Future<void> sweep({DateTime? deletionNow}) async {
    checkNotDisposed();
    await _writeTyped('', () => _sweepLeftovers(atOpen: false));
  }

  Future<void> _sweepLeftovers({required bool atOpen}) async {
    final dead = _sweepOwners = _DeadOwners();
    try {
      await _os.sweepTombstones(_baseDir);
      await _sweepWriteTemps(atOpen: atOpen);
      await _sweepVolumeSpaces(atOpen: atOpen);
      await _sweepHandles(atOpen: atOpen);
      if (atOpen) await _sweepMarkTemps();
    } finally {
      _sweepOwners = null;
    }
    await _forgetDeadOwners(dead);
  }

  /// Removes the format mark temps a crash left in the reserved folder, by the
  /// rule the object temps follow: a temp goes when its owner is gone. Only the
  /// opening runs it, before any write of this instance's mark.
  Future<void> _sweepMarkTemps() async {
    if (!await _os.folderExists(_reservedFolder)) return;
    final temps = [
      await for (final entry in _os.listFolder(
        _reservedFolder,
        recursive: false,
      ))
        if (entry.isFile && formatMarkTempName.hasMatch(nameOf(entry.path)))
          entry.path,
    ];
    for (final path in temps) {
      try {
        if (!_os.lockSupported) {
          await _os.deleteFile(path);
          continue;
        }
        final facts = await _os.statFile(path);
        if (facts == null) continue;
        final owner = formatMarkTempName.firstMatch(nameOf(path))!.group(1)!;
        await _removeOwnedTempIfGone(path, facts, owner);
      } on FileSystemException {
        // Left for the next open.
      }
    }
  }

  /// Walks the objects' files, never the folder of cellar's own files: what an
  /// engine keeps in a volume is not cellar's to judge.
  ///
  /// The walk of the open sweep meets every name, so it also finds a plain one
  /// that an older build wrote after the upgrade: the names rung then runs once
  /// more, and the walk is taken again.
  Future<void> _sweepWriteTemps({required bool atOpen}) async {
    if (!await _os.folderExists(_baseDir)) return;
    var (files, plain) = await _sweepWalk();
    // The names rung of this open already ran over these names, and a volume
    // that refused them is not asked again within the same open.
    if (atOpen && plain && !_namesRungRanThisOpen) {
      await _renameNamesRung(marked: true);
      (files, _) = await _sweepWalk();
    }
    for (final path in files) {
      if (_isWriteTemp(path)) {
        await _removeIfOld(path, isMetadata: false, atOpen: atOpen);
      } else if (path.endsWith(keys.sidecarSuffix) &&
          !files.contains(
            path.substring(0, path.length - keys.sidecarSuffix.length),
          )) {
        await _removeIfOld(path, isMetadata: true, atOpen: atOpen);
      }
    }
  }

  /// Every file outside the reserved folder, and whether any name is plain.
  Future<(Set<String> files, bool plain)> _sweepWalk() async {
    final files = <String>{};
    var plain = false;
    void meet(FolderEntry entry) {
      plain = plain || FileSystemNamesRung.looksPlain(entry);
      if (entry.isFile) files.add(entry.path);
    }

    await for (final entry in _os.listFolder(_baseDir, recursive: false)) {
      if (_isReservedName(entry.path)) continue;
      meet(entry);
      if (entry.isFile) continue;
      await _os.listFolder(entry.path, recursive: true).forEach(meet);
    }
    return (files, plain);
  }

  /// Replaces the object at [path] with [body], and gives the new object
  /// [contentType] and [metadata]. It is the one way a body is replaced, so a
  /// body never lands without its sidecar. The call returns only when the new
  /// object is stored to the bucket's [durability]. The folder of [path] is
  /// created first, and the commit flushes its chain last ([_chainOf]).
  ///
  /// The body is either bytes a [_FilledBody] writes into a temp beside
  /// [path], or, for [move], the file of an existing object that is renamed
  /// in. The order is what lets [head] tell old from new after a crash:
  ///
  /// 1. a filled body is written into its temp, its size and modification
  ///    time final before the rename, and holds no key while it fills; its
  ///    flush waits for the sidecar's temp so one call carries both; a moved
  ///    body is not touched, its bytes are not new, and the destination's
  ///    chain is flushed, since the rename removes the source name. Steps
  ///    2 to 5 run in the queue for [path] ([_commitObject]): two writes of
  ///    one key commit one after the other, each whole, and the last to commit
  ///    wins;
  /// 2. a sidecar is committed (temp, one flush that carries the filled
  ///    body's temp too, rename, folder flush) that names the body's identity
  ///    as current and the identity of the body now at [path] as previous,
  ///    with the metadata of each;
  /// 3. the body file is renamed over [path]: the one commit point;
  /// 4. a moved body's source name that is still there and names the moved
  ///    file (a crash had left two names, and a rename between them does
  ///    nothing) is removed, and the folders are flushed, the source's
  ///    included; a different file at the source name is another writer's and
  ///    stays;
  /// 5. when the new object has no metadata and the bucket keeps no
  ///    checksum, the sidecar of [path] is deleted, and the sidecar of a moved
  ///    body's source is deleted unless a different file holds that name.
  ///    Neither needs a flush: with or without the delete, the reader answers
  ///    the same.
  ///
  /// A sidecar is written only when the new object has metadata, when one
  /// exists, which is what a read of the old object needs, or when the bucket
  /// keeps a [checksum], which the sidecar holds.
  ///
  /// A failure before the body rename removes the temps this call made, which
  /// never include a moved body's source, and leaves [path] as it was: its
  /// metadata is still answered, from the previous entry of a sidecar that
  /// was committed or from the old sidecar. A flush that fails is never
  /// retried: the write has failed, and the kernel may have dropped the data
  /// it could not write.
  ///
  /// [holdWhileFilling] holds [path] from the first step: for a body whose
  /// bytes are already in memory, so that its fill is as short as its commit,
  /// and a prefix delete asked for meanwhile cannot remove the folder or the
  /// temp it fills.
  ///
  /// The commit reports the change of stored bytes at [path] right after the
  /// body rename, unless [reportChanges] is false: a path of another host's
  /// is not a key of this backend.
  Future<void> _replaceObject(
    String path,
    _FilledBody body, {
    required String? contentType,
    required Map<String, String> metadata,
    DateTime? agedFrom,
    bool holdWhileFilling = false,
    bool reportChanges = true,
    bool ifAbsent = false,
    String? ifMatch,
  }) {
    Future<void> replace({required bool held}) => _fillAndCommit(
      path,
      body,
      contentType: contentType,
      metadata: metadata,
      agedFrom: agedFrom,
      held: held,
      reportChanges: reportChanges,
      ifAbsent: ifAbsent,
      ifMatch: ifMatch,
    );
    if (holdWhileFilling) return _queue.run(path, () => replace(held: true));
    // A fill that holds no key still starts after what holds the key now: a
    // prefix delete that is running removes the folder and the temp a fill
    // would create inside the tree it is deleting.
    return _queue.run(path, () async {}).then((_) => replace(held: false));
  }

  Future<void> _fillAndCommit(
    String path,
    _FilledBody body, {
    required String? contentType,
    required Map<String, String> metadata,
    DateTime? agedFrom,
    required bool held,
    required bool reportChanges,
    required bool ifAbsent,
    required String? ifMatch,
  }) async {
    // The format mark is durable before the object's first byte: a store that
    // holds an object always holds its mark, and no mark means format 1.
    await _ensureFormatMark();
    if (await _createFolderOf(path)) {
      _forgetStore();
      await _forgetOwnership();
      await _ensureFormatMark();
    }
    final temps = <String>[];
    await _ownership();
    final bodyPath = _tempBeside(path);
    final int? crc;
    // The fill is the long part, and holds no key: another write of the key
    // may commit while this one fills.
    try {
      temps.add(bodyPath);
      // The checksum is only kept in a sidecar, so a body that will have none
      // is not walked for it. A sidecar already at the key is no reason: a
      // new object with no metadata removes it, and the one case that needs a
      // CRC to tell two bodies apart is computed by the commit.
      final wantCrc = checksum || contentType != null || metadata.isNotEmpty;
      crc = await body.fill(bodyPath, wantCrc: wantCrc);
    } catch (error, stack) {
      await _removeTemps(temps);
      Error.throwWithStackTrace(error, stack);
    }
    Future<void> commit() => _commitObject(
      path,
      bodyPath: bodyPath,
      crc: crc,
      temps: temps,
      contentType: contentType,
      metadata: metadata,
      agedFrom: agedFrom,
      reportChanges: reportChanges,
      ifAbsent: ifAbsent,
      ifMatch: ifMatch,
    );
    await (held ? commit() : _queue.run(path, commit));
  }

  /// Creates the folder of [path], and answers whether this call made the
  /// bucket itself: then the store this instance knew is gone, see
  /// [_forgetStore].
  Future<bool> _createFolderOf(String path) async {
    try {
      final created = await _os.createFolder(parentOf(path));
      return created.contains(_baseDir);
    } on FileSystemException catch (error, stack) {
      // A path the system refuses as too long goes up unchanged to the one
      // mapping place in [_writeTyped].
      if (_os.isPathTooLong(error)) Error.throwWithStackTrace(error, stack);
      // The one failure that is a conflict: a name on the way is an object.
      final above = await _objectAbove(_keyOfPath(path));
      if (above == null) Error.throwWithStackTrace(error, stack);
      throw KeyConflictError(_keyOfPath(path), conflictsWith: above);
    }
  }

  /// Steps 2 to 5 of [_replaceObject] for a filled body: the commit of the temp
  /// at [bodyPath] to [path], under the lock file of the key's stripe, which
  /// is held for all of it, so no other instance on the machine commits to the
  /// key meanwhile. A lock that cannot be taken removes the temps and fails
  /// the commit. The caller holds the queue for [path].
  Future<void> _commitObject(
    String path, {
    required String bodyPath,
    required int? crc,
    required List<String> temps,
    required String? contentType,
    required Map<String, String> metadata,
    DateTime? agedFrom,
    required bool reportChanges,
    required bool ifAbsent,
    required String? ifMatch,
  }) async {
    var locked = false;
    try {
      await _underStripes({_stripeOf(_keyOfPath(path))}, () async {
        locked = true;
        await _commitLocked(
          path,
          bodyPath: bodyPath,
          movedFacts: null,
          crc: crc,
          moved: false,
          temps: temps,
          contentType: contentType,
          metadata: metadata,
          reportChanges: reportChanges,
          ifAbsent: ifAbsent,
          ifMatch: ifMatch,
          agedFrom: agedFrom,
        );
      });
    } catch (error, stack) {
      if (!locked) await _removeTemps(temps);
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// The commit of [_commitObject] and [move], run by a caller that holds the
  /// stripe locks of [path] and, for a moved body, of its source. A condition
  /// that does not hold throws [PreconditionFailedError] before anything is
  /// changed, and the temps are removed.
  ///
  /// The body at [bodyPath] is a temp that is whole, or, when [moved], the
  /// file of another object with [movedFacts]. The commit takes a time from
  /// the bucket's clock: a filled body's temp and the sidecar carry it, and a
  /// moved body keeps its own time unless that ties the body it replaces.
  Future<void> _commitLocked(
    String path, {
    required String bodyPath,
    required FileFacts? movedFacts,
    required int? crc,
    required bool moved,
    required List<String> temps,
    required String? contentType,
    required Map<String, String> metadata,
    required bool reportChanges,
    bool ifAbsent = false,
    String? ifMatch,
    DateTime? agedFrom,
    bool sourceHasSidecar = false,
    Carried incomingCarried = Carried.none,
  }) async {
    final folder = parentOf(path);
    final sidecarPath = _sidecarOf(path);
    var committedSidecar = false;
    var sourceHoldsAnother = false;
    // The notices of the keys this commit changes, closed on every path out
    // with what is true by then. The source of a move is unknown from the
    // rename until its name is seen to be gone.
    String? destKey;
    var destBefore = 0;
    var destAfter = 0;
    String? sourceKey;
    final sourceSize = movedFacts?.size ?? 0;
    var sourceAfter = sourceSize;
    var sourceUnknown = false;
    late final FileFacts bodyFacts;
    try {
      // The condition is checked before the clock is touched, under the
      // locks: a change that does not hold takes no time and counts no commit.
      await _checkCondition(path, ifAbsent: ifAbsent, ifMatch: ifMatch);
      // What the key holds now, read before the clock is taken: the replaced
      // file's stat and, when a sidecar exists, the entry it gives.
      final hadSidecar = await _os.fileExists(sidecarPath);
      final oldFacts = await _os.statFile(path);
      final oldRead = oldFacts != null && hadSidecar
          ? await _readEntry(path, oldFacts)
          : null;
      final old = oldRead?.entry ?? SidecarEntry.none;
      // The new object carries only the unknown fields its caller brings: a
      // replace brings none, and a move brings the source's. The replaced
      // object's own fields go with it into `previous`.
      await _countCommit(counts: !keys.isStateKey(_keyOfPath(path)));
      final rev = newRev();
      if (movedFacts != null) {
        bodyFacts = await _offTieBody(bodyPath, movedFacts, oldFacts);
      } else {
        final facts = await _os.statFile(bodyPath);
        if (facts == null) {
          throw FileSystemException('Write temp is gone', bodyPath);
        }
        bodyFacts = await _offTieBody(bodyPath, facts, oldFacts);
      }
      // The rename of a moved body removes the source name, so the destination's
      // chain is on the disk before it: a crash must not lose the only folder
      // the body is in.
      if (moved) await _flushChain(folder);

      if (reportChanges) {
        destKey = _keyOfPath(path);
        destBefore = oldFacts?.size ?? 0;
        destAfter = destBefore;
        _reports.changing(destKey, before: destBefore);
      }
      if (moved) {
        sourceKey = _keyOfPath(bodyPath);
        _reports.changing(sourceKey, before: sourceSize);
      }
      // Every commit writes the sidecar, which holds the rev the etag reads.
      final sidecar = Sidecar(
        current: SidecarEntry(
          contentType: contentType,
          metadata: metadata,
          body: _identityOf(bodyFacts, crc32: crc),
          rev: rev,
          agedFrom: agedFrom?.toUtc(),
          carried: incomingCarried,
        ),
        previous: SidecarEntry(
          contentType: old.contentType,
          metadata: old.metadata,
          body: oldFacts == null
              ? null
              : _identityOf(oldFacts, crc32: _crcIfSame(old, oldFacts)),
          rev: old.rev,
          agedFrom: old.agedFrom,
          carried: old.carried,
        ),
      );
      await _commitSidecar(
        sidecarPath,
        sidecar,
        temps,
        bodyTemp: moved ? null : bodyPath,
        folders: [folder],
      );
      committedSidecar = !hadSidecar;

      try {
        await _os.renameOver(bodyPath, path);
      } on FileSystemException catch (error, stack) {
        // The other failure that is a conflict: the key's path is a folder.
        // Empty folders left by deleted objects are removed and the rename
        // goes once more; a folder that holds an object is a conflict.
        if (!await _os.folderExists(path)) {
          Error.throwWithStackTrace(error, stack);
        }
        final key = _keyOfPath(path);
        final below = await _objectBelow(key);
        if (below != null) {
          if (committedSidecar) {
            try {
              await _os.deleteFile(sidecarPath);
            } on FileSystemException {
              // The conflict is what is reported; a metadata file with no
              // object is ignored and replaced by the next write of the key.
            }
          }
          throw KeyConflictError(key, conflictsWith: below);
        }
        final stopped = await _removeEmptyFolders(
          path,
          lockedStripe: _stripeOf(_keyOfPath(path)),
        );
        if (stopped != null) {
          // The body is not in place, so the sidecar this commit wrote for it
          // is removed, as the conflict above removes it.
          if (committedSidecar) {
            try {
              await _os.deleteFile(sidecarPath);
            } on FileSystemException {
              // The failure reported is the write's; a metadata file with no
              // object is ignored and replaced by the next write of the key.
            }
          }
          throw FileSystemException(
            'A file that is not an object stands in the way of the key',
            stopped,
          );
        }
        await _os.renameOver(bodyPath, path);
      }
      // The commit point has passed: the destination holds the body, and the
      // source name is gone or not, which is found out below.
      destAfter = bodyFacts.size;
      sourceUnknown = moved;
      // A rename between two names of one file does nothing, and a crash can
      // leave a body under both names: the source name that is still there
      // then names the moved file, and is removed. A file there that is not
      // the moved one is another writer's object, and is left alone with its
      // metadata file.
      if (moved && await _os.fileExists(bodyPath)) {
        if (await _namesOneFile(bodyPath, path)) {
          await _os.deleteFile(bodyPath);
          sourceAfter = 0;
          sourceUnknown = false;
        } else {
          sourceHoldsAnother = true;
        }
      } else if (moved) {
        sourceAfter = 0;
        sourceUnknown = false;
      }
      // The source's folder alone may be gone: another instance removes an
      // empty folder when it deletes its last object. Only that one is
      // checked; a folder of the chain that is gone fails the commit.
      final chain = _chainOf(folder);
      final sourceFolder = moved ? parentOf(bodyPath) : null;
      await _os.flush(
        files: const [],
        folders: [
          ...chain,
          if (sourceFolder != null &&
              !chain.contains(sourceFolder) &&
              await _os.folderExists(sourceFolder))
            sourceFolder,
        ],
        level: durability,
      );
    } catch (error, stack) {
      await _removeTemps(temps);
      Error.throwWithStackTrace(error, stack);
    } finally {
      if (destKey != null) {
        _reports.changed(destKey, before: destBefore, after: destAfter);
      }
      if (sourceKey != null) {
        if (sourceUnknown) {
          _reports.unknown(sourceKey);
        } else {
          _reports.changed(sourceKey, before: sourceSize, after: sourceAfter);
        }
      }
    }
    if (moved && !sourceHoldsAnother) {
      final sourceSidecar = _sidecarOf(bodyPath);
      if (await _os.fileExists(sourceSidecar)) {
        await _os.deleteFile(sourceSidecar);
      }
    }
  }

  /// The etag of the object at [path], or null when there is none: the
  /// modification times of its body and of its metadata file. Inside the
  /// stripe lock of the key it is exact. Outside it, a commit in flight may
  /// show the body of one commit with the metadata file of the next, which no
  /// commit leaves: a check that reads it fails, and the check under the lock
  /// decides.
  Future<String?> _etagAt(String path) async {
    final body = await _os.statFile(path);
    if (body == null) return null;
    final (:entry, :sidecarModified, carried: _) = await _readEntry(path, body);
    return _etagOf(body, entry, sidecarModified);
  }

  /// The etag of the body [body] read with the [entry] its sidecar gave it.
  String _etagOf(FileFacts body, SidecarEntry entry, int? sidecarModified) =>
      fileSystemEtag(
        bodyModified: body.modified.microsecondsSinceEpoch,
        sidecarModified: sidecarModified,
        size: body.size,
        entry: entry,
      );

  /// Throws [PreconditionFailedError] unless the object at [path] meets the
  /// condition: no object for [ifAbsent], the etag [ifMatch] for that. A
  /// call with neither does nothing and touches no file. It changes nothing.
  Future<void> _checkCondition(
    String path, {
    required bool ifAbsent,
    required String? ifMatch,
  }) async {
    if (!ifAbsent && ifMatch == null) return;
    final actual = await _etagAt(path);
    if (ifAbsent ? actual == null : actual == ifMatch) return;
    throw PreconditionFailedError(
      _keyOfPath(path),
      expected: ifMatch,
      actual: actual,
    );
  }

  /// Whether the two existing paths name one file. A failure to tell (a path
  /// that vanished meanwhile) answers false: nothing is then assumed.
  Future<bool> _namesOneFile(String pathA, String pathB) async {
    try {
      return await _os.sameFile(pathA, pathB);
    } on FileSystemException {
      return false;
    }
  }

  /// Writes [sidecar] to [sidecarPath] the way a body is written: a temp,
  /// flushed, renamed over, and [folders] flushed: the leaf for a body's
  /// commit, the chain for a metadata change. The temp joins [temps] so
  /// a failure can remove it. When [bodyTemp] is given it is flushed in the
  /// same call as the sidecar's temp.
  Future<void> _commitSidecar(
    String sidecarPath,
    Sidecar sidecar,
    List<String> temps, {
    String? bodyTemp,
    required List<String> folders,
  }) async {
    await _ownership();
    final temp = _tempBeside(sidecarPath);
    temps.add(temp);
    await _os.writeFile(temp, Uint8List.fromList(sidecar.encode()));
    // The body temp and the sidecar temp must both be on disk before either
    // rename publishes them; one flush carries both so Windows spends one
    // device flush on the pair.
    await _os.flush(
      files: [if (bodyTemp != null) bodyTemp, temp],
      folders: const [],
      level: durability,
    );
    await _os.renameOver(temp, sidecarPath);
    await _os.flush(files: const [], folders: folders, level: durability);
  }

  Future<void> _removeTemps(List<String> temps) async {
    for (final temp in temps) {
      try {
        await _os.deleteFile(temp);
      } on FileSystemException {
        // The failure being reported is the write's; a temp that cannot be
        // removed now is removed by the sweep at the next open.
      }
    }
  }

  BodyIdentity _identityOf(FileFacts facts, {int? crc32}) => BodyIdentity(
    size: facts.size,
    modified: facts.modified.microsecondsSinceEpoch,
    crc32: crc32,
  );

  /// The CRC-32 the committed bytes of [entry]'s body have, whatever time the
  /// disk now gives that body. It answers "which checksum did the commit that
  /// wrote this entry record?", so a commit that walks no bytes carries it, and
  /// the read rule checks against it. Compare [_crcIfSame], which answers a
  /// different question.
  int? _committedCrc(SidecarEntry entry) => entry.body?.crc32;

  /// The CRC-32 of the file on disk now, when the entry names the body with
  /// [facts] by its size and time, which needs no read of the bytes. Null when
  /// the entry names another body. Compare [_committedCrc], which answers
  /// which checksum was committed, whatever the body's time.
  int? _crcIfSame(SidecarEntry entry, FileFacts facts) {
    final body = entry.body;
    if (body == null) return null;
    return body.matches(facts.size, facts.modified.microsecondsSinceEpoch)
        ? body.crc32
        : null;
  }

  /// Whether two stats are of one body: every commit gives its body a
  /// modification time no other commit of the bucket has.
  bool _sameBody(FileFacts a, FileFacts b) =>
      a.size == b.size &&
      a.modified.microsecondsSinceEpoch == b.modified.microsecondsSinceEpoch;

  /// How far the temp body's time is moved to leave the time of the body it
  /// replaces, shortest first: a microsecond disk keeps the first step, a disk
  /// of whole seconds the third.
  static const List<Duration> _tieSteps = [
    Duration(microseconds: 1),
    Duration(milliseconds: 1),
    Duration(seconds: 1),
    Duration(seconds: 2),
  ];

  /// The facts of the body at [bodyPath], a temp or a moved file, moved to a
  /// time the replaced body [replaced] does not have when the two tie by size
  /// and time. The sidecar of a commit names both generations, and a tie would
  /// let a read name the old bytes with the new rev. A filesystem that keeps no
  /// distinct time fails the commit, before the sidecar is committed.
  Future<FileFacts> _offTieBody(
    String bodyPath,
    FileFacts facts,
    FileFacts? replaced,
  ) async {
    if (replaced == null || !_sameBody(facts, replaced)) return facts;
    for (final step in _tieSteps) {
      await _os.setModified(bodyPath, facts.modified.add(step));
      final moved = await _os.statFile(bodyPath);
      if (moved == null) {
        throw FileSystemException('Write temp is gone', bodyPath);
      }
      if (!_sameBody(moved, replaced)) return moved;
    }
    throw FileSystemException(
      'The filesystem cannot record distinct modification times',
      bodyPath,
    );
  }

  // ── Write ──

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    checkConditionsExclusive(options);
    final file = _file(key);

    // The caller's stream is not the store: what it throws reaches the
    // caller as it is, even when it is a FileSystemException of the
    // caller's own, so it crosses the write wrapper inside a carrier.
    final source = byteStream.transform(
      StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleError: (error, stack, sink) =>
            sink.addError(_CallerStreamFailure(error, stack), stack),
      ),
    );
    try {
      await _writing(key, () async {
        // Fails fast when the condition already does not hold, before any
        // byte is read from the stream. It decides nothing: the check at the
        // commit is the one that counts.
        await _readingPair(
          key,
          () => _checkCondition(
            file,
            ifAbsent: options.ifAbsent,
            ifMatch: options.ifMatch,
          ),
          ifAbsent: () {},
        );
        await _ensureBackupAttribute();
        // A stream that errors (or a crash) must never leave a readable
        // partial object at the key — a torn cache fill or interrupted
        // upload would otherwise be served as complete.
        await _replaceObject(
          file,
          _FilledBody((temp, {required wantCrc}) async {
            final sink = await _os.openWrite(temp);
            final crc = wantCrc ? Crc32() : null;
            var bytesWritten = 0;
            try {
              await for (final chunk in source) {
                sink.add(chunk);
                crc?.add(chunk);
                bytesWritten += chunk.length;
                options.onProgress?.call(bytesWritten, null);
              }
              await sink.close();
            } catch (error, stack) {
              try {
                await sink.close();
              } on FileSystemException {
                // The sink may already be broken; removing the temp is what
                // matters.
              }
              Error.throwWithStackTrace(error, stack);
            }
            return crc?.value;
          }),
          contentType: options.contentType,
          metadata: options.metadata,
          agedFrom: options.agedFrom,
          ifAbsent: options.ifAbsent,
          ifMatch: options.ifMatch,
        );
      });
    } on _CallerStreamFailure catch (failure) {
      Error.throwWithStackTrace(failure.error, failure.stack);
    }
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    checkConditionsExclusive(options);
    final file = _file(key);
    await _writing(key, () async {
      await _readingPair(
        key,
        () => _checkCondition(
          file,
          ifAbsent: options.ifAbsent,
          ifMatch: options.ifMatch,
        ),
        ifAbsent: () {},
      );
      await _ensureBackupAttribute();
      await _replaceObject(
        file,
        _FilledBody((temp, {required wantCrc}) async {
          await _os.writeFile(temp, bytes);
          return wantCrc ? Crc32.of(bytes) : null;
        }),
        contentType: options.contentType,
        metadata: options.metadata,
        agedFrom: options.agedFrom,
        holdWhileFilling: true,
        ifAbsent: options.ifAbsent,
        ifMatch: options.ifMatch,
      );
    });
  }

  // ── Read ──

  @override
  Stream<List<int>> readStream(String key) {
    return _readStream(key, _openingForStream());
  }

  /// Starts the opening step before a stream-returning operation returns. A
  /// disposed backend answers null, and the stream reports the error when it
  /// is listened to.
  Future<void>? _openingForStream() {
    try {
      checkNotDisposed();
      return _startOpening();
    } catch (_) {
      return null;
    }
  }

  Stream<List<int>> _readStream(String key, Future<void>? ready) async* {
    checkNotDisposed();
    if (ready != null) await ready;
    final file = _file(key);
    if (!await _reading(key, () => _os.fileExists(file))) {
      throw ObjectNotFoundError(key);
    }
    final kept = verifyReads ? await _reading(key, () => _keptCrc(file)) : null;
    if (kept == null) {
      yield* _readingStream(key, _os.openRead(file));
      return;
    }
    // The bytes go to the caller as they are read; the check comes when the
    // stream ends, and the end is then the error.
    final crc = Crc32();
    await for (final chunk in _readingStream(key, _os.openRead(file))) {
      crc.add(chunk);
      yield chunk;
    }
    await _checkRead(key, file, kept, crc.value);
  }

  @override
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    final path = _file(key);
    final kept = verifyReads ? await _reading(key, () => _keptCrc(path)) : null;
    final bytes = await _reading(key, () async {
      try {
        return await _os.readFile(path);
      } on FileSystemException catch (error, stack) {
        // Subtype varies by substrate (PathNotFoundException on the real
        // filesystem, base FileSystemException on dart:io-compatible
        // fakes) — decide not-found by existence, then rethrow.
        if (!await _os.fileExists(path)) throw ObjectNotFoundError(key);
        Error.throwWithStackTrace(error, stack);
      }
    });
    if (kept != null) await _checkRead(key, path, kept, Crc32.of(bytes));
    return bytes;
  }

  /// The body at [path] as it is now and the checksum kept with it; null when
  /// there is no body or no checksum for it. Taken before a read, so the read
  /// can tell a body that was replaced meanwhile from a damaged one.
  Future<({FileFacts facts, List<({int size, int crc})> crcs})?> _keptCrc(
    String path,
  ) async {
    final facts = await _os.statFile(path);
    if (facts == null) return null;
    final crcs = await _committedCrcsAt(path);
    return crcs.isEmpty ? null : (facts: facts, crcs: crcs);
  }

  /// The CRC-32s the sidecar at [path] commits for its bodies: the current
  /// body's and, when a replace was prepared, the previous body's, each with
  /// the size that body had. Read from the sidecar alone, whatever time either
  /// body has now; a body without a checksum adds none.
  Future<List<({int size, int crc})>> _committedCrcsAt(String path) async {
    final sidecarPath = _sidecarOf(path);
    if (!await _os.fileExists(sidecarPath)) return const [];
    final Sidecar? sidecar;
    try {
      sidecar = Sidecar.parse(await _os.readFile(sidecarPath));
    } on FileSystemException {
      return const [];
    }
    if (sidecar == null) return const [];
    return [
      for (final body in [sidecar.current.body, sidecar.previous?.body])
        if (body case BodyIdentity(:final size, crc32: final crc?))
          (size: size, crc: crc),
    ];
  }

  /// Whether the committed [crcs] name a body of [size] whose CRC-32 is
  /// [actual].
  static bool _namedBy(
    List<({int size, int crc})> crcs,
    int size,
    int actual,
  ) => crcs.any((c) => c.size == size && c.crc == actual);

  /// Throws [CorruptedObjectError] when the bytes of a whole read, whose CRC-32
  /// is [actual], are not the body that [kept] names. A body that is gone or
  /// has another identity now was replaced while it was read: the reader got
  /// a whole body, so the read stands.
  Future<void> _checkRead(
    String key,
    String path,
    ({FileFacts facts, List<({int size, int crc})> crcs}) kept,
    int actual,
  ) async {
    if (_namedBy(kept.crcs, kept.facts.size, actual)) return;
    final now = await _reading(key, () => _os.statFile(path));
    if (now == null || !_sameBody(now, kept.facts)) return;
    throw CorruptedObjectError(
      key,
      cause: _mismatch(kept.facts.size, actual, kept.crcs),
    );
  }

  static String _mismatch(
    int size,
    int actual,
    List<({int size, int crc})> crcs,
  ) {
    final sized = crcs.where((c) => c.size == size);
    if (sized.isEmpty) {
      return 'the stored bytes are $size bytes, the size of none of the bodies '
          'whose checksums are kept with the object';
    }
    return 'the stored bytes have CRC-32 ${Crc32.text(actual)}, but the checksum '
        'kept with the object is ${Crc32.text(sized.first.crc)}';
  }

  /// How many times [verify] starts over when the object is replaced while it
  /// is read.
  static const int _verifyAttempts = 4;

  @override
  Future<VerifyOutcome> verify(String key) async {
    checkNotDisposed();
    final path = _file(key);
    return _reading(
      key,
      () => _readingPair(
        key,
        () => _verifyRounds(key, path),
        ifAbsent: () => throw ObjectNotFoundError(key),
      ),
    );
  }

  /// The checks of [verify] without the key's stripe lock: a body replaced
  /// during a check starts the check again, a bounded number of times. Past
  /// them it signals [_Contended], and [verify] checks under the stripe.
  Future<VerifyOutcome> _verifyRounds(String key, String path) async {
    for (var attempt = 0; attempt < _verifyAttempts; attempt++) {
      final facts = await _os.statFile(path);
      if (facts == null) throw ObjectNotFoundError(key);
      final crcs = await _committedCrcsAt(path);
      if (crcs.isEmpty) {
        // A body replaced since the stat has an entry this stat does not
        // match, which must not read as a missing checksum.
        final now = await _os.statFile(path);
        if (now == null) throw ObjectNotFoundError(key);
        if (_sameBody(now, facts)) return VerifyOutcome.noChecksum;
        continue;
      }
      final int actual;
      try {
        actual = await _crcOf(path);
      } on FileSystemException catch (error, stack) {
        if (!await _os.fileExists(path)) throw ObjectNotFoundError(key);
        Error.throwWithStackTrace(error, stack);
      }
      if (_namedBy(crcs, facts.size, actual)) return VerifyOutcome.verified;
      final now = await _os.statFile(path);
      if (now == null) throw ObjectNotFoundError(key);
      if (_sameBody(now, facts)) {
        throw CorruptedObjectError(
          key,
          cause: _mismatch(facts.size, actual, crcs),
        );
      }
    }
    throw _Contended(
      key,
      'the object was replaced during each of $_verifyAttempts checks',
    );
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    return _reading(key, () async {
      try {
        return await _os.readFileRange(
          _file(key),
          start: start,
          length: length,
        );
      } on FileSystemException catch (error, stack) {
        // Same substrate-varying subtype as in read() — decide by existence.
        if (!await _os.fileExists(_file(key))) throw ObjectNotFoundError(key);
        Error.throwWithStackTrace(error, stack);
      }
    });
  }

  // ── Metadata ──

  @override
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    return _reading(
      key,
      () => _readingPair(key, () => _headRounds(key), ifAbsent: () => null),
    );
  }

  /// The information of [key] read in rounds without its stripe lock. The body
  /// is statted again after the sidecar is read: a body replaced in between is
  /// read again from its new stat, a bounded number of rounds, and a body that
  /// is gone answers null. Past the rounds it signals [_Contended], and [head]
  /// reads under the stripe.
  Future<ObjectInfo?> _headRounds(String key) async {
    final path = _file(key);
    final stat = await _os.statFile(path);
    if (stat == null) return null;
    var facts = stat;
    for (var round = 1; ; round++) {
      final info = await _infoOf(key, path, facts);
      final again = await _os.statFile(path);
      if (again == null) return null;
      if (_sameBody(facts, again)) return info;
      if (round == _weakRounds) {
        throw _Contended(
          key,
          'the body changed in each of $_weakRounds reads of its facts',
        );
      }
      facts = again;
    }
  }

  /// The information of one entry of a listing: null when it cannot be read,
  /// so one unreadable sidecar leaves its entry without information and the
  /// rest of the page whole. `head` of the key reports the failure.
  Future<ObjectInfo?> _listedInfo(
    String key,
    String path,
    FileFacts stat, {
    required bool? sidecarListed,
  }) async {
    try {
      return await _infoOf(key, path, stat, sidecarListed: sidecarListed);
    } on _Contended {
      // A listing holds no stripe. The entry is read again under the key's
      // stripe, from the body's facts taken there, so the listing never
      // reports an entry it could read as one without its information. An
      // error of that read is the listing's error.
      return _underStripes({_stripeOf(key)}, () async {
        final now = await _os.statFile(path);
        if (now == null) return null;
        return _infoOf(key, path, now, sidecarListed: sidecarListed);
      });
    } on StorageError {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  /// What `head` answers for the object [key] at [path] whose body is [stat]:
  /// one sidecar read. [sidecarListed] is as [_readEntry] takes it.
  Future<ObjectInfo> _infoOf(
    String key,
    String path,
    FileFacts stat, {
    bool? sidecarListed,
  }) async {
    final (:entry, :sidecarModified, carried: _) = await _readEntry(
      path,
      stat,
      sidecarListed: sidecarListed,
    );
    return ObjectInfo(
      key: key,
      size: stat.size,
      storedBytes: stat.size,
      contentType: entry.contentType,
      metadata: entry.metadata,
      lastModified: stat.modified.toUtc(),
      encrypted: false,
      etag: _etagOf(stat, entry, sidecarModified),
      agedFrom: entry.agedFrom,
    );
  }

  @override
  Future<bool> exists(String key) async {
    checkNotDisposed();
    return _reading(key, () => _os.fileExists(_file(key)));
  }

  // ── Delete ──

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    checkNotDisposed();
    final file = _file(key);
    await _writing(
      key,
      () => _queue.run(
        file,
        // A bucket whose folder is missing holds no object: nothing to
        // delete, and an etag asked for is not there.
        () => _underStripes(
          [_stripeOf(key)],
          ifAbsent: () {
            if (ifMatch != null) {
              throw PreconditionFailedError(key, expected: ifMatch);
            }
          },
          () async {
            await _checkCondition(file, ifAbsent: false, ifMatch: ifMatch);
            final sidecar = _sidecarOf(file);
            // The body goes first and is flushed before the sidecar: a sidecar
            // without a body is ignored, while a body without its sidecar would be
            // an object that lost its metadata. Without the flushes a returned
            // delete can come back after a power cut.
            final facts = await _os.statFile(file);
            if (facts != null) {
              await _countCommit(counts: !keys.isStateKey(key));
              _reports.changing(key, before: facts.size);
              var after = facts.size;
              try {
                await _os.deleteFile(file);
                after = 0;
                await _flushFolders({parentOf(file)});
              } finally {
                _reports.changed(key, before: facts.size, after: after);
              }
            }
            if (await _os.fileExists(sidecar)) {
              await _os.deleteFile(sidecar);
              await _flushFolders({parentOf(sidecar)});
            }
          },
        ),
      ),
    );
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    keys.validateBackendPrefix(prefix);
    // Holds every path under the prefix, so a commit of one lands before the
    // delete starts or after it ends, never between its sidecar and its
    // rename; and every stripe, so no other instance commits meanwhile.
    await _writing(
      prefix,
      () => _queue.runPrefix(
        _queuePrefixOf(prefix),
        () => _underStripes(
          [for (var i = 0; i < _stripeCount; i++) i],
          ifAbsent: () {},
          () async {
            // Before the work and after it: a count that began in between is
            // spoiled by the second, also when the work fails part way.
            _reports.unknown(prefix);
            try {
              await _countCommit();
              await _deletePrefix(prefix);
            } finally {
              _reports.unknown(prefix);
            }
          },
        ),
      ),
    );
  }

  /// Removes every object and the reserved space, strangers included, except
  /// the lock files and the owners folder that live instances hold; the commit
  /// counter is kept and counts this clear. Leaves the bucket at this build's
  /// format mark. A volume that cannot
  /// be removed stays and is named in one [VolumeInUseError] after everything
  /// else is gone. A store whose format mark is newer than this build is
  /// refused with [IncompatibleStoreError] before anything changes: this build
  /// does not know what a newer major keeps in the reserved folder, so it would
  /// leave those files beside its own mark.
  @override
  Future<void> clear() async {
    checkNotDisposed();
    if (!await _os.folderExists(_baseDir)) return;
    await _startOpening();
    // The mark goes with the reserved space; its minor is read first, so the
    // clear keeps a minor a later build wrote.
    final storedMinor = (await readFileSystemFormatMark(
      _os,
      _reservedFolder,
    )).minor;
    final refused = <String>[];
    for (final key in await _volumeKeys('')) {
      try {
        await _volumeDelete(key);
      } on VolumeInUseError catch (error) {
        refused.addAll(error.keys);
      }
    }
    await _writeTyped('', () async {
      _reports.unknown('');
      try {
        await _queue.runPrefix(
          '$_baseDir/',
          () => _underStripes(
            [for (var i = 0; i <= _stripeCount; i++) i],
            ifAbsent: () {},
            () async {
              await _deletePrefix('');
              await _os.clearingReserved(() => _clearReserved(refused));
              await _countCommit();
            },
          ),
        );
      } finally {
        _reports.unknown('');
      }
    });
    _forgetStore();
    if (await _os.folderExists(_baseDir)) {
      if (!await _os.folderExists(_reservedFolder)) {
        await _os.createFolder(_reservedFolder);
      }
      await _ownership();
      final minor = storedMinor > _markMinor ? storedMinor : _markMinor;
      await _writeTyped(
        '',
        () => writeFileSystemFormatMark(
          _os,
          _reservedFolder,
          version: fileSystemFormatVersion,
          born: fileSystemFormatVersion,
          tempName: _tempName(),
          minor: minor,
          durability: durability,
        ),
      );
      _formatMarked = true;
      _storeMinor = minor;
      _storeBorn = fileSystemFormatVersion;
      _storeCarried = Carried.none;
    }
    if (refused.isNotEmpty) throw VolumeInUseError(refused);
  }

  /// Removes everything in the reserved folder except the lock files and the
  /// owners folder, which live instances hold, and the commit counter, which
  /// the clear raises instead, keeping the folders of refused volumes.
  Future<void> _clearReserved(List<String> refused) async {
    if (!await _os.folderExists(_reservedFolder)) return;
    final changed = <String>{};
    final kept = {for (final key in refused) _volumeFolder(key)};
    final files = <String>[];
    await for (final entry in _os.listFolder(
      _reservedFolder,
      recursive: false,
    )) {
      final name = nameOf(entry.path);
      if (name == 'locks' || name == _ownersFolderName || name == _clockName) {
        continue;
      }
      if (entry.isFile) {
        files.add(entry.path);
      } else if (name == _volumesFolderName && kept.isNotEmpty) {
        await _pruneVolumeFolder(entry.path, kept, changed);
      } else {
        await _deleteSubtree(entry.path, changed);
      }
    }
    await _deleteFiles(files);
    await _flushFolders(changed);
  }

  /// Removes what is under [folder] except the [keep] paths and what lies
  /// inside them.
  Future<void> _pruneVolumeFolder(
    String folder,
    Set<String> keep,
    Set<String> changed,
  ) async {
    final entries = <FolderEntry>[];
    try {
      await for (final entry in _os.listFolder(folder, recursive: false)) {
        entries.add(entry);
      }
    } on FileSystemException catch (error, stack) {
      if (!await _os.folderExists(folder)) return;
      Error.throwWithStackTrace(error, stack);
    }
    for (final entry in entries) {
      if (keep.any((k) => entry.path == k || entry.path.startsWith('$k/'))) {
        continue;
      }
      if (!entry.isFile && keep.any((k) => k.startsWith('${entry.path}/'))) {
        await _pruneVolumeFolder(entry.path, keep, changed);
        continue;
      }
      if (entry.isFile) {
        try {
          await _os.deleteFile(entry.path);
          changed.add(parentOf(entry.path));
        } on FileSystemException {
          // Left for the sweep if it cannot be removed.
        }
      } else {
        await _deleteSubtree(entry.path, changed);
      }
    }
  }

  Future<void> _deletePrefix(String prefix) async {
    // Empty prefix = clear everything — but delete the CHILDREN, never
    // the base directory itself: the root carries OS attributes (the
    // backup exclusion) that a delete-and-recreate would silently lose.
    // Each folder that lost an entry is flushed once, after every delete,
    // so a returned delete cannot come back after a power cut.
    // Loose files go through [_deleteFiles], which keeps a body from losing
    // its sidecar before the body itself is gone.
    final changed = <String>{};
    if (prefix.isEmpty) {
      if (await _os.folderExists(_baseDir)) {
        // The folder of cellar's own files stays: a lock file that is deleted
        // while another instance holds it open would exclude nobody.
        final entries = [
          await for (final entry in _os.listFolder(_baseDir, recursive: false))
            if (!_isReservedName(entry.path) && _isKeyName(entry)) entry,
        ];
        await _deleteFiles([
          for (final entry in entries)
            if (entry.isFile) entry.path,
        ]);
        for (final entry in entries) {
          if (!entry.isFile) await _deleteSubtree(entry.path, changed);
        }
      }
      await _flushFolders(changed);
      return;
    }
    // '/'-terminated prefixes map exactly to a directory subtree —
    // recursive delete fast path.
    if (prefix.endsWith('/')) {
      await _deleteSubtree(
        _folderOfNames(fsnames.pathOf(prefix.substring(0, prefix.length - 1))),
        changed,
      );
      await _flushFolders(changed);
      return;
    }
    // Bare prefix — RAW semantics: the object at `prefix` itself, the
    // subtree under `prefix/`, and every sibling entry sharing the
    // partial segment (photos → photos_old/, photos2, photos2.meta.json).
    final cut = prefix.lastIndexOf('/') + 1;
    final startNames = cut == 0
        ? const <String>[]
        : fsnames.pathOf(prefix.substring(0, cut - 1));
    final parent = _folderOfNames(startNames);
    if (!await _os.folderExists(parent)) return;
    final partial = prefix.substring(cut);
    final listed = [
      await for (final entry in _os.listFolder(parent, recursive: false)) entry,
    ];
    final entries = [
      for (final entry in listed)
        if (_entryMatches(entry, startNames, prefix, partial)) entry,
    ];
    await _deleteFiles([
      for (final entry in entries)
        if (entry.isFile) entry.path,
      ...await _pieceFilesUnder(prefix, startNames, listed),
    ]);
    for (final entry in entries) {
      if (!entry.isFile) await _deleteSubtree(entry.path, changed);
    }
    await _flushFolders(changed);
  }

  /// Whether the entry [entry] of the folder [startNames] is reached as a whole by
  /// the bare prefix [prefix]: a file whose key starts with [prefix], or a
  /// folder whose decoded segment starts with [partial]. A split piece is never
  /// reached as a whole: its keys decide, in [_pieceFilesUnder].
  bool _entryMatches(
    FolderEntry entry,
    List<String> startNames,
    String prefix,
    String partial,
  ) {
    final name = nameOf(entry.path);
    if (startNames.isEmpty && name == keys.reservedFolderName) return false;
    if (entry.isFile) {
      final key = _keyOfFileName(name, startNames);
      return key != null && key.startsWith(prefix);
    }
    if (fsnames.isSplitPiece(name)) return false;
    final segment = fsnames.segmentOf([name]);
    return segment != null && segment.startsWith(partial);
  }

  /// Whether the entry of the top folder is a key's name or a split piece, the
  /// entries an empty prefix clears. A stranger's name is left alone.
  bool _isKeyName(FolderEntry entry) {
    final name = nameOf(entry.path);
    if (entry.isFile) return _keyOfFileName(name, const []) != null;
    return fsnames.isSplitPiece(name) || fsnames.segmentOf([name]) != null;
  }

  /// The key a file of the folder [dirNames] belongs to, from its own name. A
  /// sidecar, a write temp and a tombstone belong to the key of their body, so
  /// their marker comes off the name before it is decoded. Null when no key
  /// owns the file.
  String? _keyOfFileName(String name, List<String> dirNames) {
    var body = name;
    if (body.endsWith(keys.sidecarSuffix)) {
      body = body.substring(0, body.length - keys.sidecarSuffix.length);
    } else {
      for (final marker in [writeTempSuffix, tombstoneSuffix]) {
        final at = body.indexOf(marker);
        if (at >= 0) {
          body = body.substring(0, at);
          break;
        }
      }
    }
    if (body.isEmpty) return null;
    return fsnames.keyOf([...dirNames, body]);
  }

  /// The body and sidecar paths of the keys [prefix] reaches through a split
  /// piece folder among [listed]: a piece's folder can hold other keys, so only
  /// the keys the walk finds are removed, never the folder whole.
  Future<List<String>> _pieceFilesUnder(
    String prefix,
    List<String> startNames,
    List<FolderEntry> listed,
  ) async {
    final pieces = {
      for (final entry in listed)
        if (!entry.isFile && fsnames.isSplitPiece(nameOf(entry.path)))
          nameOf(entry.path),
    };
    if (pieces.isEmpty) return const [];
    final files = <String>[];
    await for (final walked in _walkKeys(prefix)) {
      final names = fsnames.pathOf(walked.key);
      if (names.length <= startNames.length ||
          !pieces.contains(names[startNames.length])) {
        continue;
      }
      final body = _file(walked.key);
      files.add(body);
      final sidecar = _sidecarOf(body);
      if (await _os.fileExists(sidecar)) files.add(sidecar);
    }
    return files;
  }

  /// The path a queued operation on [prefix] is queued under: the folder of the
  /// prefix's full segments, so every key the prefix reaches is under it. The
  /// last partial segment is matched on decoded keys, so it cannot narrow the
  /// path.
  String _queuePrefixOf(String prefix) {
    final cut = prefix.lastIndexOf('/') + 1;
    if (cut == 0) return '$_baseDir/';
    return '${_pathOfNames(fsnames.pathOf(prefix.substring(0, cut - 1)))}/';
  }

  /// Deletes [files] in two phases, each ending with one flush of every
  /// folder it removed from: first every file that is not a sidecar, then
  /// the sidecars. A power cut then never keeps a sidecar's removal and
  /// loses its body's, which would leave an object that lost its metadata,
  /// and the cost is two flushes per folder, however many files there are.
  /// A write temp that refuses to go stays, since it is not an object.
  Future<void> _deleteFiles(List<String> files) async {
    final sidecars = {
      for (final file in files)
        if (file.endsWith(keys.sidecarSuffix)) file,
    };
    for (final phase in [
      [
        for (final file in files)
          if (!sidecars.contains(file)) file,
      ],
      sidecars.toList(),
    ]) {
      for (final file in phase) {
        try {
          await _os.deleteFile(file);
        } on FileSystemException catch (error, stack) {
          // A write temp is no object, and one that cannot be deleted is in
          // use (Windows refuses a file its writer has open): it is left to
          // its writer, which commits after this delete or removes it, and
          // to the sweep of old temps at open when the writer died.
          if (!_isWriteTemp(file)) Error.throwWithStackTrace(error, stack);
        }
      }
      await _flushFolders({for (final file in phase) parentOf(file)});
    }
  }

  /// Recursive directory delete honoring Windows tombstones: try the fast
  /// whole-tree delete; when held files block it (Windows), fall back to
  /// per-file safe deletes, and an rmdir whose failure is ignored. Adds [dir]'s parent to
  /// [changed]; the folders that lost a file in the fallback are flushed by
  /// [_deleteFiles].
  Future<void> _deleteSubtree(String dir, Set<String> changed) async {
    if (!await _os.folderExists(dir)) return;
    final parent = parentOf(
      dir.endsWith('/') ? dir.substring(0, dir.length - 1) : dir,
    );
    changed.add(parent);
    try {
      await _os.deleteFolder(dir, recursive: true);
      return;
    } on FileSystemException {
      // Fall through to per-file deletion with tombstone fallback.
    }
    await _deleteFiles([
      await for (final entry in _os.listFolder(dir, recursive: true))
        if (entry.isFile) entry.path,
    ]);
    try {
      await _os.deleteFolder(dir, recursive: true);
    } on FileSystemException {
      // Some files may have been tombstoned and still hold the dir open.
      // Sweep will pick them up later.
    }
  }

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
  /// batches, and no sidecar is read; with `withInfo`, each entry also reads
  /// its sidecar once, in the same batch. The memory is the names of one folder
  /// for each level of depth the walk is in: a single folder that holds a very
  /// large number of objects is held as that many names while it is walked.
  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    checkNotDisposed();
    keys.validateBackendPrefix(prefix);
    validatePageLimit(limit);
    final after = _cursorKey(cursor, prefix);
    return _reading(prefix, () async {
      final keys = <_WalkKey>[];
      var more = false;
      await for (final walked in _walkKeys(prefix, after: after)) {
        if (keys.length == limit) {
          more = true;
          break;
        }
        keys.add(walked);
      }
      final entries = await _entriesOf(keys, withInfo: withInfo);
      return ListPage(
        entries: entries,
        cursor: more ? '$_cursorTag${keys.last.key}' : null,
      );
    });
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    keys.validateBackendPrefix(prefix);
    return _walkEntries(prefix, withInfo: withInfo, ready: _openingForStream());
  }

  /// The entries of a walk: each folder is listed once as [_walkKeys] goes,
  /// and the entries are read in batches of [_batch] ahead of the caller, so
  /// an entry may describe an object removed after the caller paused. Nothing
  /// but the names of the folder being walked is held.
  Stream<ObjectEntry> _walkEntries(
    String prefix, {
    required bool withInfo,
    required Future<void>? ready,
  }) async* {
    checkNotDisposed();
    if (ready != null) await ready;
    var pending = <_WalkKey>[];
    await for (final walked in _walkKeys(prefix)) {
      pending.add(walked);
      if (pending.length < _batch) continue;
      final batch = pending;
      pending = <_WalkKey>[];
      final entries = await _reading(
        prefix,
        () => _entriesOf(batch, withInfo: withInfo),
      );
      for (final entry in entries) {
        yield entry;
      }
    }
    if (pending.isEmpty) return;
    final entries = await _reading(
      prefix,
      () => _entriesOf(pending, withInfo: withInfo),
    );
    for (final entry in entries) {
      yield entry;
    }
  }

  /// The entries of [keys], in order: each body's facts and, with [withInfo],
  /// its information, read in batches of [_batch]. A key whose body is gone
  /// is left out.
  Future<List<ObjectEntry>> _entriesOf(
    List<_WalkKey> keys, {
    required bool withInfo,
  }) async {
    final entries = <ObjectEntry>[];
    for (var i = 0; i < keys.length; i += _batch) {
      final batch = keys.skip(i).take(_batch).toList();
      final facts = await Future.wait([
        for (final walked in batch) _os.statFile(_file(walked.key)),
      ]);
      final infos = await Future.wait<ObjectInfo?>([
        for (var j = 0; j < batch.length; j++)
          if (withInfo && facts[j] != null)
            _listedInfo(
              batch[j].key,
              _file(batch[j].key),
              facts[j]!,
              sidecarListed: batch[j].sidecar,
            )
          else
            Future<ObjectInfo?>.value(null),
      ]);
      for (var j = 0; j < batch.length; j++) {
        final fact = facts[j];
        if (fact == null) continue; // deleted since the walk saw it
        entries.add(
          ObjectEntry(
            key: batch[j].key,
            storedBytes: fact.size,
            lastModified: fact.modified.toUtc(),
            info: withInfo ? infos[j] : null,
          ),
        );
      }
    }
    return entries;
  }

  /// Entries read at once when a listing asks the disk about many objects:
  /// each one holds at most one open file at a time, so 32 stays far below
  /// the descriptor limit of every platform (256 on macOS by default), and
  /// is enough requests in flight to hide the latency of a slow disk.
  static const int _batch = 32;

  static const String _cursorTag = 'k';

  /// The key of [cursor], which must be a key this backend made for [prefix].
  String? _cursorKey(String? cursor, String prefix) {
    final key = cursorKey(cursor, _cursorTag, prefix);
    if (key != null &&
        (key.isEmpty ||
            key.startsWith('/') ||
            key.endsWith('/') ||
            key.contains('//'))) {
      throw ArgumentError.value(
        cursor,
        'cursor',
        'not a cursor this backend made for the prefix "$prefix"',
      );
    }
    return key;
  }

  // ── Copy ──

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    final dest = _file(destKey);
    final source = _file(sourceKey);
    final (sourceFacts, entry) = await _reading(
      sourceKey,
      () => _readingPair(sourceKey, () async {
        final sourceFacts = await _os.statFile(source);
        if (sourceFacts == null) throw ObjectNotFoundError(sourceKey);
        final read = await _readEntry(source, sourceFacts);
        return (sourceFacts, read.entry);
      }, ifAbsent: () => throw ObjectNotFoundError(sourceKey)),
    );
    final sourceCrc = _crcIfSame(entry, sourceFacts);
    await _writing(destKey, () async {
      await _replaceObject(
        dest,
        _FilledBody((temp, {required wantCrc}) async {
          await _copyBody(source, sourceKey, temp);
          // The operating system copied the bytes: only a bucket that keeps a
          // checksum takes one.
          if (!checksum) return null;
          if (sourceCrc != null) {
            // The checksum is the source body's only while the source is still
            // that body; a source replaced since the entry was read may have
            // been copied whole after it.
            final now = await _os.statFile(source);
            if (now != null && _sameBody(now, sourceFacts)) return sourceCrc;
          }
          return _crcOf(temp);
        }),
        contentType: entry.contentType,
        metadata: entry.metadata,
      );
    });
  }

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
  Future<void> move(String sourceKey, String destKey) async {
    checkNotDisposed();
    final source = _file(sourceKey);
    final dest = _file(destKey);
    await _writing(
      destKey,
      () => _queue.runAll(
        [source, dest],
        () => _underStripes(
          {_stripeOf(sourceKey), _stripeOf(destKey)},
          ifAbsent: () => throw ObjectNotFoundError(sourceKey),
          () async {
            final (facts, entry, sourceCarried, sourceSidecar) = await _reading(
              sourceKey,
              () async {
                final sourceFacts = await _os.statFile(source);
                if (sourceFacts == null) throw ObjectNotFoundError(sourceKey);
                final read = await _readEntry(source, sourceFacts);
                return (
                  sourceFacts,
                  read.entry,
                  read.carried,
                  read.sidecarModified != null,
                );
              },
            );
            await _ensureFormatMark();
            if (await _createFolderOf(dest)) {
              _forgetStore();
              await _forgetOwnership();
              await _ensureFormatMark();
            }
            await _commitLocked(
              dest,
              bodyPath: source,
              movedFacts: facts,
              crc: _committedCrc(entry),
              moved: true,
              temps: [],
              contentType: entry.contentType,
              metadata: entry.metadata,
              reportChanges: true,
              agedFrom: entry.agedFrom,
              sourceHasSidecar: sourceSidecar,
              incomingCarried: sourceCarried,
            );
          },
        ),
      ),
    );
  }

  // ── Metadata update ──

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    final path = _file(key);
    await _queue.run(
      path,
      () => _writing(
        key,
        () => _underStripes(
          [_stripeOf(key)],
          ifAbsent: () => throw ifMatch == null
              ? ObjectNotFoundError(key)
              : PreconditionFailedError(key, expected: ifMatch),
          () async {
            // Before anything else: a missing object under a condition is a
            // failed condition, never a missing file.
            await _checkCondition(path, ifAbsent: false, ifMatch: ifMatch);
            final facts = await _reading(key, () => _os.statFile(path));
            if (facts == null) throw ObjectNotFoundError(key);
            await _replaceMetadata(
              path,
              facts,
              contentType: contentType,
              metadata: metadata,
            );
          },
        ),
      ),
    );
  }

  // ── Age stamp ──

  /// Writes [agedFrom] into the sidecar of the object at [key] without
  /// changing its rev or etag, its body or `lastModified`, and reports
  /// nothing. Conditional on [ifMatch]: a missing object or another etag is a
  /// [PreconditionFailedError] and changes nothing.
  ///
  /// The sidecar's own modification time is put back as it was (the epoch
  /// when the object had no sidecar), so an object with no rev keeps the weak
  /// etag it had before the stamp.
  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) async {
    checkNotDisposed();
    final path = _file(key);
    await _queue.run(
      path,
      () => _writing(
        key,
        () => _underStripes(
          [_stripeOf(key)],
          ifAbsent: () => throw PreconditionFailedError(key, expected: ifMatch),
          () async {
            final facts = await _reading(key, () => _os.statFile(path));
            if (facts == null) {
              throw PreconditionFailedError(key, expected: ifMatch);
            }
            final seen = await _reading(key, () => _readEntry(path, facts));
            final entry = seen.entry;
            final etag = _etagOf(facts, entry, seen.sidecarModified);
            if (etag != ifMatch) {
              throw PreconditionFailedError(
                key,
                expected: ifMatch,
                actual: etag,
              );
            }
            final sidecarPath = _sidecarOf(path);
            final temps = <String>[];
            try {
              await _commitSidecar(
                sidecarPath,
                Sidecar(
                  current: SidecarEntry(
                    contentType: entry.contentType,
                    metadata: entry.metadata,
                    body: entry.body,
                    rev: entry.rev,
                    agedFrom: agedFrom.toUtc(),
                    carried: seen.carried,
                  ),
                ),
                temps,
                folders: [parentOf(sidecarPath)],
              );
              if (entry.rev == null) {
                await _os.setModified(
                  sidecarPath,
                  DateTime.fromMicrosecondsSinceEpoch(
                    seen.sidecarModified ?? 0,
                    isUtc: true,
                  ),
                );
              }
            } catch (error, stack) {
              await _removeTemps(temps);
              Error.throwWithStackTrace(error, stack);
            }
          },
        ),
      ),
    );
  }

  // ── Internal: metadata sidecar ──

  /// The content type and metadata of the body at [path], which has [facts];
  /// the caller took them just now. A sidecar that is absent or is not a JSON
  /// object says nothing, and is left where it is: the next write of the key
  /// replaces it.
  ///
  /// The entry's body is the identity the sidecar gave the answer by: the
  /// body's own when it matched, else the current entry's. The returned
  /// `carried` is the top-level fields of the sidecar's record that this build
  /// does not know. It also answers the modification time of the sidecar it
  /// read, in microseconds since the epoch, null when there is none.
  ///
  /// [sidecarListed] says whether the folder listing showed the sidecar: false
  /// means it did not, and the sidecar is not read; null and true read it.
  ///
  /// A sidecar with a rev describing the body gives the rev etag, which needs
  /// no stat. Only the weak etag needs the sidecar's time, and then the time is
  /// stated after the bytes are read, and the bytes are read again: when the
  /// second read differs from the first, a sidecar was replaced in between, and
  /// the entry starts again. That keeps the time and the entry's metadata from
  /// two different sidecars. A bounded number of rounds, then a [_Contended]
  /// that the read's caller answers ([_readingPair]).
  Future<({SidecarEntry entry, int? sidecarModified, Carried carried})>
  _readEntry(String path, FileFacts facts, {bool? sidecarListed}) async {
    if (sidecarListed == false) {
      return (
        entry: SidecarEntry.none,
        sidecarModified: null,
        carried: Carried.none,
      );
    }
    final sidecarPath = _sidecarOf(path);
    for (var round = 1; ; round++) {
      final raw = await _readSidecarOnce(sidecarPath);
      if (raw == null) {
        return (
          entry: SidecarEntry.none,
          sidecarModified: null,
          carried: Carried.none,
        );
      }
      // A read that comes back short does not parse, and would count as no
      // sidecar: the whole file is read once before that is believed.
      final sidecar = Sidecar.parse(raw) ?? await _parseWhole(sidecarPath);
      final entry = sidecar == null
          ? SidecarEntry.none
          : sidecar.resolve(
              size: facts.size,
              modified: facts.modified.microsecondsSinceEpoch,
            );
      // The fields of the sidecar's top-level record that this build does
      // not know, whoever its current entry is.
      final carried = sidecar?.current.carried ?? Carried.none;
      final describes =
          entry.rev != null &&
          (entry.body?.matches(
                facts.size,
                facts.modified.microsecondsSinceEpoch,
              ) ??
              false);
      if (describes) {
        return (entry: entry, sidecarModified: null, carried: carried);
      }
      final sidecarModified = (await _os.statFile(sidecarPath))
          ?.modified
          .microsecondsSinceEpoch;
      final again = await _readSidecarOnce(sidecarPath);
      if (again != null && _sameBytes(raw, again)) {
        return (
          entry: entry,
          sidecarModified: sidecarModified,
          carried: carried,
        );
      }
      if (round == _weakRounds) {
        throw _Contended(
          _keyOfPath(path),
          'the sidecar changed in each of $_weakRounds reads of its time',
        );
      }
    }
  }

  /// The sidecar's bytes, or null when there is none. One call of up to
  /// [_sidecarHead] bytes; a file that fills it is longer, and is read whole.
  Future<Uint8List?> _readSidecarOnce(String path) async {
    try {
      final head = await _os.readFilePrefix(path, max: _sidecarHead);
      return head.length < _sidecarHead ? head : await _os.readFile(path);
    } on FileSystemException catch (error, stack) {
      if (await _os.fileExists(path)) Error.throwWithStackTrace(error, stack);
      return null;
    }
  }

  /// The sidecar at [path] parsed from the whole file, or null when it is
  /// gone or does not parse.
  Future<Sidecar?> _parseWhole(String path) async {
    try {
      return Sidecar.parse(await _os.readFile(path));
    } on FileSystemException catch (error, stack) {
      if (await _os.fileExists(path)) Error.throwWithStackTrace(error, stack);
      return null;
    }
  }

  static bool _sameBytes(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// How many times a weak etag's sidecar is read before a replace in between
  /// is an error.
  static const int _weakRounds = 3;

  static const int _sidecarHead = 4096;

  Future<int> _crcOf(String path) async {
    final crc = Crc32();
    await for (final chunk in _os.openRead(path)) {
      crc.add(chunk);
    }
    return crc.value;
  }

  /// Commits a sidecar for the body at [path], which has [facts], giving it
  /// [contentType] and [metadata]; the sidecar names no previous object. A
  /// call with neither removes the sidecar and flushes the folder, unless the
  /// bucket keeps a [checksum], which the sidecar holds.
  Future<void> _replaceMetadata(
    String path,
    FileFacts facts, {
    required String? contentType,
    required Map<String, String> metadata,
  }) async {
    final sidecarPath = _sidecarOf(path);
    final hadSidecar = await _os.fileExists(sidecarPath);
    final read = hadSidecar ? await _readEntry(path, facts) : null;
    final current = read?.entry ?? SidecarEntry.none;
    // A metadata change is a commit: it counts, and it writes a sidecar with a
    // new rev. A sidecar is never removed here, even for an object with no
    // metadata left.
    await _countCommit(counts: !keys.isStateKey(_keyOfPath(path)));
    final temps = <String>[];
    try {
      await _commitSidecar(
        sidecarPath,
        Sidecar(
          current: SidecarEntry(
            contentType: contentType,
            metadata: metadata,
            body: _identityOf(facts, crc32: _committedCrc(current)),
            rev: newRev(),
            agedFrom: current.agedFrom,
            carried: read?.carried ?? Carried.none,
          ),
        ),
        temps,
        folders: _chainOf(parentOf(path)),
      );
    } catch (error, stack) {
      await _removeTemps(temps);
      Error.throwWithStackTrace(error, stack);
    }
  }

  // ── Internal: key listing (excludes .meta.json sidecars + tombstones) ──

  /// Platform path → key form. Directory.list returns `\`-separated
  /// paths on Windows; keys are always `/`-separated (the grammar forbids
  /// `\`), so both prefix filtering and key reconstruction compare in
  /// key form.

  /// Whether [path], an entry of the bucket's root folder, is the folder of
  /// cellar's own files.
  bool _isReservedName(String path) => nameOf(path) == keys.reservedFolderName;

  bool _isUserFile(String path) {
    if (path.endsWith(keys.sidecarSuffix)) return false;
    if (path.contains(tombstoneSuffix)) return false;
    if (path.contains(writeTempSuffix)) return false;
    return true;
  }

  /// The keys under [prefix] in the order of [listPage], skipping the keys up
  /// to and including [after] when it is given.
  ///
  /// RAW string-prefix contract: the walk starts in the deepest directory
  /// that fully contains every candidate (the prefix's last full segment) and
  /// takes the names there that begin with the rest of the prefix. One pass
  /// covers subtree keys ('photos/'), siblings sharing a partial segment
  /// ('photos' matching photos_old/x, photos2), and arbitrarily deep keys
  /// under either.
  Stream<_WalkKey> _walkKeys(String prefix, {String? after}) async* {
    final cut = prefix.lastIndexOf('/') + 1;
    final full = prefix.substring(0, cut);
    final startNames = full.isEmpty
        ? const <String>[]
        : fsnames.pathOf(full.substring(0, full.length - 1));
    final parent = _folderOfNames(startNames);
    if (!await _os.folderExists(parent)) return;
    yield* _walkFolder(
      parent,
      prefix,
      level: startNames.length,
      keyHead: startNames.isEmpty ? null : full.substring(0, full.length - 1),
      pending: const [],
      startDepth: startNames.length,
      partial: prefix.substring(cut),
      after: after == null ? null : fsnames.pathOf(after),
    );
  }

  /// The keys in [folder], which sits [level] names below the bucket and under
  /// the decoded key [keyHead] (null at the bucket), in the order of the names on
  /// disk (folders sort as their name and `/`).
  ///
  /// A folder whose name is a split piece is entered with its name kept, so a
  /// segment is decoded once its pieces are whole, from the names of the file
  /// that ends it. A key is yielded only when [fsnames.keyOf] of its names gives
  /// it back and it starts with [prefix] as a key: the prefix's last part is
  /// matched on the decoded segment, never on the name. At the folder of the
  /// prefix's full segments ([startDepth]) a complete segment whose decoded
  /// form does not start with [partial] is skipped with its subtree. [after] is
  /// the names of the cursor's key; below its own level it resumes after the
  /// cursor's position.
  Stream<_WalkKey> _walkFolder(
    String folder,
    String prefix, {
    required int level,
    required String? keyHead,
    required int startDepth,
    required String partial,
    required List<String>? after,
    required List<String> pending,
  }) async* {
    final entries = <(String, FolderEntry)>[];
    try {
      await for (final entry in _os.listFolder(folder, recursive: false)) {
        entries.add((nameOf(entry.path), entry));
      }
    } on FileSystemException catch (error, stack) {
      // A folder removed since the walk reached it holds no keys.
      if (!await _os.folderExists(folder)) return;
      Error.throwWithStackTrace(error, stack);
    }
    String sortKeyOf((String, FolderEntry) item) =>
        item.$2.isFile ? item.$1 : '${item.$1}/';
    entries.sort((a, b) => sortKeyOf(a).compareTo(sortKeyOf(b)));
    // The sidecar of a body is in the same folder listing: its name is known
    // here, so a listing never stats a sidecar to learn whether it exists.
    final siblings = {for (final (name, _) in entries) name};
    // The cursor's sort key at this level: its name, or its name and `/` when
    // the cursor lies below this name.
    String? cursorKey;
    if (after != null && level < after.length) {
      cursorKey = level < after.length - 1 ? '${after[level]}/' : after[level];
    }
    for (final item in entries) {
      final (name, entry) = item;
      if (level == 0 && name == keys.reservedFolderName) continue;
      List<String>? below;
      if (cursorKey != null) {
        final order = sortKeyOf(item).compareTo(cursorKey);
        if (order < 0) continue;
        if (order == 0) {
          // The cursor's own name: a file was the cursor and is done; a folder
          // on the path to the cursor is entered and resumed inside.
          if (entry.isFile) continue;
          below = after;
        }
      }
      final ended = pending.isEmpty ? [name] : [...pending, name];
      if (entry.isFile) {
        if (!_isUserFile(entry.path)) continue;
        final String? key;
        if (pending.isEmpty && level == 0) {
          key = fsnames.keyOf([name]);
        } else {
          final segment = fsnames.segmentOf(ended);
          key = segment == null
              ? null
              : keyHead == null
              ? segment
              : '$keyHead/$segment';
        }
        if (key == null || !key.startsWith(prefix)) continue;
        yield (
          key: key,
          sidecar: siblings.contains('$name${keys.sidecarSuffix}'),
        );
      } else if (fsnames.isSplitPiece(name)) {
        yield* _walkFolder(
          entry.path,
          prefix,
          level: level + 1,
          keyHead: keyHead,
          pending: ended,
          startDepth: startDepth,
          partial: partial,
          after: below,
        );
      } else {
        // A folder that ends no segment is no key's, and no key lies under it.
        final segment = fsnames.segmentOf(ended);
        if (segment == null) continue;
        if (level == startDepth && !segment.startsWith(partial)) continue;
        yield* _walkFolder(
          entry.path,
          prefix,
          level: level + 1,
          keyHead: keyHead == null ? segment : '$keyHead/$segment',
          pending: const [],
          startDepth: startDepth,
          partial: partial,
          after: below,
        );
      }
    }
  }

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
  }) async {
    checkNotDisposed();
    final file = _file(key);
    final present = await _reading(key, () => _os.fileExists(file));
    if (!present) throw ObjectNotFoundError(key);

    // The handle is counted before anything is awaited, so the lease cannot
    // be removed between its creation and the handle's folder.
    _liveHandles++;
    try {
      await (privateCopy
          ? _writing(key, _holdHandles)
          : _reading(key, _holdHandles));
      final folder = '$_handleFolder/${_handleCounter++}';
      final path = '$folder/${nameOf(file)}';
      final MaterializedFile? handle;
      try {
        handle = privateCopy
            ? await _copyHandle(key, file, folder, path)
            : await _linkHandle(key, file, folder, path);
      } catch (error, stack) {
        await _removeHandle(folder, path);
        Error.throwWithStackTrace(error, stack);
      }
      if (handle != null) return handle;
      await _removeHandle(folder, path);
      // Still counted here: a failure of the open reaches the catch below,
      // which uncounts the handle once.
      final held = await _holdDescriptor(key, file);
      await _uncountHandle();
      if (held != null) {
        return MaterializedFile(
          path: _os.systemPath(held.path),
          uri: _os.fileUri(held.path),
          key: key,
          isSnapshot: true,
          dispose: held.close,
        );
      }
      _noticeMissingLinks();
      return MaterializedFile(
        path: _os.systemPath(file),
        uri: _os.fileUri(file),
        key: key,
        isSnapshot: false,
        dispose: () async {},
      );
    } catch (error, stack) {
      await _uncountHandle();
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Makes a handle of [stream] in a new folder of the handles folder, named as
  /// the key's last segment. A stream that fails leaves no file.
  @override
  Future<MaterializedFile> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) async {
    checkNotDisposed();
    await _startOpening();
    _liveHandles++;
    final folder = '$_handleFolder/${_handleCounter++}';
    final path = '$folder/${nameOf(key)}';
    try {
      await _holdHandles();
      await _os.createFolder(folder);
      try {
        final sink = await _os.openWrite(path);
        try {
          await for (final chunk in stream) {
            sink.add(chunk);
          }
          await sink.close();
        } catch (error, stack) {
          try {
            await sink.close();
          } on FileSystemException {
            // The sink may already be broken; removing the file is what matters.
          }
          Error.throwWithStackTrace(error, stack);
        }
      } catch (error, stack) {
        await _removeHandle(folder, path);
        Error.throwWithStackTrace(error, stack);
      }
      return _handle(key, folder, path);
    } catch (error, stack) {
      await _uncountHandle();
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Takes one handle off the count and lets the lease follow. A failure of
  /// the lease here is not this handle's: with other handles still counted it
  /// is the making of their lease, which their own call asks for again.
  Future<void> _uncountHandle() async {
    _liveHandles--;
    try {
      await _holdHandles();
    } on FileSystemException {
      // The handle that needs the lease asks for it itself.
    }
    // The backend was disposed while this handle was live: its last handle
    // lets the owner go.
    if (isDisposed && _liveHandles == 0) await _giveUpOwner();
  }

  /// Hands out a copy of the object's file in the handle folder [folder]: a
  /// write, so a full disk stops it as it stops any other.
  Future<MaterializedFile> _copyHandle(
    String key,
    String file,
    String folder,
    String path,
  ) async {
    await _writing(key, () async {
      await _os.createFolder(folder);
      await _copyBody(file, key, path);
    });
    return _handle(key, folder, path);
  }

  /// Hands out a hard link of the object's file in the handle folder
  /// [folder]; null when the filesystem or the system makes no links and the
  /// object's file exists, so the caller falls back to the object's own path.
  Future<MaterializedFile?> _linkHandle(
    String key,
    String file,
    String folder,
    String path,
  ) => _reading(key, () async {
    await _os.createFolder(folder);
    try {
      await _os.hardLink(file, path);
    } on FileSystemException {
      if (!await _os.fileExists(file)) throw ObjectNotFoundError(key);
      return null;
    }
    return _handle(key, folder, path);
  });

  /// Opens the object's file and keeps it open, for the handle that a refused
  /// link falls back to; null when the system gives an open file no path.
  Future<HeldFile?> _holdDescriptor(String key, String file) =>
      _reading(key, () async {
        try {
          return await _os.holdOpen(file);
        } on FileSystemException catch (error, stack) {
          if (!await _os.fileExists(file)) throw ObjectNotFoundError(key);
          Error.throwWithStackTrace(error, stack);
        }
      });

  MaterializedFile _handle(String key, String folder, String path) {
    return MaterializedFile(
      path: _os.systemPath(path),
      uri: _os.fileUri(path),
      key: key,
      isSnapshot: true,
      dispose: () async {
        await _removeHandle(folder, path);
        await _uncountHandle();
      },
    );
  }

  /// Removes the handle's file and its folder, not recursively. A failure is
  /// swallowed: on Windows a file that a program holds open without delete
  /// sharing cannot be removed, and the sweep removes it later.
  Future<void> _removeHandle(String folder, String path) async {
    try {
      await _os.deleteFile(path);
      await _os.deleteFolder(folder, recursive: false);
    } on FileSystemException {
      // Left for the sweep.
    }
  }

  /// Tells `onNotice`, once, that the handle is the object's own path: the
  /// filesystem makes no hard links and the system gives an open file no path.
  void _noticeMissingLinks() {
    if (_linksNoticed) return;
    _linksNoticed = true;
    try {
      _onNotice?.call(
        'The filesystem of ${_os.systemPath(_baseDir)} makes no hard links and this system '
        'gives an open file no path: the path that materialize hands out is '
        'the stored file itself, so a write of the key changes it and a '
        'delete of the key removes it.',
      );
    } catch (_) {
      // A notice is told, never a reason to fail a read.
    }
  }

  // ── Handles ──
  //
  // ── Owners ──
  //
  // Every instance has an owner: its id, 16 lower-case hex characters, which
  // names each write temp, staging folder and handle folder it leaves (so each
  // such name carries its owner). The owner's file is `.cellar/owners/<id>`:
  // the instance creates it and takes its lock at its first operation that
  // leaves anything behind, and holds the lock for life; `dispose` removes the
  // file and gives the lock up. A sweep asks the owner's lock without waiting:
  // a lock that is taken means the owner lives, and its leftovers stay however
  // old they look; a free lock means the owner is gone, so its file goes and
  // its leftovers go with it. Where the system has no file locks an owner
  // cannot be told from a gone one, so no sweep of another instance removes
  // its leftovers: the opening step removes them, and no sweep reads an age.
  // The first commit on such a system gives the notice that says so.

  static const String _ownersFolderName = 'owners';

  String get _ownersFolder => '$_reservedFolder/$_ownersFolderName';

  final String _ownerId;

  String get _ownerPath => '$_ownersFolder/$_ownerId';

  /// The attempt to take the owner file in flight or done. Callers share one
  /// attempt; a failed attempt is cleared, so the next operation tries again.
  Future<void>? _owning;
  StoreLock? _ownerLock;

  /// Creates this instance's owner file and takes its lock. Where the system
  /// has no file locks it does nothing.
  Future<void> _ownership() async {
    final attempt = _owning ??= _takeOwnership();
    try {
      await attempt;
    } catch (error, stack) {
      if (identical(_owning, attempt)) _owning = null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  Future<void> _takeOwnership() async {
    if (!_os.lockSupported) return;
    if (!await _os.folderExists(_reservedFolder)) {
      await _os.createFolder(_reservedFolder);
    }
    if (!await _os.folderExists(_ownersFolder)) {
      await _os.createFolder(_ownersFolder);
    }
    try {
      _ownerLock = await _os.lockFile(_ownerPath);
      // The owner file and its folders are on the disk before any temp of this
      // instance, so a power cut never keeps a temp and loses its owner. The
      // chain names the owners folder and the reserved folder whether this
      // instance made them or found them.
      await _os.flush(
        files: [_ownerPath],
        folders: _chainOf(_ownersFolder),
        level: durability,
      );
    } catch (error, stack) {
      // A failed attempt gives up the lock it took, so the next one takes it
      // afresh; the error reported is the attempt's own.
      final taken = _ownerLock;
      _ownerLock = null;
      if (taken != null) {
        try {
          await taken.release();
        } on Object {
          // Left to the next open: the owner file's lock is not kept past the
          // instance's life either way.
        }
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// The owner a leftover's name carries: the 16 characters before its last 16,
  /// when the name ends in 32 lower-case hex characters; null otherwise.
  static String? _ownerOf(String path) {
    final match = _ownedEnd.firstMatch(path);
    if (match == null) return null;
    return path.substring(match.start, match.start + 16);
  }

  static final RegExp _ownedEnd = RegExp('[0-9a-f]{32}\$');

  /// Whether the owner [owner] is gone: its lock is free. A gone owner's file
  /// goes with its lock, since no instance can take that id again.
  Future<bool> _ownerIsDead(String owner) async {
    final path = '$_ownersFolder/$owner';
    final StoreLock lock;
    try {
      lock = await _os.lockFile(path, wait: Duration.zero);
    } on FileSystemException {
      return false;
    }
    // Windows cannot delete a file while its lock handle is open, and the
    // owner id is never reused, so releasing first is safe.
    await lock.release();
    try {
      await _os.deleteFile(path);
    } on FileSystemException {
      // Left for the next sweep: the owner is gone either way.
    }
    return true;
  }

  // `handles/<owner>/<n>/<name>`, under the reserved folder: one folder per
  // backend object, one per handle, so a handle never names another's file.
  // The folder of an instance is named by its owner and is removed by a sweep
  // of another instance only when that owner is gone.

  static const String _handlesFolderName = 'handles';

  String get _handlesFolder => '$_reservedFolder/$_handlesFolderName';

  String get _handleFolder => '$_handlesFolder/$_ownerId';

  int _handleCounter = 0;
  int _liveHandles = 0;
  bool _linksNoticed = false;
  bool _handlesHeld = false;

  /// Serialises the creation and the removal of this instance's handle folder,
  /// so a dispose that takes the count to zero never removes the folder a new
  /// handle just made.
  final KeyQueue _handlesQueue = KeyQueue();

  /// Makes this instance's handle folder exist while a handle is counted, and
  /// removes it once none is.
  Future<void> _holdHandles() => _handlesQueue.run(_handlesFolder, () async {
    if (_liveHandles > 0 && !_handlesHeld) {
      await _ownership();
      if (!await _os.folderExists(_handlesFolder)) {
        await _os.createFolder(_handlesFolder);
      }
      await _os.createFolder(_handleFolder);
      _handlesHeld = true;
    } else if (_liveHandles == 0 && _handlesHeld) {
      _handlesHeld = false;
      try {
        await _os.deleteFolder(_handleFolder, recursive: false);
      } on FileSystemException {
        // Left for the sweep: a folder that holds a handle still is not empty,
        // and the next sweep of a gone owner removes what is left.
      }
    }
  });

  /// Removes the handle folders of instances that are gone: a folder whose
  /// owner's lock is free. Where the system has no file locks, every other
  /// instance's folder goes at the opening step and none during a run. This
  /// instance's own folder stays.
  Future<void> _sweepHandles({required bool atOpen}) async {
    if (!await _os.folderExists(_handlesFolder)) return;
    final instances = [
      await for (final entry in _os.listFolder(
        _handlesFolder,
        recursive: false,
      ))
        if (!entry.isFile) entry.path,
    ];
    for (final key in instances) {
      final owner = key.substring(_handlesFolder.length + 1);
      if (owner == _ownerId) continue;
      try {
        if (_os.lockSupported) {
          if (!await _ownerIsGone(owner)) continue;
        } else if (!atOpen) {
          continue;
        }
        await _os.deleteFolder(key, recursive: true);
      } on FileSystemException {
        // Left for the next sweep, and the owner's file with it.
        _sweepOwners?.kept.add(owner);
      }
    }
  }

  // ── Volumes ──
  //
  // A volume is a folder under the reserved folder, where no key can lie and
  // no object operation looks: `volumes/<key>/.v<16 hex>/`. The `.v…` folder
  // is the volume's incarnation; its name is made once, when the volume comes
  // into being, and a delete removes the folder, so an engine still open on
  // it can never touch the volume a later `create` makes. Every change of the
  // volume space of a bucket holds one lock file, `locks/10`, for its whole
  // length: volume changes are rare, and one lock makes the key's folders,
  // which other keys share, safe to remove.

  /// The lock file every change of the bucket's volumes holds; a stripe
  /// number after the stripes of the objects' keys.
  static const int _volumeStripe = _stripeCount;

  static const String _volumesFolderName = 'volumes';
  static const String _trashFolderName = 'trash';
  static const String _stagingFolderName = 'staging';

  /// The name of an incarnation folder: `.v` and 16 lower-case hex digits. A
  /// key's name never starts with a dot, so no key's folder is one.
  static final RegExp _incarnationName = RegExp(r'^\.v[0-9a-f]{16}$');

  String get _volumesFolder => '$_reservedFolder/$_volumesFolderName';

  /// Where a delete moves an incarnation, in one rename, before it removes
  /// it, and where the sweep at open removes what a crash left.
  String get _trashFolder => '$_reservedFolder/$_trashFolderName';

  /// Where a copy fills the new incarnation before it is renamed into place,
  /// and where the sweep at open removes what a crash left.
  String get _stagingFolder => '$_reservedFolder/$_stagingFolderName';

  /// The folder of the key's incarnations: every volume change of the key
  /// happens in it.
  String _volumeFolder(String key) => _volumeFolderOf(fsnames.pathOf(key));

  /// The folder of the volume whose key has the names [names], named as an
  /// object's folders are, so that two keys never share a folder on a disk
  /// that folds case.
  String _volumeFolderOf(List<String> names) =>
      '$_volumesFolder/${names.join('/')}';

  late final VolumeHost _volumeHost = _FileSystemVolumes(this);

  /// Runs [body] holding the volume lock of this bucket.
  Future<T> _underVolumeLock<T>(
    Future<T> Function() body, {
    FutureOr<T> Function()? ifAbsent,
  }) => _underStripes([_volumeStripe], body, ifAbsent: ifAbsent);

  /// Runs [body] holding the volume lock of this bucket and of [other]. Two
  /// buckets are locked in the order of their folders' names, so two changes
  /// that name the same two buckets in opposite order never wait on each
  /// other; two instances of one folder hold its lock once.
  Future<T> _underVolumeLocks<T>(
    FileSystemBackend other,
    Future<T> Function() body,
  ) async {
    if (identical(other, this) || await _isSameFolder(other)) {
      return _underVolumeLock(body);
    }
    final (first, second) = _baseDir.compareTo(other._baseDir) < 0
        ? (this, other)
        : (other, this);
    return first._underVolumeLock(() => second._underVolumeLock(body));
  }

  /// Whether [other] is this store's folder under another spelling: the same
  /// text, or two folders that both exist and that the system says are one.
  Future<bool> _isSameFolder(FileSystemBackend other) async {
    if (other._baseDir == _baseDir) return true;
    try {
      return await _os.folderExists(_baseDir) &&
          await _os.folderExists(other._baseDir) &&
          await _os.sameFile(_baseDir, other._baseDir);
    } on FileSystemException {
      return false;
    }
  }

  /// The path of the first incarnation of [key], by name, or null when the
  /// key has none. More than one exists only where file locks do not: the
  /// first by name is the volume, and the others are left as they are.
  Future<String?> _incarnationOf(String key) async {
    final names = await _incarnationsOf(key);
    return names.isEmpty ? null : names.first;
  }

  /// The paths of every incarnation of [key], sorted by name.
  Future<List<String>> _incarnationsOf(String key) async {
    final folder = _volumeFolder(key);
    final names = <String>[];
    try {
      await for (final entry in _os.listFolder(folder, recursive: false)) {
        final name = nameOf(entry.path);
        if (!entry.isFile && _incarnationName.hasMatch(name)) names.add(name);
      }
    } on FileSystemException catch (error, stack) {
      if (!await _os.folderExists(folder)) return const [];
      Error.throwWithStackTrace(error, stack);
    }
    names.sort();
    return [for (final name in names) '$folder/$name'];
  }

  Future<Volume> _volumeCreate(String key) async {
    checkNotDisposed();
    keys.validateKey(key);
    final path = await _writing(key, () async {
      await _ensureBackupAttribute();
      return _underVolumeLock(() async {
        final existing = await _incarnationOf(key);
        if (existing != null) return existing;
        final fresh = '${_volumeFolder(key)}/.v${_randomTempName()}';
        await _os.createFolder(fresh);
        await _flushChain(fresh);
        await _countCommit();
        return fresh;
      });
    });
    return VolumeDirectory(key: key, path: _os.systemPath(path));
  }

  Future<List<String>> _volumeKeys(String prefix) async {
    checkNotDisposed();
    keys.validatePrefix(prefix);
    return _reading(prefix, () async {
      final cut = prefix.lastIndexOf('/') + 1;
      final full = prefix.substring(0, cut);
      final startNames = full.isEmpty
          ? const <String>[]
          : fsnames.pathOf(full.substring(0, full.length - 1));
      final found = <String>{};
      // An incarnation is never entered: what an engine keeps in it is not a
      // key. Any other folder may hold more keys below it. The names of a
      // folder's path are the names its key is decoded from, split pieces
      // included.
      Future<void> walk(String folder, List<String> names) async {
        final folders = <FolderEntry>[];
        try {
          await for (final entry in _os.listFolder(folder, recursive: false)) {
            if (!entry.isFile) folders.add(entry);
          }
        } on FileSystemException catch (error, stack) {
          if (!await _os.folderExists(folder)) return;
          Error.throwWithStackTrace(error, stack);
        }
        for (final entry in folders) {
          final name = nameOf(entry.path);
          if (_incarnationName.hasMatch(name)) {
            final key = names.isEmpty ? null : fsnames.keyOf(names);
            if (key != null) found.add(key);
          } else {
            await walk(entry.path, [...names, name]);
          }
        }
      }

      final start = _volumeFolderOf(startNames);
      if (await _os.folderExists(start)) await walk(start, startNames);
      return [
        for (final key in found.toList()..sort())
          if (key.startsWith(prefix)) key,
      ];
    });
  }

  Future<int> _volumeSize(String key) async {
    checkNotDisposed();
    keys.validateKey(key);
    return _reading(key, () async {
      final incarnation = await _incarnationOf(key);
      if (incarnation == null) return 0;
      return _sizeOfTree(incarnation);
    });
  }

  /// The bytes of the files under [folder]; 0 when it is gone by the time it
  /// is listed.
  Future<int> _sizeOfTree(String folder) async {
    var total = 0;
    try {
      await for (final entry in _os.listFolder(folder, recursive: true)) {
        if (entry.isFile) total += (await _os.statFile(entry.path))?.size ?? 0;
      }
    } on FileSystemException catch (error, stack) {
      if (!await _os.folderExists(folder)) return 0;
      Error.throwWithStackTrace(error, stack);
    }
    return total;
  }

  Future<void> _volumeDelete(String key) async {
    checkNotDisposed();
    keys.validateKey(key);
    final trashed = <String>[];
    try {
      await _writing(
        key,
        () => _underVolumeLock(ifAbsent: () {}, () async {
          for (final incarnation in await _incarnationsOf(key)) {
            trashed.add(await _trashIncarnation(key, incarnation));
          }
          if (trashed.isNotEmpty) await _countCommit();
        }),
      );
    } finally {
      // The removal of a tree is long work, and no lock is held for it.
      for (final trash in trashed) {
        await _discardTrash(trash);
      }
    }
  }

  /// Takes the incarnation folder [incarnation] of [key] out of the volume
  /// space: one rename to the trash, flushed, and the key's empty folders
  /// removed. Answers the folder's place in the trash, which [_discardTrash]
  /// removes once the caller has let go of the lock. A rename the system
  /// refuses because a file is open in the folder (Windows) throws
  /// [VolumeInUseError] with nothing changed. The caller holds the volume
  /// lock.
  Future<String> _trashIncarnation(String key, String incarnation) async {
    final trash = '$_trashFolder/${nameOf(incarnation).substring(2)}';
    await _flushCreated(await _os.createFolder(_trashFolder));
    try {
      await _os.renameFolder(incarnation, trash);
    } on FileSystemException catch (error, stack) {
      if (_os.isFolderInUse(error)) throw VolumeInUseError([key]);
      Error.throwWithStackTrace(error, stack);
    }
    await _flushFolders({parentOf(incarnation), _trashFolder});
    await _removeEmptyKeyFolders(key);
    return trash;
  }

  /// Removes what [_trashIncarnation] put in the trash, with no lock held. A
  /// removal that fails leaves the folder there for the sweep at open, and the
  /// volume is gone all the same.
  Future<void> _discardTrash(String trash) async {
    try {
      await _os.deleteFolder(trash, recursive: true);
      await _flushFolders({_trashFolder});
    } on FileSystemException {
      // The sweep at open removes it.
    }
  }

  /// Removes the folders of [key] that no incarnation and no other key's
  /// folder keeps, from the key's own up to the volumes folder, and flushes
  /// the one that lost the last of them. The caller holds the volume lock, so
  /// no other change makes a folder here while it empties.
  Future<void> _removeEmptyKeyFolders(String key) async {
    var folder = _volumeFolder(key);
    while (folder.length > _volumesFolder.length) {
      var removed = true;
      try {
        await _os.deleteFolder(folder, recursive: false);
      } on FileSystemException {
        // A folder gone already counts as removed; one that is still there stops the climb.
        removed = await isGoneNow(_os, folder);
      }
      if (!removed) break;
      folder = parentOf(folder);
    }
    await _flushFolders({folder});
  }

  Future<void> _volumeCopyTo(
    String key,
    FileSystemBackend dest,
    String destKey,
  ) async {
    checkNotDisposed();
    dest.checkNotDisposed();
    keys.validateKey(key);
    keys.validateKey(destKey);
    await _writing(key, () async {
      final source = await _incarnationOf(key);
      if (source == null) throw ObjectNotFoundError(key);
      if (await dest._incarnationOf(destKey) != null) {
        throw KeyConflictError(destKey, conflictsWith: destKey);
      }
      await dest._ensureBackupAttribute();
      final staging = await _stage(key, source, dest);
      try {
        await dest._underVolumeLock(() async {
          await dest._adopt(staging, destKey);
          await dest._countCommit();
        });
      } catch (error, stack) {
        await dest._discardStaging(staging);
        Error.throwWithStackTrace(error, stack);
      }
    });
  }

  /// Copies the files of [source], the incarnation of [key], into a new folder
  /// in the staging folder of [dest], flushes it, and answers its path. Every
  /// file's size and modification time are taken before and after, and a
  /// change in any of them (an engine wrote meanwhile) removes the copy and
  /// throws [VolumeInUseError]: it is a net, not a promise, since a live engine
  /// can change a file after the second look. The folder is left in place
  /// on every other failure for [_discardStaging] by the caller.
  Future<String> _stage(
    String key,
    String source,
    FileSystemBackend dest,
  ) async {
    final before = await _treeFacts(source);
    await dest._ownership();
    final staging = '${dest._stagingFolder}/${dest._tempName()}';
    try {
      final created = await dest._os.createFolder(staging);
      final folders = <String>{staging, ...created};
      final copied = <String>[];
      final entries = [
        await for (final entry in _os.listFolder(source, recursive: true))
          entry,
      ]..sort((a, b) => a.path.compareTo(b.path));
      for (final entry in entries) {
        final path = '$staging${entry.path.substring(source.length)}';
        if (entry.isFile) {
          try {
            await dest._os.copyFile(entry.path, path);
          } on FileSystemException catch (error, stack) {
            // A file gone since it was listed: the check after the copy sees
            // the change and refuses the copy.
            if (!await isGoneNow(_os, entry.path)) {
              Error.throwWithStackTrace(error, stack);
            }
            continue;
          }
          copied.add(path);
        } else {
          await dest._os.createFolder(path);
          folders.add(path);
        }
      }
      final after = await _treeFacts(source);
      if (!_sameFacts(before, after)) {
        // A folder that is gone was deleted meanwhile, which is no engine's
        // write.
        if (!await _os.folderExists(source)) throw ObjectNotFoundError(key);
        throw VolumeInUseError([key]);
      }
      await dest._os.flush(
        files: copied,
        folders: [for (final folder in folders) folder],
        level: dest.durability,
      );
      await dest._flushFolders({
        dest._stagingFolder,
        for (final folder in created) parentOf(folder),
      });
      return staging;
    } catch (error, stack) {
      await dest._discardStaging(staging);
      // Another instance deleted the volume while it was copied: the key has
      // none now, and the listing or the copy that failed says nothing more.
      if (error is FileSystemException && !await _os.folderExists(source)) {
        throw ObjectNotFoundError(key);
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// The size and modification time of every file under [folder], and every
  /// folder below it, by path below it. A folder that is gone by the time it is
  /// listed has none. Folders count: an empty one is a volume's incarnation or
  /// a key's folder, which a copy must not lose.
  Future<_TreeFacts> _treeFacts(String folder) async {
    final root = folder;
    final files = <String, FileFacts>{};
    final folders = <String>{};
    try {
      await for (final entry in _os.listFolder(folder, recursive: true)) {
        final below = entry.path.substring(root.length);
        if (!entry.isFile) {
          folders.add(below);
          continue;
        }
        final stat = await _os.statFile(entry.path);
        if (stat != null) files[below] = stat;
      }
    } on FileSystemException catch (error, stack) {
      if (!await _os.folderExists(folder)) {
        return (files: <String, FileFacts>{}, folders: <String>{});
      }
      Error.throwWithStackTrace(error, stack);
    }
    return (files: files, folders: folders);
  }

  bool _sameFacts(_TreeFacts a, _TreeFacts b) {
    if (a.folders.length != b.folders.length ||
        !a.folders.containsAll(b.folders)) {
      return false;
    }
    if (a.files.length != b.files.length) return false;
    for (final MapEntry(:key, :value) in a.files.entries) {
      final other = b.files[key];
      if (other == null ||
          other.size != value.size ||
          other.modified != value.modified) {
        return false;
      }
    }
    return true;
  }

  /// Renames the staged folder [staging] into place as the new incarnation of
  /// [destKey] and flushes both folders. The caller holds the volume lock. A
  /// volume at the key already is a conflict, found under the lock. A staged
  /// folder that is gone (a sweep removed a copy that ran past a day) is a
  /// [WriteError] for [destKey]: nothing is put in place.
  Future<void> _adopt(String staging, String destKey) async {
    if (await _incarnationOf(destKey) != null) {
      throw KeyConflictError(destKey, conflictsWith: destKey);
    }
    final removed = WriteError(
      destKey,
      cause: 'the staged copy was removed before it was put in place',
    );
    if (!await _os.folderExists(staging)) throw removed;
    final folder = _volumeFolder(destKey);
    await _os.createFolder(folder);
    // The destination's chain is on the disk before the staged folder takes
    // its name: a crash must not lose the folder the volume is moved into.
    await _flushChain(folder);
    try {
      await _os.renameFolder(staging, '$folder/.v${_randomTempName()}');
    } on FileSystemException catch (error, stack) {
      if (!await _os.folderExists(staging)) throw removed;
      Error.throwWithStackTrace(error, stack);
    }
    await _flushFolders({folder, _stagingFolder});
  }

  /// Removes the staged folder [staging]; a failure is ignored, and the sweep
  /// at open removes what stays.
  Future<void> _discardStaging(String staging) async {
    try {
      if (await _os.folderExists(staging)) {
        await _os.deleteFolder(staging, recursive: true);
      }
    } on FileSystemException {
      // Left for the sweep at open.
    }
  }

  Future<void> _volumeMoveTo(
    String key,
    FileSystemBackend dest,
    String destKey,
  ) async {
    checkNotDisposed();
    dest.checkNotDisposed();
    keys.validateKey(key);
    keys.validateKey(destKey);
    // Folders that a lock was let go of before their removal.
    final trashed = <(FileSystemBackend, String)>[];
    String? staged;
    try {
      await _writing(key, () async {
        if (await _incarnationOf(key) == null) throw ObjectNotFoundError(key);
        await dest._ensureBackupAttribute();
        final crossing = await _underVolumeLocks(
          dest,
          () => _moveLocked(key, dest, destKey),
        );
        if (crossing == null) return;
        // The two folders are on different filesystems: a copy that commits,
        // then a delete of the source. The copy is made with no lock held;
        // under the locks only what must be checked and renamed is done.
        final copy = staged = await _stage(key, crossing, dest);
        await _underVolumeLocks(dest, () async {
          final now = await _incarnationOf(key);
          if (now == null) throw ObjectNotFoundError(key);
          if (now != crossing) throw VolumeInUseError([key]);
          await dest._adopt(copy, destKey);
          await dest._countCommit();
          try {
            trashed.add((this, await _trashIncarnation(key, crossing)));
            await _countCommit();
          } on VolumeInUseError catch (error, stack) {
            // The source cannot go from under an engine: take the committed
            // copy back, so the move has changed nothing.
            final made = await dest._incarnationOf(destKey);
            if (made != null) {
              trashed.add((dest, await dest._trashIncarnation(destKey, made)));
            }
            Error.throwWithStackTrace(error, stack);
          }
        });
      });
    } finally {
      final left = staged;
      if (left != null) await dest._discardStaging(left);
      for (final (owner, trash) in trashed) {
        await owner._discardTrash(trash);
      }
    }
  }

  /// Counts a move: one change of this bucket, and one of [dest] when it is
  /// another bucket. A move within one bucket counts once.
  Future<void> _countMove(FileSystemBackend dest) async {
    await _countCommit();
    if (identical(dest, this) || await _isSameFolder(dest)) return;
    await dest._countCommit();
  }

  /// The move of `_volumeMoveTo`, run holding the volume lock of both buckets:
  /// one rename of the incarnation folder to a new incarnation under [destKey].
  /// Answers null when it is done, and the path of the source's incarnation
  /// when the system says the two folders are on different filesystems and
  /// the volume must be copied.
  Future<String?> _moveLocked(
    String key,
    FileSystemBackend dest,
    String destKey,
  ) async {
    final source = await _incarnationOf(key);
    if (source == null) throw ObjectNotFoundError(key);
    if (await dest._incarnationOf(destKey) != null) {
      throw KeyConflictError(destKey, conflictsWith: destKey);
    }
    final folder = dest._volumeFolder(destKey);
    final target = '$folder/.v${_randomTempName()}';
    await dest._os.createFolder(folder);
    await dest._flushChain(folder);
    try {
      await _os.renameFolderInto(dest._os, source, target);
    } on FileSystemException catch (error, stack) {
      if (_os.isFolderInUse(error)) throw VolumeInUseError([key]);
      if (!_os.isCrossDevice(error)) Error.throwWithStackTrace(error, stack);
      return source;
    }
    await _flushFolders({parentOf(source)});
    await dest._flushFolders({folder});
    await _removeEmptyKeyFolders(key);
    await _countMove(dest);
    return null;
  }

  /// Removes the contents of the trash and the staging folders, since nothing
  /// else puts anything there. What a delete left in the trash goes at once. A
  /// staging folder is another instance's copy that may still be filling it, so
  /// it goes only when its owner's lock is free (or, where the system has no
  /// file locks, at the opening step). A copy that is swept meanwhile finds its
  /// staged folder gone and fails. A file a dead engine's process still holds
  /// stays for the next sweep.
  Future<void> _sweepVolumeSpaces({required bool atOpen}) async {
    for (final folder in [_trashFolder, _stagingFolder]) {
      if (!await _os.folderExists(folder)) continue;
      final entries = [
        await for (final entry in _os.listFolder(folder, recursive: false))
          entry,
      ];
      for (final entry in entries) {
        try {
          if (folder == _stagingFolder) {
            if (!await _stagingGone(entry.path, atOpen: atOpen)) continue;
          }
          if (entry.isFile) {
            await _os.deleteFile(entry.path);
          } else {
            await _os.deleteFolder(entry.path, recursive: true);
          }
        } on FileSystemException {
          // Left for the next open, and the owner's file with it.
          final owner = folder == _stagingFolder ? _ownerOf(entry.path) : null;
          if (owner != null) _sweepOwners?.kept.add(owner);
        }
      }
      await _flushFolders({folder});
    }
  }

  /// Whether the staging folder at [path] belongs to an instance proven gone.
  Future<bool> _stagingGone(String path, {required bool atOpen}) async {
    if (!_os.lockSupported) return atOpen;
    final owner = _ownerOf(path);
    if (owner == null) return false;
    return owner != _ownerId && await _ownerIsGone(owner);
  }

  // ── Lifecycle ──

  @override
  Future<void> dispose() async {
    markDisposed();
    // A handle outlives this backend: the owner stays while one is live, and
    // the last handle's release gives it up (see _uncountHandle).
    if (_liveHandles == 0) await _giveUpOwner();
    await nativeIo.release();
  }

  /// Gives the owner lock up and removes the owner file: no sweep can judge
  /// this owner alive after it. A failure to remove the file is left to the
  /// sweep.
  Future<void> _giveUpOwner() async {
    final lock = _ownerLock;
    _ownerLock = null;
    if (lock != null) {
      // Windows cannot delete a file while its lock handle is open, and the
      // owner id is never reused, so releasing first is safe.
      await lock.release();
      try {
        await _os.deleteFile(_ownerPath);
      } on FileSystemException {
        // Left for the sweep: no sweep can judge this owner alive now.
      }
    }
  }
}

/// A key of a walk, and whether its sidecar is in the folder listing it came
/// from.
typedef _WalkKey = ({String key, bool sidecar});

/// The commits the clock file of [backend] holds, as [FileSystemBackend]'s
/// `mark` counts them. Only the VM tests call it, through this file's src
/// path: the public libraries never export it, and the conditional pair's stub
/// does not declare it.
@visibleForTesting
Future<int> fileSystemBackendReadClock(FileSystemBackend backend) =>
    backend._readClock();

/// Completes when [count] jobs wait in [backend]'s key queue on [key]'s
/// mapped path. Only the tests call it, through this library's src path.
@visibleForTesting
Future<void> fileSystemBackendQueued(Object backend, String key, int count) {
  final target = backend as FileSystemBackend;
  return keyQueueWhenWaiting(target._queue, target._file(key), count);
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
) => backend._ownerIsDead(owner);

/// The owner a leftover's [name] carries, by the open sweep's own rule; null
/// when the name carries none. Only the VM tests call it, as
/// [fileSystemBackendOwnerIsGone] is called.
@visibleForTesting
String? fileSystemOwnerOfName(String name) => FileSystemBackend._ownerOf(name);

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
  void Function(String message)? onNotice,
}) => FileSystemBackend._seamed(
  baseDir,
  excludeFromBackup: excludeFromBackup,
  durability: durability,
  checksum: checksum,
  verifyReads: verifyReads,
  purgeable: purgeable,
  port: os ?? FileSystemOs.current(),
  lockWait: lockWait ?? storeLockWait,
  tempName: tempName,
  ownerId: ownerId,
  onNotice: onNotice,
);

/// Bytes [FileSystemBackend._replaceObject] writes into a temp beside the key.
/// [fill] returns the CRC-32 of the bytes it wrote, or null when the operating
/// system copied them or `wantCrc` is false: no sidecar will hold a checksum,
/// so the bytes are not walked for one.
final class _FilledBody {
  _FilledBody(this.fill);

  final Future<int?> Function(String tempPath, {required bool wantCrc}) fill;
}

/// A read of a key's pair (its body and its sidecar) that saw the pair change in
/// each of its rounds. It is never an answer: a read without the key's stripe
/// The owners a sweep found dead while it removes their temps, and those of
/// them with a temp it left.
final class _DeadOwners {
  final Set<String> owners = {};
  final Set<String> kept = {};
}

/// lock is run again under it ([FileSystemBackend._readingPair]), and a read
/// under the lock, which nothing can change, turns it into a [ReadError].
final class _Contended implements Exception {
  _Contended(this.key, this.cause);

  final String key;
  final String cause;
}

/// An error of the stream a caller handed to [FileSystemBackend.writeStream],
/// carried through the write wrapper so it reaches the caller unconverted.
class _CallerStreamFailure implements Exception {
  _CallerStreamFailure(this.error, this.stack);

  final Object error;
  final StackTrace stack;
}

/// What a [FileSystemBackend]'s placement says about the system deleting its
/// bytes: `bestEffort` only where it was placed in a purgeable folder and the
/// OS seam says the system cleans that folder file by file.
final class _FileSystemPersistence implements PersistencePermission {
  _FileSystemPersistence(this._backend);

  final FileSystemBackend _backend;

  @override
  Future<StoragePersistence> state() async =>
      _backend._purgeable && _backend._os.cacheRootIsCleanedFileByFile
      ? StoragePersistence.bestEffort
      : StoragePersistence.persistent;

  @override
  Future<StoragePersistence> request() => state();
}

/// The volumes a [FileSystemBackend] hosts. A host of its own, not the backend
/// itself, since the backend's `delete` is an object's.
final class _FileSystemVolumes implements VolumeHost {
  _FileSystemVolumes(this._backend);

  final FileSystemBackend _backend;

  @override
  Future<Volume> create(String key, {VolumeForm? form}) async {
    if (form != null && form != VolumeForm.directory) {
      throw CapabilityMissingError(
        key: key,
        capability: 'volumes',
        backend: 'FileSystemBackend',
        needed:
            'a volume on the filesystem is a folder, not an IndexedDB database',
      );
    }
    return _backend._volumeCreate(key);
  }

  @override
  Future<Set<VolumeForm>> forms() async => const {VolumeForm.directory};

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

  static FileSystemBackend _destination(VolumeHost dest) {
    if (dest is _FileSystemVolumes) return dest._backend;
    throw ArgumentError.value(
      dest,
      'dest',
      'a filesystem volume can only be copied or moved to a filesystem host',
    );
  }
}
