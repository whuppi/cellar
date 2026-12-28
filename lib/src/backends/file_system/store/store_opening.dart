import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/format/file_system_format.dart'
    show
        fileSystemFormatVersion,
        readFileSystemFormatMark,
        writeFileSystemFormatMark;
import 'package:cellar/src/backends/file_system/format/file_system_ladder.dart'
    show runFileSystemSchemaRungs;
import 'package:cellar/src/backends/file_system/store/backup_setting.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/failure_mapping.dart';
import 'package:cellar/src/backends/file_system/store/caller_sources.dart';
import 'package:cellar/src/backends/file_system/store/leftover_sweep.dart';
import 'package:cellar/src/backends/file_system/store/names_upgrade.dart';
import 'package:cellar/src/backends/file_system/store/owners.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_flush.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/format/mark_law.dart' show buildMinorOf;
import 'package:cellar/src/format/record_check.dart' show Carried;
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/caller_stream.dart';
import 'package:cellar/src/rules/error_rekeying.dart';

/// The opening step every operation waits for, and the format mark.
final class StoreOpening {
  /// Made once by the backend, after the parts it works with.
  StoreOpening({
    required this._backup,
    required this._context,
    required this._flusher,
    required this._gate,
    required this._leftovers,
    required this._names,
    required this._owners,
    required this._paths,
    required this._failures,
  });
  final BackupSetting _backup;
  final StoreContext _context;
  final StoreFlush _flusher;
  final CommitGate _gate;
  final LeftoverSweep _leftovers;
  final NamesUpgrade _names;
  final Owners _owners;
  final StorePaths _paths;
  final FailureMapping _failures;

  /// The one-time opening step, started at the first operation. The native
  /// backend's operations wait for it.
  Future<void>? _opening;

  /// Whether this instance has written or read the current format mark.
  bool formatMarked = false;

  /// The format the store was born at, once its opening read the mark.
  int? storeBorn;

  /// The minor the mark its opening read records; 0 when it has none.
  int storeMinor = 0;

  /// The minor a mark this instance writes records: never below the store's,
  /// and never below this build's.
  int get markMinor {
    final build = buildMinorOf('file_system');
    return storeMinor > build ? storeMinor : build;
  }

  /// Unknown fields of the mark its opening read, kept on a rewrite.
  Carried storeCarried = Carried.none;

  /// The one-time opening step, started by the first operation; every operation
  /// waits for it, and a failure names [key], the key or prefix of its call. An
  /// error about the format mark keeps the mark's own path. The step is a call
  /// in flight of its own: a stream that nobody listens to starts it, and no
  /// other call then tells [idle] that it runs.
  Future<void> ready(String key) =>
      namingFailedOpening(key, () => _opening ??= _counted(_runOpening));

  /// Runs the schema rungs, the open sweep and applies the backup setting,
  /// once. A failure clears the step so the next operation tries again.
  Future<void> _runOpening() async {
    _names.ranThisOpen = false;
    try {
      await _failures.opening(() async {
        await _gate.checkEpoch();
        await _runSchemaRungs();
        await _leftovers.sweep(atOpen: true);
        await _backup.applyAtOpen();
      });
    } catch (error, stack) {
      _opening = null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Runs the schema rungs on an existing store and says whether it already
  /// carries the current format mark. A folder that does not exist yet gets
  /// its mark at its first write. A present mark that cannot be read throws
  /// CorruptedRecordError: the opening fails and the next operation retries
  /// it, and nothing is written.
  Future<void> _runSchemaRungs() async {
    if (!await _context.os.folderExists(_context.baseDir)) return;
    // A build that may not change the store leaves its names as they are.
    if (await _gate.mayFillOrNull() == null) return;
    final rungs = await runFileSystemSchemaRungs(
      os: _context.os,
      reservedFolder: _paths.reservedFolder,
      namesRung: _names.renameAll,
      markRung: _markAfterNames,
    );
    formatMarked = rungs.marked;
    storeBorn = rungs.born;
    storeMinor = rungs.minor;
    storeCarried = rungs.carried;
  }

  /// The mark part of rung 2, after the names were renamed. It runs under
  /// every stripe and the volume lock, after a re-read
  /// of the mark: a mark another instance wrote meanwhile stands. The renames
  /// were flushed before the locks were released, so the mark never reaches the
  /// disk ahead of a name it would hide. Answers whether the mark is there.
  Future<bool> _markAfterNames() async {
    var marked = false;
    try {
      await _gate.changing(
        [for (var i = 0; i <= CommitGate.stripeCount; i++) i],
        (change) async {
          final mark = await readFileSystemFormatMark(
            _context.os,
            _paths.reservedFolder,
          );
          if (mark.version < fileSystemFormatVersion) {
            // The new mark says what the store was: the opening sets these only
            // after its rungs, and this one writes before that.
            storeBorn = mark.born;
            storeMinor = mark.minor;
            storeCarried = mark.carried;
            await ensureFormatMark(held: change);
          }
          marked = true;
        },
        wait: NamesUpgrade.lockWait,
      );
    } on FileSystemException catch (error) {
      // The names are in their format: the mark is only a record of it, and a
      // later open or write writes it. A volume that cannot take it still
      // opens.
      tell(
        () => _context.onNotice?.call(
          StorageNotice('cellar: could not write the format mark: $error'),
        ),
      );
    }
    return marked;
  }

  /// Forgets what this instance knows of the store's mark and format and its
  /// base pass, so the next write reads them afresh and writes the mark again.
  /// `StoreClear.clear` and a bucket made again both use it.
  void forget() {
    formatMarked = false;
    storeBorn = null;
    storeMinor = 0;
    storeCarried = Carried.none;
    _flusher.baseNamesFlushed = null;
  }

  /// Writes the current format mark, after the bucket and reserved folders
  /// exist and their names are flushed by [StoreFlush.baseNames]. A write calls
  /// it before the object's first byte. A mark that cannot be written throws,
  /// and the write fails with it.
  ///
  /// The mark is read and written under the volume lock, which every build
  /// holds while it writes the mark: a mark another instance wrote first is
  /// never replaced. A caller passes its token as [held]. One that holds the
  /// volume lock writes under it, and one that holds no lock file (a fill) has
  /// it taken here. For one that holds only key locks this answers false when
  /// the mark still has to be written: it lets its locks go and asks for them
  /// again together with the volume lock. Every other answer is true.
  Future<bool> ensureFormatMark({MayChange? held}) async {
    final change = held ?? await _gate.mayFill();
    if (!formatMarked) {
      await change.os.createFolder(_context.baseDir);
      await change.os.createFolder(_paths.reservedFolder);
    }
    await _flusher.baseNames();
    if (formatMarked) return true;
    // A name still under its old spelling is renamed by a later open: no mark
    // may say that every name is already in its format.
    if (!_context.kept.isEmpty) return true;
    switch (change.locks) {
      case LocksHeld.volume:
        await _markUnderVolumeLock(change);
      case LocksHeld.none:
        // The mark is read again under the lock, and what it says decides, so
        // the epoch that only points to it is not asked for.
        await _gate.underStripes([
          CommitGate.volumeStripe,
        ], (_) => _markUnderVolumeLock(change));
      case LocksHeld.keys:
        return false;
    }
    return true;
  }

  /// The part of [ensureFormatMark] that runs under the volume lock: a present mark of this major and at least this minor is never
  /// rewritten, and this instance remembers what it found.
  Future<void> _markUnderVolumeLock(MayChange change) async {
    // Another write of this instance may have marked the store while this one
    // waited for the lock.
    if (formatMarked) return;
    final present = await readFileSystemFormatMark(
      _context.os,
      _paths.reservedFolder,
    );
    if (present.present &&
        present.version >= fileSystemFormatVersion &&
        present.minor >= markMinor) {
      storeMinor = present.minor;
      storeCarried = present.carried;
      formatMarked = true;
      return;
    }
    // The mark's temp carries this instance's id, so the owner file comes
    // first.
    await _owners.take();
    await writeFileSystemFormatMark(
      change,
      _paths.reservedFolder,
      version: fileSystemFormatVersion,
      born: storeBorn ?? fileSystemFormatVersion,
      tempName: _owners.tempName(),
      minor: markMinor,
      durability: _context.durability,
      carried: storeCarried,
    );
    formatMarked = true;
  }

  /// Runs [body], a write of the object (or prefix) [key]: a failed
  /// operation is a [StorageFullError] when the OS says the disk is full
  /// or over quota, else a [WriteError].
  Future<T> writing<T>(String key, Future<T> Function() body) =>
      _counted(() async {
        await ready(key);
        // A call of several steps begins none after dispose has returned.
        _context.checkNotStopped();
        return _failures.write(key, body);
      });

  /// [writing] for a [body] that fills a file from [source], the caller's own
  /// stream, whose errors reach the caller as they are.
  Future<T> writingFrom<T>(
    String key,
    Stream<List<int>> source,
    Future<T> Function(Stream<List<int>> carried) body,
  ) => withCallerStream(
    source,
    (carried) => writing(key, () => body(_sources.carry(carried))),
  );

  /// Runs [body], a read of [key]: a failed operation is a [ReadError]. A
  /// missing key is the [ObjectNotFoundError] the body decides by existence,
  /// never this.
  Future<T> reading<T>(String key, Future<T> Function() body) =>
      _counted(() async {
        await ready(key);
        return _failures.read(key, body);
      });

  /// The calls of [writing] and [reading] that have not returned.
  int _inFlight = 0;

  /// Completes when [_inFlight] falls to zero; made by [idle] and taken away
  /// when it does.
  Completer<void>? _idle;

  /// Runs [run] as one call in flight.
  Future<T> _counted<T>(Future<T> Function() run) async {
    _inFlight++;
    try {
      return await run();
    } finally {
      _inFlight--;
      if (_inFlight == 0) {
        _idle?.complete();
        _idle = null;
      }
    }
  }

  /// Completes when no call is in flight.
  Future<void> get idle async {
    while (_inFlight != 0) {
      await (_idle ??= Completer<void>()).future;
    }
  }

  /// The streams callers gave to the writes in flight.
  final CallerSources _sources = CallerSources();

  /// Lets go of the caller's stream of every write in flight, which then fails
  /// with [error] once the file call it is in has ended.
  void letSourcesGo(Object error) => _sources.letGo(error);

  /// Starts the opening step before a stream-returning operation returns. A
  /// disposed backend answers null, and the stream reports the error when it
  /// is listened to. A failed opening is reported there too, and only there: a
  /// stream that is listened to late, or never, leaves no uncaught error.
  Future<void>? forStream(String key) {
    try {
      _context.checkNotDisposed();
      return ready(key)..ignore();
    } catch (_) {
      return null;
    }
  }
}
