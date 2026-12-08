import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/windows_file_system_os.dart';
import 'package:cellar/src/backends/file_system/sidecar.dart';
import 'package:cellar/src/core/backend_capabilities.dart';
import 'package:cellar/src/core/conditions.dart';
import 'package:cellar/src/core/crc32.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:cellar/src/core/storage_backend.dart';
import 'package:cellar/src/core/dispose_guard.dart';
import 'package:cellar/src/core/errors.dart';
import 'package:cellar/src/core/key_hash.dart';
import 'package:cellar/src/core/key_queue.dart';
import 'package:cellar/src/core/stored_bytes.dart';
import 'package:cellar/src/core/key_validation.dart' as keys;
import 'package:cellar/src/core/list_page.dart';
import 'package:cellar/src/core/materialized_object.dart';
import 'package:cellar/src/core/object_materializer.dart';
import 'package:cellar/src/core/object_mover.dart';
import 'package:cellar/src/core/object_verifier.dart';
import 'package:cellar/src/core/other_writers.dart';
import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/core/volume.dart';
import 'package:cellar/src/core/volume_host.dart';
import 'package:cellar/src/core/write_options.dart';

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
/// then renames the body, so after a crash [head] and [list] return the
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
/// `exclusive: true`, at `.cellar/handles/<instance>/<n>/<name>`: one instance
/// folder per backend object, one folder per handle, the key's last segment as
/// the name. A write, a delete or an eviction of the key leaves the link
/// reading the bytes it had, and `dispose` removes it.
///
/// While any handle is held, the file `lease` in the instance folder is
/// touched every ten minutes. The sweep ([sweepTombstones]) of another backend
/// object removes an instance folder, with its links, once its lease is a day
/// old. A handle that is never released keeps its bytes on disk until then, and
/// a held handle keeps a `Timer` alive until it is released or the backend is
/// disposed. [dispose] does not remove the links.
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
/// Passing `osBackup: false` excludes `_baseDir` from the platform
/// backup: `kCFURLIsExcludedFromBackupKey` via CFURL on iOS and macOS,
/// which on macOS writes the attribute Time Machine reads. On Android / Linux /
/// Windows the flag is a no-op. Applied lazily on the first write —
/// there's no async setup step in the constructor.
class FileSystemBackend
    with DisposeGuard
    implements
        StorageBackend,
        ObjectMaterializer,
        ObjectMover,
        OtherWriters,
        ObjectVerifier {
  /// Create a backend rooted at `baseDir`.
  ///
  /// [osBackup] (default `true`) controls whether the directory
  /// participates in OS backup (iCloud on iOS, Time Machine on macOS).
  /// Pass `false` for buckets whose contents are regenerable (cache,
  /// scratch) so they don't waste the user's backup quota. No-op on
  /// platforms without the concept.
  /// [durability] is what a power cut may take back from a write; see
  /// [Durability].
  /// [checksum] stores the CRC-32 of every body with the object: every commit
  /// writes a sidecar, also for an object with no content type and no
  /// metadata, which costs one more small file, with its temp and rename, per
  /// such object. Without it only an object that has a sidecar anyway holds a
  /// checksum.
  /// [verifyReads] checks a whole [read] and [readStream] against the
  /// checksum kept with the object, when it has one.
  /// [os] overrides the per-OS behavior seam — tests inject a specific
  /// OS to exercise its paths on any machine.
  /// [tempName] supplies the 16 lower-case hex characters that name each write
  /// temp; tests fix it, the default is random. A name of another shape is not
  /// recognised as a temp by the sweep, which then never removes it.
  /// [lockWait] is how long a commit waits for a lock another instance holds
  /// before it fails with a [WriteError]. [onNotice] hears, once, that the
  /// filesystem has no file locks, so instances on it are not coordinated with
  /// each other.
  FileSystemBackend(
    this._baseDir, {
    bool osBackup = true,
    this.durability = Durability.relaxed,
    this.checksum = false,
    this.verifyReads = false,
    FileSystemOs? os,
    String Function()? tempName,
    Duration lockWait = storeLockWait,
    void Function(String message)? onNotice,
  }) : _osBackup = osBackup,
       _os = os ?? FileSystemOs.current(),
       _tempName = tempName ?? _randomTempName,
       _lockWait = lockWait,
       _onNotice = onNotice;

  /// Suffix marking Windows delete-while-open leftovers — see
  /// [WindowsFileSystemOs], the quirk's home.
  static const String tombstoneSuffix = keys.tombstoneSuffix;

  /// Suffix for in-flight write temp files. A body is filled into a temp
  /// and renamed over the destination only when it is whole, so a failed
  /// or interrupted write never leaves a readable partial object.
  /// Filtered from listings like tombstones; a crash leftover is removed
  /// by [sweepTombstones] once it is a day old.
  static const String writeTempSuffix = keys.writeTempSuffix;

  static const Duration _writeTempMaxAge = Duration(days: 1);

  static final Random _random = Random.secure();

  static String _randomTempName() => [
    for (var i = 0; i < 8; i++)
      _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();

  /// The names [_randomTempName] makes, after the marker: the end of a path
  /// that is a write temp. A file with the marker and any other ending is
  /// not one, and may be a caller's object.
  static final RegExp _writeTempEnd = RegExp(
    '${RegExp.escape(keys.writeTempSuffix)}[0-9a-f]{16}\$',
  );

  bool _isWriteTemp(String path) => _writeTempEnd.hasMatch(_keyForm(path));

  @override
  String get disposeLabel => 'FileSystemBackend';

  @override
  late final BackendCapabilities capabilities = BackendCapabilities(
    volumes: _volumeHost,
    chunkStore: null,
    mover: this,
    storedBytes: _reports,
    conditions: true,
    otherWriters: this,
    verifier: this,
    materializer: this,
    // A folder's fate belongs to the system that placed it, which only the
    // facade knows.
    persistence: null,
  );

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
  final bool _osBackup;
  final FileSystemOs _os;
  final String Function() _tempName;
  bool _osBackupApplied = false;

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

  String get _clockPath => '$_reservedFolder/clock';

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
  /// always: key queue, stripe locks, then the clock's lock ([_tick]), and no
  /// two holders can wait on each other.
  Future<T> _underStripes<T>(
    Iterable<int> stripes,
    Future<T> Function() body, {
    FutureOr<T> Function()? ifAbsent,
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
            held.add(await _os.lockFile(_stripePath(stripe), wait: _lockWait));
          }
          _noticeMissingLocks();
          return await body();
        } finally {
          for (final lock in held.reversed) {
            await lock.release();
          }
        }
      },
    );
  }

  /// Tells [_onNotice], once, that the filesystem has no file locks.
  void _noticeMissingLocks() {
    if (_os.lockSupported || _noticed) return;
    _noticed = true;
    try {
      _onNotice?.call(
        'The filesystem of $_baseDir has no file locks: other processes or '
        'isolates that write to it are not coordinated with this one.',
      );
    } catch (_) {
      // A notice is told, never a reason to fail a write.
    }
  }

  /// Serialises this instance's own reads and writes of the clock file.
  final KeyQueue _clockQueue = KeyQueue();

  /// The clock's file holds the last time issued and the number of commits,
  /// each as eight bytes, least significant first.
  static const int _clockBytes = 16;

  /// Counts one commit and issues its time, which no other commit of the
  /// bucket has had: the later of now and one microsecond past the last time
  /// issued. The caller holds its stripe locks. A clock file that is missing or
  /// short starts from now and zero.
  ///
  /// A commit that [counts] raises the number of commits, and this instance's
  /// own share of it. A commit that does not (the record of the lifecycle
  /// runner) takes its time only.
  Future<DateTime> _tick({bool counts = true}) =>
      _clockQueue.run(_clockPath, () async {
        final lock = await _os.lockFile(_clockPath, wait: _lockWait);
        try {
          final (:last, :commits) = await _readClockFile();
          final now = _os.now().microsecondsSinceEpoch;
          final stamp = last == null || now > last ? now : last + 1;
          final raised = counts ? commits + 1 : commits;
          final bytes = Uint8List(_clockBytes);
          for (var i = 0; i < 8; i++) {
            bytes[i] = (stamp >> (8 * i)) & 0xff;
            bytes[8 + i] = (raised >> (8 * i)) & 0xff;
          }
          await _os.overwriteFile(_clockPath, bytes);
          if (counts) _own++;
          return DateTime.fromMicrosecondsSinceEpoch(stamp, isUtc: true);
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
          final (:last, :commits) = await _readClockFile();
          return commits - _own;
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

  /// The last time issued, null when the file is short, and the commits made.
  /// The caller holds the clock's lock.
  Future<({int? last, int commits})> _readClockFile() async {
    final bytes = await _os.readFile(_clockPath);
    if (bytes.length < _clockBytes) return (last: null, commits: 0);
    int number(int from) {
      var value = 0;
      for (var i = 0; i < 8; i++) {
        value |= bytes[from + i] << (8 * i);
      }
      return value;
    }

    return (last: number(0), commits: number(8));
  }

  /// The last time a commit of this bucket was issued (the epoch for a bucket
  /// that has none) and how many commits it has had. Another instance has
  /// written since a count was read when the count is different now.
  Future<({DateTime last, int commits})> readClock() async {
    checkNotDisposed();
    return _reading('', () async {
      ({int? last, int commits}) clock = (last: null, commits: 0);
      if (await _os.folderExists(_baseDir)) {
        clock = await _clockQueue.run(_clockPath, () async {
          final lock = await _os.lockFile(_clockPath, wait: _lockWait);
          try {
            return await _readClockFile();
          } finally {
            await lock.release();
          }
        });
      }
      return (
        last: DateTime.fromMicrosecondsSinceEpoch(clock.last ?? 0, isUtc: true),
        commits: clock.commits,
      );
    });
  }

  String _file(String key) => '$_baseDir/$key';

  String _sidecarOf(String path) => '$path${keys.sidecarSuffix}';

  /// The key of the file at [path], a path made by [_file].
  String _keyOfPath(String path) => path.substring(_baseDir.length + 1);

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
      return below;
    }
    return null;
  }

  /// Removes [folder] and the folders under it when none holds a file, and
  /// answers null when it did, else the path that stopped it. A file of any
  /// kind (a temp another writer is filling, a metadata file a move has just
  /// prepared) stops it where it is, unless it is a leftover of a crash that
  /// is over a day old: [_removeLeftover] removes that.
  Future<String?> _removeEmptyFolders(String folder) async {
    final entries = await _os.listFolder(folder, recursive: false).toList();
    for (final entry in entries) {
      if (entry.isFile) {
        if (await _removeLeftover(entry.path)) continue;
        return entry.path;
      }
      final stopped = await _removeEmptyFolders(entry.path);
      if (stopped != null) return stopped;
    }
    try {
      await _os.deleteFolder(folder, recursive: false);
    } on FileSystemException {
      return folder;
    }
    return null;
  }

  /// Removes the file at [path] when it is a write temp or a metadata file
  /// with no object beside it, and is over [_writeTempMaxAge] old: a write in
  /// flight is never that old, so no operation can still need it. Answers
  /// whether the file is gone. A file cellar cannot tell is its own is never
  /// removed; see [_removeIfOld].
  Future<bool> _removeLeftover(String path) async {
    final isTemp = _isWriteTemp(path);
    final isOrphanMetadata =
        !isTemp &&
        path.endsWith(keys.sidecarSuffix) &&
        !await _os.fileExists(
          path.substring(0, path.length - keys.sidecarSuffix.length),
        );
    if (!isTemp && !isOrphanMetadata) return false;
    return _removeIfOld(path, isMetadata: isOrphanMetadata);
  }

  /// Removes the file at [path], a write temp or a metadata file with no
  /// object beside it, once it is over [_writeTempMaxAge] old. A metadata
  /// file is read first, and removed only when its whole content is a sidecar
  /// as cellar writes one: a caller's object that version 1.0.0 stored under
  /// such a key is kept. Answers whether the file is gone.
  Future<bool> _removeIfOld(String path, {required bool isMetadata}) async {
    final facts = await _os.statFile(path);
    if (facts == null) return true;
    final cutoff = DateTime.now().subtract(_writeTempMaxAge);
    if (!facts.modified.isBefore(cutoff)) return false;
    if (isMetadata && !Sidecar.isWrittenByCellar(await _os.readFile(path))) {
      return false;
    }
    await _os.deleteFile(path);
    return true;
  }

  /// The folder that holds [path]: everything before its last separator
  /// (`\` counts on Windows paths).
  String _parentOf(String path) {
    final slash = path.lastIndexOf('/');
    final backslash = path.lastIndexOf('\\');
    final cut = slash > backslash ? slash : backslash;
    if (cut < 0) return '.';
    if (cut == 0) return path.substring(0, 1);
    return path.substring(0, cut);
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
    try {
      return await body();
    } on FileSystemException catch (error, stack) {
      Error.throwWithStackTrace(
        _os.isStoreFull(error)
            ? StorageFullError(key, cause: error)
            : WriteError(key, cause: error),
        stack,
      );
    }
  }

  /// Runs [body], a read of [key]: a failed operation is a [ReadError]. A
  /// missing key is the [ObjectNotFoundError] the body decides by existence,
  /// never this.
  Future<T> _reading<T>(String key, Future<T> Function() body) async {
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
    } on FileSystemException {
      if (!await _os.fileExists(source)) throw ObjectNotFoundError(sourceKey);
      rethrow;
    }
  }

  /// Apply the backup exclusion if needed. Called lazily from the first
  /// write so the constructor stays sync. Idempotent.
  ///
  /// Only does work when `osBackup: false` was passed AND the OS has a
  /// backup mechanism. Everywhere else this is a no-op marker flip.
  Future<void> _ensureBackupAttribute() async {
    if (_osBackupApplied) return;
    _osBackupApplied = true;

    // Backup is allowed (default) — nothing to do. OSes without the
    // concept answer false from the seam's default implementation.
    if (_osBackup) return;

    var created = const <String>[];
    try {
      created = await _os.createFolder(_baseDir);
      await _os.excludeFromBackup(_baseDir);
    } catch (_) {
      // Best-effort: never fail a write because the backup flag couldn't
      // be set. The dev gets the safe (backed-up) outcome instead.
    }
    await _flushCreated(created);
  }

  /// Flushes the parent of each folder in [created], so the new folders'
  /// own entries are on the disk.
  Future<void> _flushCreated(List<String> created) =>
      _flushFolders({for (final folder in created) _parentOf(folder)});

  /// Flushes [folders] at the bucket's level, skipping any that is gone:
  /// a folder a delete removed has no entries left to flush.
  Future<void> _flushFolders(Set<String> folders) async {
    final present = [
      for (final folder in folders)
        if (await _os.folderExists(folder)) folder,
    ];
    if (present.isEmpty) return;
    await _os.flush(files: const [], folders: present, level: durability);
  }

  /// Sweep up tombstone files (Windows delete-while-open leftovers), and what
  /// a crash left behind once it is over a day old: write temps, and metadata
  /// files whose object is gone. A metadata file whose object is there is
  /// never removed, whatever its age, and neither is a file that is not
  /// recognisably cellar's own: a name that only resembles a temp's, or a
  /// metadata file whose content is not a sidecar as cellar writes one. Safe
  /// to call any time; a write in flight is never that old.
  ///
  /// It also empties the folders where a delete of a volume and a copy of one
  /// work, which hold only what a crash left: the trash at once, and a staging
  /// folder once it is a day old, since another instance may be filling it.
  ///
  /// A failure is a [WriteError] with an empty key: no object is the cause.
  Future<void> sweepTombstones() async {
    checkNotDisposed();
    await _writing('', () async {
      await _os.sweepTombstones(_baseDir);
      await _sweepWriteTemps();
      await _sweepVolumeSpaces();
      await _sweepHandles();
    });
  }

  /// Walks the objects' files, never the folder of cellar's own files: what an
  /// engine keeps in a volume is not cellar's to judge.
  Future<void> _sweepWriteTemps() async {
    if (!await _os.folderExists(_baseDir)) return;
    final files = <String>{};
    await for (final entry in _os.listFolder(_baseDir, recursive: false)) {
      if (_isReservedName(entry.path)) continue;
      if (entry.isFile) {
        files.add(entry.path);
      } else {
        await for (final inner in _os.listFolder(entry.path, recursive: true)) {
          if (inner.isFile) files.add(inner.path);
        }
      }
    }
    for (final path in files) {
      if (_isWriteTemp(path)) {
        await _removeIfOld(path, isMetadata: false);
      } else if (path.endsWith(keys.sidecarSuffix) &&
          !files.contains(
            path.substring(0, path.length - keys.sidecarSuffix.length),
          )) {
        await _removeIfOld(path, isMetadata: true);
      }
    }
  }

  /// Replaces the object at [path] with [body], and gives the new object
  /// [contentType] and [metadata]. It is the one way a body is replaced, so a
  /// body never lands without its sidecar. The call returns only when the new
  /// object is stored to the bucket's [durability]. The folder of [path] is
  /// created first, and the parent of each folder that creates is flushed
  /// with it.
  ///
  /// The body is either bytes a [_FilledBody] writes into a temp beside
  /// [path], or, for [move], the file of an existing object that is renamed
  /// in. The order is what lets [head] tell old from new after a crash:
  ///
  /// 1. a filled body is written into its temp and flushed, so its size and
  ///    modification time are final before the rename, and holds no key while
  ///    it fills; a moved body is not touched, its bytes are not new, and the
  ///    folders this call created are flushed, since the rename removes the
  ///    source name. Steps 2 to 5 run in the queue for [path] ([_commitObject]):
  ///    two writes of one key commit one after the other, each whole, and the
  ///    last to commit wins;
  /// 2. a sidecar is committed (temp, flush, rename, folder flush) that
  ///    names the body's identity as current and the identity of the body
  ///    now at [path] as previous, with the metadata of each;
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
    required bool held,
    required bool reportChanges,
    required bool ifAbsent,
    required String? ifMatch,
  }) async {
    final created = await _createFolderOf(path);
    final temps = <String>[];
    final bodyPath = '$path$writeTempSuffix${_tempName()}';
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
      await _os.flush(files: [bodyPath], folders: const [], level: durability);
    } catch (_) {
      await _removeTemps(temps);
      rethrow;
    }
    Future<void> commit() => _commitObject(
      path,
      bodyPath: bodyPath,
      crc: crc,
      created: created,
      temps: temps,
      contentType: contentType,
      metadata: metadata,
      reportChanges: reportChanges,
      ifAbsent: ifAbsent,
      ifMatch: ifMatch,
    );
    await (held ? commit() : _queue.run(path, commit));
  }

  /// Creates the folder of [path] and returns the folders it created.
  Future<List<String>> _createFolderOf(String path) async {
    try {
      return await _os.createFolder(_parentOf(path));
    } on FileSystemException {
      // The one failure that is a conflict: a name on the way is an object.
      final above = await _objectAbove(_keyOfPath(path));
      if (above == null) rethrow;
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
    required List<String> created,
    required List<String> temps,
    required String? contentType,
    required Map<String, String> metadata,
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
          created: created,
          temps: temps,
          contentType: contentType,
          metadata: metadata,
          reportChanges: reportChanges,
          ifAbsent: ifAbsent,
          ifMatch: ifMatch,
        );
      });
    } catch (_) {
      if (!locked) await _removeTemps(temps);
      rethrow;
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
  /// moved body keeps its own time.
  Future<void> _commitLocked(
    String path, {
    required String bodyPath,
    required FileFacts? movedFacts,
    required int? crc,
    required bool moved,
    required List<String> created,
    required List<String> temps,
    required String? contentType,
    required Map<String, String> metadata,
    required bool reportChanges,
    bool ifAbsent = false,
    String? ifMatch,
  }) async {
    final folder = _parentOf(path);
    final sidecarPath = _sidecarOf(path);
    var removeSidecar = false;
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
      final stamp = await _tick(counts: !keys.isStateKey(_keyOfPath(path)));
      if (movedFacts != null) {
        bodyFacts = movedFacts;
      } else {
        // The time is set before the facts are taken, and so before the
        // sidecar names the body by them. At the strict level the temp is
        // flushed once more, so the time it carries is on the disk with it.
        await _os.setModified(bodyPath, stamp);
        if (durability == Durability.strict) {
          await _os.flush(
            files: [bodyPath],
            folders: const [],
            level: durability,
          );
        }
        final facts = await _os.statFile(bodyPath);
        if (facts == null) {
          throw FileSystemException('Write temp is gone', bodyPath);
        }
        bodyFacts = facts;
      }
      // The rename of a moved body removes the source name, so the folders
      // this call created are on the disk before it: a crash must not lose
      // the only folder the body is in.
      if (moved) await _flushCreated(created);

      final hasMetadata = contentType != null || metadata.isNotEmpty;
      final hadSidecar = await _os.fileExists(sidecarPath);
      // A bucket with a checksum keeps a sidecar for every object, since the
      // sidecar is where the checksum lives.
      final writesSidecar = hasMetadata || hadSidecar || checksum;
      removeSidecar = !hasMetadata && hadSidecar && !checksum;
      // What the rename replaces, read inside the queue so it is what the
      // previous commit left.
      final oldFacts = reportChanges || writesSidecar
          ? await _os.statFile(path)
          : null;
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
      if (writesSidecar) {
        final old = oldFacts == null
            ? SidecarEntry.none
            : await _entryAt(path, oldFacts);
        var newCrc = crc;
        var oldCrc = oldFacts == null ? null : _crcIfSame(old, oldFacts);
        // A body that cannot be told from the one it replaces by size and
        // time can only be told by its bytes, and a crash between the
        // sidecar and the body rename would otherwise read the wrong
        // metadata. Each side's checksum is read from its file only in this
        // case, and only when the writer does not already have it.
        if (oldFacts != null &&
            oldFacts.size == bodyFacts.size &&
            oldFacts.modified.microsecondsSinceEpoch ==
                bodyFacts.modified.microsecondsSinceEpoch &&
            !old.hasContentOf(contentType, metadata)) {
          newCrc ??= await _crcOf(bodyPath);
          oldCrc ??= await _crcOf(path);
        }
        final sidecar = Sidecar(
          current: SidecarEntry(
            contentType: contentType,
            metadata: metadata,
            body: _identityOf(bodyFacts, crc32: newCrc),
          ),
          previous: SidecarEntry(
            contentType: old.contentType,
            metadata: old.metadata,
            body: oldFacts == null
                ? null
                : _identityOf(oldFacts, crc32: oldCrc),
          ),
        );
        await _commitSidecar(sidecarPath, sidecar, temps, stamp);
        committedSidecar = !hadSidecar;
      }

      try {
        await _os.renameOver(bodyPath, path);
      } on FileSystemException {
        // The other failure that is a conflict: the key's path is a folder.
        // Empty folders left by deleted objects are removed and the rename
        // goes once more; a folder that holds an object is a conflict.
        if (!await _os.folderExists(path)) rethrow;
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
        final stopped = await _removeEmptyFolders(path);
        if (stopped != null) {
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
      await _os.flush(
        files: const [],
        folders: {
          folder,
          for (final c in created) _parentOf(c),
          if (moved) _parentOf(bodyPath),
        }.toList(),
        level: durability,
      );
    } catch (_) {
      await _removeTemps(temps);
      rethrow;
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
    if (removeSidecar) await _os.deleteFile(sidecarPath);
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
    return objectEtag(
      body.modified.microsecondsSinceEpoch,
      (await _os.statFile(_sidecarOf(path)))?.modified.microsecondsSinceEpoch,
    );
  }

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

  /// Writes [sidecar] to [sidecarPath] the way a body is written: a temp
  /// that carries [stamp] as its modification time, flushed, renamed over,
  /// and the folder flushed. The temp joins [temps] so a failure can remove
  /// it.
  Future<void> _commitSidecar(
    String sidecarPath,
    Sidecar sidecar,
    List<String> temps,
    DateTime stamp,
  ) async {
    final temp = '$sidecarPath$writeTempSuffix${_tempName()}';
    temps.add(temp);
    await _os.writeFile(temp, Uint8List.fromList(sidecar.encode()));
    await _os.setModified(temp, stamp);
    await _os.flush(files: [temp], folders: const [], level: durability);
    await _os.renameOver(temp, sidecarPath);
    await _flushFolders({_parentOf(sidecarPath)});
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

  /// The checksum [entry] holds for the body with [facts], when it is that
  /// body.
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
        await _checkCondition(
          file,
          ifAbsent: options.ifAbsent,
          ifMatch: options.ifMatch,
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
            } catch (_) {
              try {
                await sink.close();
              } on FileSystemException {
                // The sink may already be broken; removing the temp is what
                // matters.
              }
              rethrow;
            }
            return crc?.value;
          }),
          contentType: options.contentType,
          metadata: options.metadata,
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
      await _checkCondition(
        file,
        ifAbsent: options.ifAbsent,
        ifMatch: options.ifMatch,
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
        holdWhileFilling: true,
        ifAbsent: options.ifAbsent,
        ifMatch: options.ifMatch,
      );
    });
  }

  // ── Read ──

  @override
  Stream<List<int>> readStream(String key) async* {
    checkNotDisposed();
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
      } on FileSystemException {
        // Subtype varies by substrate (PathNotFoundException on the real
        // filesystem, base FileSystemException on dart:io-compatible
        // stand-ins) — decide not-found by existence, then rethrow.
        if (!await _os.fileExists(path)) throw ObjectNotFoundError(key);
        rethrow;
      }
    });
    if (kept != null) await _checkRead(key, path, kept, Crc32.of(bytes));
    return bytes;
  }

  /// The body at [path] as it is now and the checksum kept with it; null when
  /// there is no body or no checksum for it. Taken before a read, so the read
  /// can tell a body that was replaced meanwhile from a damaged one.
  Future<({FileFacts facts, int crc})?> _keptCrc(String path) async {
    final facts = await _os.statFile(path);
    if (facts == null) return null;
    final crc = _crcIfSame(await _entryAt(path, facts), facts);
    return crc == null ? null : (facts: facts, crc: crc);
  }

  /// Throws [CorruptedObjectError] when the bytes of a whole read, whose CRC-32
  /// is [actual], are not the body that [kept] names. A body that is gone or
  /// has another identity now was replaced while it was read: the reader got
  /// a whole body, so the read stands.
  Future<void> _checkRead(
    String key,
    String path,
    ({FileFacts facts, int crc}) kept,
    int actual,
  ) async {
    if (actual == kept.crc) return;
    final now = await _reading(key, () => _os.statFile(path));
    if (now == null || !_sameBody(now, kept.facts)) return;
    throw CorruptedObjectError(key, cause: _mismatch(actual, kept.crc));
  }

  static String _mismatch(int actual, int kept) =>
      'the stored bytes have CRC-32 ${Crc32.text(actual)}, but the checksum '
      'kept with the object is ${Crc32.text(kept)}';

  /// How many times [verify] starts over when the object is replaced while it
  /// is read.
  static const int _verifyAttempts = 4;

  @override
  Future<VerifyOutcome> verify(String key) async {
    checkNotDisposed();
    final path = _file(key);
    return _reading(key, () async {
      for (var attempt = 0; attempt < _verifyAttempts; attempt++) {
        final facts = await _os.statFile(path);
        if (facts == null) throw ObjectNotFoundError(key);
        final kept = _crcIfSame(await _entryAt(path, facts), facts);
        if (kept == null) {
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
        } on FileSystemException {
          if (!await _os.fileExists(path)) throw ObjectNotFoundError(key);
          rethrow;
        }
        if (actual == kept) return VerifyOutcome.verified;
        final now = await _os.statFile(path);
        if (now == null) throw ObjectNotFoundError(key);
        if (_sameBody(now, facts)) {
          throw CorruptedObjectError(key, cause: _mismatch(actual, kept));
        }
      }
      throw ReadError(
        key,
        cause: StateError(
          'the object was replaced during each of $_verifyAttempts checks',
        ),
      );
    });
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
      } on FileSystemException {
        // Same substrate-varying subtype as in read() — decide by existence.
        if (!await _os.fileExists(_file(key))) throw ObjectNotFoundError(key);
        rethrow;
      }
    });
  }

  // ── Metadata ──

  @override
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    return _reading(key, () async {
      final path = _file(key);
      final stat = await _os.statFile(path);
      if (stat == null) return null;
      final (:entry, :sidecarModified) = await _readEntry(path, stat);
      return ObjectInfo(
        key: key,
        size: stat.size,
        contentType: entry.contentType,
        metadata: entry.metadata,
        lastModified: stat.modified.toUtc(),
        encrypted: false,
        etag: objectEtag(stat.modified.microsecondsSinceEpoch, sidecarModified),
      );
    });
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
              await _tick(counts: !keys.isStateKey(key));
              _reports.changing(key, before: facts.size);
              var after = facts.size;
              try {
                await _os.deleteFile(file);
                after = 0;
                await _flushFolders({_parentOf(file)});
              } finally {
                _reports.changed(key, before: facts.size, after: after);
              }
            }
            if (await _os.fileExists(sidecar)) {
              await _os.deleteFile(sidecar);
              await _flushFolders({_parentOf(sidecar)});
            }
          },
        ),
      ),
    );
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    // Holds every path under the prefix, so a commit of one lands before the
    // delete starts or after it ends, never between its sidecar and its
    // rename; and every stripe, so no other instance commits meanwhile.
    await _writing(
      prefix,
      () => _queue.runPrefix(
        '$_baseDir/$prefix',
        () => _underStripes(
          [for (var i = 0; i < _stripeCount; i++) i],
          ifAbsent: () {},
          () async {
            // Before the work and after it: a count that began in between is
            // spoiled by the second, also when the work fails part way.
            _reports.unknown(prefix);
            try {
              await _tick();
              await _deletePrefix(prefix);
            } finally {
              _reports.unknown(prefix);
            }
          },
        ),
      ),
    );
  }

  Future<void> _deletePrefix(String prefix) async {
    // Empty prefix = wipe everything — but delete the CHILDREN, never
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
            if (!_isReservedName(entry.path)) entry,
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
      await _deleteSubtree('$_baseDir/$prefix', changed);
      await _flushFolders(changed);
      return;
    }
    // Bare prefix — RAW semantics: the object at `prefix` itself, the
    // subtree under `prefix/`, and every sibling entry sharing the
    // partial segment (photos → photos_old/, photos2, photos2.meta.json).
    final parent =
        '$_baseDir/${prefix.substring(0, prefix.lastIndexOf('/') + 1)}';
    if (!await _os.folderExists(parent)) return;
    final fullPrefix = _keyForm('$_baseDir/$prefix');
    final entries = [
      await for (final entry in _os.listFolder(parent, recursive: false))
        if (_keyForm(entry.path).startsWith(fullPrefix)) entry,
    ];
    await _deleteFiles([
      for (final entry in entries)
        if (entry.isFile) entry.path,
    ]);
    for (final entry in entries) {
      if (!entry.isFile) await _deleteSubtree(entry.path, changed);
    }
    await _flushFolders(changed);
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
        } on FileSystemException {
          // A write temp is no object, and one that cannot be deleted is in
          // use (Windows refuses a file its writer has open): it is left to
          // its writer, which commits after this delete or removes it, and
          // to the sweep of old temps at open when the writer died.
          if (!_isWriteTemp(file)) rethrow;
        }
      }
      await _flushFolders({for (final file in phase) _parentOf(file)});
    }
  }

  /// Recursive directory delete honoring Windows tombstones: try the fast
  /// whole-tree delete; when held files block it (Windows), fall back to
  /// per-file safe deletes and a best-effort rmdir. Adds [dir]'s parent to
  /// [changed]; the folders that lost a file in the fallback are flushed by
  /// [_deleteFiles].
  Future<void> _deleteSubtree(String dir, Set<String> changed) async {
    if (!await _os.folderExists(dir)) return;
    final parent = _parentOf(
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

  @override
  Future<List<ObjectInfo>> list(String prefix) async {
    checkNotDisposed();
    return _reading(prefix, () async {
      final keys = await _walkKeys(prefix).toList();
      final results = <ObjectInfo>[];
      for (var i = 0; i < keys.length; i += _batch) {
        final infos = await Future.wait([
          for (final key in keys.skip(i).take(_batch)) head(key),
        ]);
        results.addAll([
          for (final info in infos)
            if (info != null) info,
        ]);
      }
      return results;
    });
  }

  /// A page walks the tree in a fixed order: within a folder, entry names
  /// sorted by code unit, files and folders together, a folder's content
  /// where its name falls. That is not key order (`dir.k` sorts before
  /// `dir/k` as a key and after it in the walk), and no order is promised.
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
  /// batches, and no sidecar is read. The memory is the names of one folder
  /// for each level of depth the walk is in: a single folder that holds a very
  /// large number of objects is held as that many names while it is walked.
  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  }) async {
    checkNotDisposed();
    validatePageLimit(limit);
    final after = _cursorKey(cursor, prefix);
    return _reading(prefix, () async {
      final keys = <String>[];
      var more = false;
      await for (final key in _walkKeys(prefix, after: after)) {
        if (keys.length == limit) {
          more = true;
          break;
        }
        keys.add(key);
      }
      final entries = <ObjectEntry>[];
      for (var i = 0; i < keys.length; i += _batch) {
        final batch = keys.skip(i).take(_batch).toList();
        final facts = await Future.wait([
          for (final key in batch) _os.statFile(_file(key)),
        ]);
        for (var j = 0; j < batch.length; j++) {
          final fact = facts[j];
          if (fact == null) continue; // deleted since the walk saw it
          entries.add(
            ObjectEntry(
              key: batch[j],
              storedBytes: fact.size,
              lastModified: fact.modified.toUtc(),
            ),
          );
        }
      }
      return ListPage(
        entries: entries,
        cursor: more ? '$_cursorTag${keys.last}' : null,
      );
    });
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
    final (sourceFacts, entry) = await _reading(sourceKey, () async {
      final sourceFacts = await _os.statFile(source);
      if (sourceFacts == null) throw ObjectNotFoundError(sourceKey);
      return (sourceFacts, await _entryAt(source, sourceFacts));
    });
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
            final (facts, entry) = await _reading(sourceKey, () async {
              final sourceFacts = await _os.statFile(source);
              if (sourceFacts == null) throw ObjectNotFoundError(sourceKey);
              return (sourceFacts, await _entryAt(source, sourceFacts));
            });
            await _commitLocked(
              dest,
              bodyPath: source,
              movedFacts: facts,
              crc: _crcIfSame(entry, facts),
              moved: true,
              created: await _createFolderOf(dest),
              temps: [],
              contentType: entry.contentType,
              metadata: entry.metadata,
              reportChanges: true,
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

  // ── Internal: metadata sidecar ──

  /// The content type and metadata of the body at [path], which has
  /// [facts]; the caller took them just now. A sidecar that is absent or is
  /// not a JSON object says nothing, and is left where it is: the next
  /// write of the key replaces it.
  ///
  /// The entry's body is the identity the sidecar gave the answer by: the
  /// body's own when it matched, else the current entry's.
  Future<SidecarEntry> _entryAt(String path, FileFacts facts) async =>
      (await _readEntry(path, facts)).entry;

  /// [_entryAt] with the modification time of the sidecar it read, in
  /// microseconds since the epoch, null when there is none. The time is taken
  /// before the sidecar is read, so a sidecar replaced in between gives an
  /// older time than the content: an etag made from it never matches the
  /// object after the change.
  Future<({SidecarEntry entry, int? sidecarModified})> _readEntry(
    String path,
    FileFacts facts,
  ) async {
    final sidecarPath = _sidecarOf(path);
    final sidecarFacts = await _os.statFile(sidecarPath);
    if (sidecarFacts == null) {
      return (entry: SidecarEntry.none, sidecarModified: null);
    }
    final Uint8List raw;
    try {
      raw = await _os.readFile(sidecarPath);
    } on FileSystemException {
      // Deleted between the check and the read.
      if (!await _os.fileExists(sidecarPath)) {
        return (entry: SidecarEntry.none, sidecarModified: null);
      }
      rethrow;
    }
    final sidecarModified = sidecarFacts.modified.microsecondsSinceEpoch;
    final sidecar = Sidecar.parse(raw);
    if (sidecar == null) {
      return (entry: SidecarEntry.none, sidecarModified: sidecarModified);
    }
    return (
      entry: await sidecar.resolve(
        size: facts.size,
        modified: facts.modified.microsecondsSinceEpoch,
        bodyCrc32: () => _crcOf(path),
      ),
      sidecarModified: sidecarModified,
    );
  }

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
    if (contentType == null && metadata.isEmpty && !checksum) {
      if (!await _os.fileExists(sidecarPath)) return;
      await _tick(counts: !keys.isStateKey(_keyOfPath(path)));
      await _os.deleteFile(sidecarPath);
      await _flushFolders({_parentOf(sidecarPath)});
      return;
    }
    final current = await _entryAt(path, facts);
    final stamp = await _tick(counts: !keys.isStateKey(_keyOfPath(path)));
    final temps = <String>[];
    try {
      await _commitSidecar(
        sidecarPath,
        Sidecar(
          current: SidecarEntry(
            contentType: contentType,
            metadata: metadata,
            body: _identityOf(facts, crc32: _crcIfSame(current, facts)),
          ),
        ),
        temps,
        stamp,
      );
    } catch (_) {
      await _removeTemps(temps);
      rethrow;
    }
  }

  // ── Internal: key listing (excludes .meta.json sidecars + tombstones) ──

  /// Platform path → key form. Directory.list returns `\`-separated
  /// paths on Windows; keys are always `/`-separated (the grammar forbids
  /// `\`), so both prefix filtering and key reconstruction compare in
  /// key form.
  String _keyForm(String path) => path.replaceAll('\\', '/');

  /// Whether [path], an entry of the bucket's root folder, is the folder of
  /// cellar's own files.
  bool _isReservedName(String path) =>
      _keyForm(path).split('/').last == keys.reservedFolderName;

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
  Stream<String> _walkKeys(String prefix, {String? after}) async* {
    final slash = prefix.lastIndexOf('/') + 1;
    final relative = prefix.substring(0, slash);
    final parent = '$_baseDir/$relative';
    if (!await _os.folderExists(parent)) return;
    yield* _walkFolder(
      parent,
      relative,
      partial: prefix.substring(slash),
      after: after?.substring(relative.length).split('/'),
    );
  }

  /// The keys in the folder [folder], whose own key path is [relative] (empty
  /// or ending in `/`), taking only the names that begin with [partial].
  /// [after] is the rest of the cursor's components below this folder; null
  /// when everything here comes after the cursor.
  Stream<String> _walkFolder(
    String folder,
    String relative, {
    required String partial,
    required List<String>? after,
  }) async* {
    final entries = <(String, FolderEntry)>[];
    try {
      await for (final entry in _os.listFolder(folder, recursive: false)) {
        final name = _keyForm(entry.path).split('/').last;
        if (name.startsWith(partial)) entries.add((name, entry));
      }
    } on FileSystemException {
      // A folder removed since the walk reached it holds no keys.
      if (!await _os.folderExists(folder)) return;
      rethrow;
    }
    entries.sort((a, b) => a.$1.compareTo(b.$1));
    final resume = after?.first;
    for (final (name, entry) in entries) {
      if (relative.isEmpty && name == keys.reservedFolderName) continue;
      List<String>? below;
      if (resume != null) {
        final order = name.compareTo(resume);
        if (order < 0) continue;
        if (order == 0) {
          // The cursor's own name: a file was the cursor and is done; a folder
          // on the path to the cursor is entered and resumed inside.
          if (entry.isFile || after!.length == 1) continue;
          below = after.sublist(1);
        }
      }
      if (entry.isFile) {
        if (_isUserFile(_keyForm(entry.path))) yield '$relative$name';
      } else {
        yield* _walkFolder(
          entry.path,
          '$relative$name/',
          partial: '',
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
    bool exclusive = false,
  }) async {
    checkNotDisposed();
    final file = _file(key);
    final present = await _reading(key, () => _os.fileExists(file));
    if (!present) throw ObjectNotFoundError(key);

    // The handle is counted before anything is awaited, so the lease cannot
    // be removed between its creation and the handle's folder.
    _liveHandles++;
    try {
      await (exclusive ? _writing(key, _holdLease) : _reading(key, _holdLease));
      final folder = '$_handlesFolder/$_handleInstance/${_handleCounter++}';
      final path = '$folder/${file.split('/').last}';
      final MaterializedFile? handle;
      try {
        handle = exclusive
            ? await _copyHandle(key, file, folder, path)
            : await _linkHandle(key, file, folder, path);
      } catch (_) {
        await _removeHandle(folder, path);
        rethrow;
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
          key: key,
          isSnapshot: true,
          dispose: held.close,
        );
      }
      _noticeMissingLinks();
      return MaterializedFile(
        path: _os.systemPath(file),
        key: key,
        isSnapshot: false,
        dispose: () async {},
      );
    } catch (_) {
      await _uncountHandle();
      rethrow;
    }
  }

  /// Takes one handle off the count and lets the lease follow. A failure of
  /// the lease here is not this handle's: with other handles still counted it
  /// is the making of their lease, which their own call asks for again.
  Future<void> _uncountHandle() async {
    _liveHandles--;
    try {
      await _holdLease();
    } on FileSystemException {
      // The handle that needs the lease asks for it itself.
    }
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
        } on FileSystemException {
          if (!await _os.fileExists(file)) throw ObjectNotFoundError(key);
          rethrow;
        }
      });

  MaterializedFile _handle(String key, String folder, String path) {
    return MaterializedFile(
      path: _os.systemPath(path),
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

  /// Tells [_onNotice], once, that the handle is the object's own path: the
  /// filesystem makes no hard links and the system gives an open file no path.
  void _noticeMissingLinks() {
    if (_linksNoticed) return;
    _linksNoticed = true;
    try {
      _onNotice?.call(
        'The filesystem of $_baseDir makes no hard links and this system '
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
  // `handles/<instance>/<n>/<name>`, under the reserved folder: one folder
  // per backend object, one per handle, so a handle never names another's
  // file. `handles/<instance>/lease` says the instance is alive: a timer
  // touches it while any handle is held, and the sweep of another instance
  // removes an instance folder whose lease is a day old.

  static const String _handlesFolderName = 'handles';

  /// How often the lease of the backend object's handles is touched while one
  /// is held; the sweep removes a lease after a day.
  @visibleForTesting
  static Duration handleLeasePeriod = const Duration(minutes: 10);

  String get _handlesFolder => '$_reservedFolder/$_handlesFolderName';

  String? _handleInstance;
  int _handleCounter = 0;
  int _liveHandles = 0;
  bool _linksNoticed = false;
  bool _leaseHeld = false;
  Timer? _leaseTimer;

  /// Serialises the creation and the removal of the lease, so a dispose that
  /// takes the count to zero never removes the lease a new handle just made.
  final KeyQueue _leaseQueue = KeyQueue();

  String get _leasePath => '$_handlesFolder/$_handleInstance/lease';

  /// Makes the lease exist while a handle is counted, and removes it, with
  /// its timer and the instance folder, once none is.
  Future<void> _holdLease() => _leaseQueue.run(_handlesFolder, () async {
    if (_liveHandles > 0 && !_leaseHeld) {
      final instance = _handleInstance ??= _randomTempName();
      try {
        await _os.createFolder('$_handlesFolder/$instance');
        await _os.writeFile(_leasePath, Uint8List(0));
      } on FileSystemException {
        await _removeLease();
        rethrow;
      }
      _leaseHeld = true;
      _leaseTimer = Timer.periodic(handleLeasePeriod, (_) {
        unawaited(_touchLease());
      });
    } else if (_liveHandles == 0 && _leaseHeld) {
      _leaseHeld = false;
      _leaseTimer?.cancel();
      _leaseTimer = null;
      await _removeLease();
    }
  });

  /// Removes the lease and the instance folder, not recursively; a failure
  /// is swallowed and the sweep of another instance removes what is left.
  Future<void> _removeLease() async {
    try {
      await _os.deleteFile(_leasePath);
      await _os.deleteFolder(
        '$_handlesFolder/$_handleInstance',
        recursive: false,
      );
    } on FileSystemException {
      // Left for the sweep.
    }
  }

  Future<void> _touchLease() async {
    try {
      await _os.setModified(_leasePath, DateTime.now());
    } on FileSystemException {
      // The next touch tries again.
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

  /// The name of an incarnation folder: `.v` and 16 lower-case hex digits.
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
  String _volumeFolder(String key) => '$_volumesFolder/$key';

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
  ) {
    if (identical(other, this) || other._baseDir == _baseDir) {
      return _underVolumeLock(body);
    }
    final (first, second) = _baseDir.compareTo(other._baseDir) < 0
        ? (this, other)
        : (other, this);
    return first._underVolumeLock(() => second._underVolumeLock(body));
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
        final name = _keyForm(entry.path).split('/').last;
        if (!entry.isFile && _incarnationName.hasMatch(name)) names.add(name);
      }
    } on FileSystemException {
      if (!await _os.folderExists(folder)) return const [];
      rethrow;
    }
    names.sort();
    return [for (final name in names) '$folder/$name'];
  }

  Future<Volume> _volumeCreate(String key) async {
    checkNotDisposed();
    keys.validateKeyForWrite(key);
    final path = await _writing(key, () async {
      await _ensureBackupAttribute();
      return _underVolumeLock(() async {
        final existing = await _incarnationOf(key);
        if (existing != null) return existing;
        final fresh = '${_volumeFolder(key)}/.v${_randomTempName()}';
        final created = await _os.createFolder(fresh);
        await _flushCreated(created);
        return fresh;
      });
    });
    return VolumeDirectory(key: key, path: _os.systemPath(path));
  }

  Future<List<String>> _volumeKeys(String prefix) async {
    checkNotDisposed();
    keys.validatePrefix(prefix);
    return _reading(prefix, () async {
      final slash = prefix.lastIndexOf('/') + 1;
      final relative = prefix.substring(0, slash);
      final found = <String>{};
      // An incarnation is never entered: what an engine keeps in it is not a
      // key. Any other folder may hold more keys below it.
      Future<void> walk(String folder, String below) async {
        final folders = <FolderEntry>[];
        try {
          await for (final entry in _os.listFolder(folder, recursive: false)) {
            if (!entry.isFile) folders.add(entry);
          }
        } on FileSystemException {
          if (!await _os.folderExists(folder)) return;
          rethrow;
        }
        for (final entry in folders) {
          final name = _keyForm(entry.path).split('/').last;
          if (_incarnationName.hasMatch(name)) {
            if (below.isNotEmpty) {
              found.add(below.substring(0, below.length - 1));
            }
          } else {
            await walk(entry.path, '$below$name/');
          }
        }
      }

      final start = '$_volumesFolder/$relative';
      if (await _os.folderExists(start)) await walk(start, relative);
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
    } on FileSystemException {
      if (!await _os.folderExists(folder)) return 0;
      rethrow;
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
    final trash =
        '$_trashFolder/${_keyForm(incarnation).split('/').last.substring(2)}';
    await _flushCreated(await _os.createFolder(_trashFolder));
    try {
      await _os.renameFolder(incarnation, trash);
    } on FileSystemException catch (error) {
      if (_os.isFolderInUse(error)) throw VolumeInUseError([key]);
      rethrow;
    }
    await _flushFolders({_parentOf(incarnation), _trashFolder});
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
      try {
        await _os.deleteFolder(folder, recursive: false);
      } on FileSystemException {
        break;
      }
      folder = _parentOf(folder);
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
    keys.validateKeyForWrite(destKey);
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
        });
      } catch (_) {
        await dest._discardStaging(staging);
        rethrow;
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
    final staging = '${dest._stagingFolder}/${_randomTempName()}';
    try {
      final created = await dest._os.createFolder(staging);
      final folders = <String>{staging, ...created};
      final copied = <String>[];
      final root = _keyForm(source);
      final entries = [
        await for (final entry in _os.listFolder(source, recursive: true))
          entry,
      ]..sort((a, b) => a.path.compareTo(b.path));
      for (final entry in entries) {
        final path = '$staging${_keyForm(entry.path).substring(root.length)}';
        if (entry.isFile) {
          await _os.copyFile(entry.path, path);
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
        for (final folder in created) _parentOf(folder),
      });
      return staging;
    } catch (error) {
      await dest._discardStaging(staging);
      // Another instance deleted the volume while it was copied: the key has
      // none now, and the listing or the copy that failed says nothing more.
      if (error is FileSystemException && !await _os.folderExists(source)) {
        throw ObjectNotFoundError(key);
      }
      rethrow;
    }
  }

  /// The size and modification time of every file under [folder], by its path
  /// below it. A folder that is gone by the time it is listed has none.
  Future<Map<String, FileFacts>> _treeFacts(String folder) async {
    final root = _keyForm(folder);
    final facts = <String, FileFacts>{};
    try {
      await for (final entry in _os.listFolder(folder, recursive: true)) {
        if (!entry.isFile) continue;
        final stat = await _os.statFile(entry.path);
        if (stat != null) {
          facts[_keyForm(entry.path).substring(root.length)] = stat;
        }
      }
    } on FileSystemException {
      if (!await _os.folderExists(folder)) return const {};
      rethrow;
    }
    return facts;
  }

  bool _sameFacts(Map<String, FileFacts> a, Map<String, FileFacts> b) {
    if (a.length != b.length) return false;
    for (final MapEntry(:key, :value) in a.entries) {
      final other = b[key];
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
    final id = _keyForm(staging).split('/').last;
    final folder = _volumeFolder(destKey);
    await _flushCreated(await _os.createFolder(folder));
    try {
      await _os.renameFolder(staging, '$folder/.v$id');
    } on FileSystemException {
      if (!await _os.folderExists(staging)) throw removed;
      rethrow;
    }
    await _flushFolders({folder, _stagingFolder});
  }

  /// Removes the staged folder [staging], best effort: the sweep at open
  /// removes what stays.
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
    keys.validateKeyForWrite(destKey);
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
          try {
            trashed.add((this, await _trashIncarnation(key, crossing)));
          } on VolumeInUseError {
            // The source cannot go from under an engine: take the committed
            // copy back, so the move has changed nothing.
            final made = await dest._incarnationOf(destKey);
            if (made != null) {
              trashed.add((dest, await dest._trashIncarnation(destKey, made)));
            }
            rethrow;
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

  /// The move of [_volumeMoveTo], run holding the volume lock of both buckets:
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
    await dest._flushCreated(await dest._os.createFolder(folder));
    try {
      await _os.renameFolder(source, target);
    } on FileSystemException catch (error) {
      if (_os.isFolderInUse(error)) throw VolumeInUseError([key]);
      if (!_os.isCrossDevice(error)) rethrow;
      return source;
    }
    await _flushFolders({_parentOf(source)});
    await dest._flushFolders({folder});
    await _removeEmptyKeyFolders(key);
    return null;
  }

  /// Removes the contents of the trash and the staging folders, since nothing
  /// else puts anything there. What a delete left in the trash goes at once. A
  /// staging folder is another instance's copy that may still be filling it, so
  /// it goes only when it is over a day old, as a write temp does: a folder that
  /// has taken no entry for that long is a copy that died. A copy that is
  /// swept this late finds its staged folder gone and fails. A file a dead
  /// engine's process still holds stays for the next open.
  Future<void> _sweepVolumeSpaces() async {
    final cutoff = _os.now().subtract(_writeTempMaxAge);
    for (final folder in [_trashFolder, _stagingFolder]) {
      if (!await _os.folderExists(folder)) continue;
      final entries = [
        await for (final entry in _os.listFolder(folder, recursive: false))
          entry,
      ];
      for (final entry in entries) {
        try {
          if (folder == _stagingFolder) {
            final modified = entry.isFile
                ? (await _os.statFile(entry.path))?.modified
                : await _os.statFolder(entry.path);
            if (modified == null || !modified.isBefore(cutoff)) continue;
          }
          if (entry.isFile) {
            await _os.deleteFile(entry.path);
          } else {
            await _os.deleteFolder(entry.path, recursive: true);
          }
        } on FileSystemException {
          // Left for the next open.
        }
      }
      await _flushFolders({folder});
    }
  }

  /// Removes the instance folders of handles, those of backend objects that
  /// died, whose lease is a day old by the rule and the clock of
  /// [_removeIfOld]; a folder with no lease is judged by its own time. This
  /// object's own folder stays whatever its age.
  Future<void> _sweepHandles() async {
    if (!await _os.folderExists(_handlesFolder)) return;
    final cutoff = DateTime.now().subtract(_writeTempMaxAge);
    final instances = [
      await for (final entry in _os.listFolder(
        _handlesFolder,
        recursive: false,
      ))
        if (!entry.isFile) entry.path,
    ];
    for (final path in instances) {
      if (path.substring(_parentOf(path).length + 1) == _handleInstance) {
        continue;
      }
      try {
        final modified =
            (await _os.statFile('$path/lease'))?.modified ??
            await _os.statFolder(path);
        if (modified == null || !modified.isBefore(cutoff)) continue;
        await _os.deleteFolder(path, recursive: true);
      } on FileSystemException {
        // Left for the next sweep.
      }
    }
  }

  // ── Lifecycle ──

  @override
  Future<void> dispose() async {
    // A handle stays valid until its dispose, and the sweep of another
    // instance removes what is never released; dispose only stops the lease
    // timer and arms the guard so use-after-dispose fails fast instead of
    // racing a torn-down owner.
    _leaseTimer?.cancel();
    _leaseTimer = null;
    markDisposed();
  }
}

/// Bytes [FileSystemBackend._replaceObject] writes into a temp beside the key.
/// [fill] returns the CRC-32 of the bytes it wrote, or null when the operating
/// system copied them or `wantCrc` is false: no sidecar will hold a checksum,
/// so the bytes are not walked for one.
final class _FilledBody {
  _FilledBody(this.fill);

  final Future<int?> Function(String tempPath, {required bool wantCrc}) fill;
}

/// An error of the stream a caller handed to [FileSystemBackend.writeStream],
/// carried through the write wrapper so it reaches the caller unconverted.
class _CallerStreamFailure implements Exception {
  _CallerStreamFailure(this.error, this.stack);

  final Object error;
  final StackTrace stack;
}

/// The volumes a [FileSystemBackend] hosts. A host of its own, not the backend
/// itself, since the backend's `delete` is an object's.
final class _FileSystemVolumes implements VolumeHost {
  _FileSystemVolumes(this._backend);

  final FileSystemBackend _backend;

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

  static FileSystemBackend _destination(VolumeHost dest) {
    if (dest is _FileSystemVolumes) return dest._backend;
    throw ArgumentError.value(
      dest,
      'dest',
      'a filesystem volume can only be copied or moved to a filesystem host',
    );
  }
}
