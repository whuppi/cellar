// vm-only: implements FileSystemOs, whose port file imports dart:io.
import 'dart:async';
import 'dart:convert';
import 'dart:io' show FileSystemException, OSError, PathNotFoundException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show baseForm;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/grouped_flush.dart';
import 'package:cellar/src/backends/file_system/os/lock_file.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart'
    show listedFormsOf, listingPath;
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_separators.dart';
import 'package:cellar/src/backends/file_system/os/shared/linux_kernel/linux_kernel_numbers.dart';
import 'package:cellar/src/backends/file_system/os/store_lock.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';

/// Thrown by every call of a [VolatileFileSystem] once its crash point is
/// reached: the process is gone.
final class SimulatedCrash implements Exception {
  /// A crash at the [mutation]-th mutating call.
  const SimulatedCrash(this.mutation);

  /// The mutating call that did not happen.
  final int mutation;

  @override
  String toString() => 'SimulatedCrash(at mutation $mutation)';
}

/// What a flush makes of a file's pending bytes. [durable] makes them durable
/// at once, as a full flush does. [barrier] only orders them, as Apple's
/// `F_BARRIERFSYNC` does, of which `man 2 fcntl` says: "The barrier applies to
/// I/O that have been flushed with fsync(2) on the same device before. These
/// operations are guaranteed to be persisted before any other I/O that would
/// follow the barrier". Nothing becomes durable. A rename of the file that
/// survives a power cut keeps the bytes it was flushed with, whole, and a name
/// change that survives keeps every one whose folder was flushed before it was
/// made, on the same device.
enum FlushModel { durable, barrier }

/// An in-memory [FileSystemOs] that models what a disk may hold after a
/// crash.
///
/// A file body is an inode with durable bytes, pending bytes and a
/// modification time. A folder holds durable entries and an ordered list of
/// pending entry operations (link, unlink, rename inside the folder). Every
/// call sees the durable state with all pending work applied. A flush makes
/// pending work durable; [VolatileFileSystem.crashStates] builds every disk state the pending
/// work allows, since a filesystem promises neither that unflushed
/// operations persist together nor in the order they were issued.
///
/// A rename between two folders is a link in the destination folder and an
/// unlink in the source folder. A filesystem never removes the old name
/// before the new one exists on disk, so a crash leaves the old name, the new
/// name, or both, and never neither: a crash state keeps the unlink only
/// together with its link. Flushing the source folder therefore makes the
/// link durable too, and flushing the destination folder makes the link
/// durable and leaves the unlink pending. A rename inside one folder is a
/// single operation, and every other operation persists on its own. A rename
/// between two names of one file does nothing and succeeds, as the standard
/// says, so a state that holds both names keeps both after it.
///
/// A rename of a folder is atomic even between two folders, as it is on a
/// journaled filesystem: a crash state holds the old name or the new one,
/// never both, and a flush of either parent makes it durable.
///
/// A recursive delete of a folder is one call and one mutation, but each entry
/// below the folder, and the folder's own name, is a removal that persists on
/// its own: a crash state that keeps the folder may hold any subset of what was
/// in it.
///
/// Each operation awaits [eventLoopTurn] first: otherwise a loop of operations
/// never returns control to the event loop, so a timer of the test cannot fire
/// and the loop is only stopped by the runner's own bound, with no name.
class VolatileFileSystem implements FileSystemOs {
  /// An empty disk. [now] stamps modification times; the default is a
  /// counter that advances one millisecond per call. [roundTo] is the step,
  /// in microseconds, that a disk keeps a file's modification time to: 1 for
  /// microseconds, 1000000 for whole seconds. Every copy of the disk keeps it.
  ///
  /// With [foldsCase] a name matches an entry that is equal to it after
  /// lowering, as on APFS and NTFS: a lookup finds that entry, a create over it
  /// opens it and keeps its spelling, and a rename over it replaces it. The
  /// default keeps every name exact.
  VolatileFileSystem({
    DateTime Function()? now,
    int roundTo = 1,
    bool foldsCase = false,
    bool renameKeeps = false,
    bool windowsStyle = false,
    FlushModel flushModel = FlushModel.durable,
  }) : this._(
         _Folder(),
         now ?? _counterClock(),
         now ?? _counterClock(),
         roundTo,
         foldsCase,
         renameKeeps,
         windowsStyle,
         flushModel,
       );

  VolatileFileSystem._(
    this._root,
    this._now,
    this._folderNow,
    this._roundTo,
    this._foldsCase,
    this._renameKeeps,
    this._windowsStyle,
    this.flushModel,
  );

  /// How flushes treat pending bytes; see [FlushModel].
  final FlushModel flushModel;

  int _roundTo;

  final bool _foldsCase;

  final bool _renameKeeps;

  /// Whether this disk answers as Windows does: a drive root `C:`, a `\` that
  /// separates names as a `/` does, and listings and errors in the system's
  /// own form.
  final bool _windowsStyle;

  /// Whether this disk answers as Windows does.
  bool get windowsStyle => _windowsStyle;

  /// The path [path] as the disk reads it: in the Windows style a backslash
  /// separates names, as a `/` does.
  String _in(String path) => _windowsStyle ? path.replaceAll(r'\', '/') : path;

  @override
  String baseOf(String given) => baseForm(
    given,
    windows: _windowsStyle,
    cwd: _windowsStyle ? 'C:/cwd' : '/',
  );

  @override
  String systemPath(String path) =>
      _windowsStyle ? windowsSeparators(path) : path;

  @override
  Uri fileUri(String path) =>
      Uri.file(systemPath(path), windows: _windowsStyle);

  /// Whether this disk folds case: a name matches an entry equal to it after
  /// lowering.
  bool get foldsCase => _foldsCase;

  /// Whether a rename over an entry of another case keeps the new name's
  /// spelling (as NTFS does) rather than the entry's (as APFS does).
  bool get renameKeeps => _renameKeeps;

  /// Simulates a remount onto a coarser disk: every stored file time is rounded
  /// to the whole second, and so is every time written from now on, as FAT
  /// keeps them. The stored times are the only record; nothing is re-read.
  void remount() {
    if (_roundTo < Duration.microsecondsPerSecond) {
      _roundTo = Duration.microsecondsPerSecond;
    }
    final folders = <_Folder>[];
    final inodes = <_Inode>[];
    _collect(_root, <_Node>{}, folders, inodes);
    for (final inode in inodes) {
      inode.modified = _rounded(inode.modified);
    }
  }

  /// Moves every stored file time by [by], as a restore onto another disk or
  /// a daylight-saving change does. Writes after it keep the clock they had.
  void shiftTimes(Duration by) {
    final folders = <_Folder>[];
    final inodes = <_Inode>[];
    _collect(_root, <_Node>{}, folders, inodes);
    for (final inode in inodes) {
      inode.modified = inode.modified.add(by);
    }
  }

  /// Runs once before the next read of a body, so a test can land a write
  /// between an object's head and its decrypt. Null when none is set.
  Future<void> Function()? hook;

  /// Runs once before the next [statFile] of a path, with that path, so a test
  /// can land a write between a read of a sidecar and its stat. Null when none
  /// is set.
  Future<void> Function(String path)? beforeStat;

  /// Runs when [openWrite] opens a path, after its first turn.
  void Function(String path)? onOpenWrite;

  DateTime _rounded(DateTime time) => _roundTo <= 1
      ? time
      : DateTime.fromMicrosecondsSinceEpoch(
          (time.microsecondsSinceEpoch ~/ _roundTo) * _roundTo,
          isUtc: true,
        );

  /// The most states [crashStates] builds.
  static const int maxCrashStates = 16384;

  static DateTime Function() _counterClock() {
    var ticks = 0;
    return () => DateTime.fromMillisecondsSinceEpoch(ticks++, isUtc: true);
  }

  final DateTime Function() _now;

  /// The clock of folder modification times: the given one, or a counter of
  /// its own, so a folder's time never moves the counter that stamps files.
  final DateTime Function() _folderNow;
  final _Folder _root;
  int _mutations = 0;
  int? _crashAt;
  bool _crashed = false;
  int? _throwAt;
  FileSystemException? _throwError;
  int _flushes = 0;
  int? _throwAtFlush;
  FileSystemException? _throwFlushError;
  final Map<String, FileSystemException> _readErrors = {};
  final Map<String, FileSystemException> _existenceErrors = {};

  /// Makes the file at [path] one the system does not let be read. It is the
  /// file, not the name: another file renamed over it reads as usual.
  void makeUnreadable(String path) =>
      (_lookup(path)! as _Inode).unreadable = true;
  int _tempCounter = 0;

  /// How many mutating calls have been made, a crashed one included.
  int get mutations => _mutations;

  /// How many times each read of the port was called, by method name:
  /// `fileExists`, `folderExists`, `statFile`, `readFile`, `readFileRange`,
  /// `openRead` and `listFolder`.
  final Map<String, int> calls = {};

  /// The path of every read of the content of a file, in order: `readFile`,
  /// `readFileRange` and `openRead`.
  final List<String> readPaths = [];

  /// Every file a flush named, in order, so a test can count flushes of one.
  final List<String> flushLog = [];

  /// Every [listFolder] call, in order.
  final List<({String path, bool recursive})> listings = [];

  /// Runs before a [listFolder] call looks its folder up: a test makes the
  /// folder vanish at that point.
  Future<void> Function(String path)? beforeList;

  /// Runs in a recursive listing before a folder below the listed one is looked
  /// up again: a test makes that folder vanish between two levels.
  Future<void> Function(String childPath)? beforeDescend;

  /// Runs after a [listFolder] call has taken its folder's entries, before any
  /// is yielded. Only the folder the call names, never a folder below it.
  Future<void> Function(String path)? afterList;

  /// Runs before a rename takes its source: a test removes the source there.
  Future<void> Function(String fromPath)? beforeRename;

  /// Runs before a folder's pending entries are made durable: a test removes
  /// the folder at that point, as another instance would.
  Future<void> Function(String path)? beforeFlush;

  /// The most [readFile] calls that were running at once. A read finishes at
  /// once unless [readTakesTurn] is set, so a test that counts overlap sets
  /// it.
  int maxReadsInFlight = 0;

  /// Whether a read waits one turn of the event loop before it reads. False
  /// (the default) finishes it without leaving the current microtask run; true
  /// lets reads issued together overlap while one awaited after another does
  /// not.
  bool readTakesTurn = false;

  int _readsInFlight = 0;

  void _count(String method) => calls[method] = (calls[method] ?? 0) + 1;

  /// Forgets the counts of calls made so far; the disk is untouched.
  void resetCounts() {
    calls.clear();
    readPaths.clear();
    listings.clear();
    maxReadsInFlight = 0;
  }

  /// Crash at the [n]-th mutating call from now: that call throws
  /// [SimulatedCrash] before it does anything, and so does every call after.
  void failAt(int n) {
    if (n < 1) throw ArgumentError.value(n, 'n', 'must be at least 1');
    _crashAt = _mutations + n;
  }

  /// Make the [n]-th mutating call from now throw [error] before it does
  /// anything. Unlike [failAt] nothing else changes: the process lives on,
  /// and the calls after it work, as they do after a real call that failed
  /// with a full disk or a refused permission.
  void throwAt(int n, FileSystemException error) {
    if (n < 1) throw ArgumentError.value(n, 'n', 'must be at least 1');
    _throwAt = _mutations + n;
    _throwError = error;
  }

  /// Make the [n]-th flush from now, file or folder, throw [error] before it
  /// does anything, as [throwAt] does for a mutation. The process lives on.
  void throwAtFlush(int n, FileSystemException error) {
    if (n < 1) throw ArgumentError.value(n, 'n', 'must be at least 1');
    _throwAtFlush = _flushes + n;
    _throwFlushError = error;
  }

  /// How many flushes, file and folder, have been called.
  int get flushCount => _flushes;

  /// Make every read of the content of [path] throw [error]: [readFile],
  /// [readFileRange], [openRead] and, for a folder, [listFolder]. The file
  /// still exists and has its facts, as a file whose permission was taken
  /// away does. A stream of the file that has begun fails at its next chunk,
  /// so a read can be cut in the middle.
  ///
  /// With [existence], [fileExists], [folderExists] and [statFile] of [path]
  /// throw too, as when the volume itself fails. Nothing else changes.
  void throwOnRead(
    String path,
    FileSystemException error, {
    bool existence = false,
  }) {
    _readErrors[path] = error;
    if (existence) {
      _existenceErrors[path] = error;
    } else {
      _existenceErrors.remove(path);
    }
  }

  final Map<String, FileSystemException> _refusedRenames = {};

  /// Makes every rename whose source is [path] throw [error], as a file another
  /// program holds or a volume that refuses the name does, until [allowRename]
  /// takes the refusal away. Nothing else changes: the process lives on.
  void refuseRename(String path, FileSystemException error) {
    _refusedRenames[path] = error;
  }

  /// Takes away the refusal [refuseRename] set on [path].
  void allowRename(String path) {
    _refusedRenames.remove(path);
  }

  /// How many renames have been asked for, refused or not.
  int renameCalls = 0;

  int? _fullFromRename;

  /// From the [k]-th rename on, every rename throws the no-room error of Linux
  /// (`ENOSPC`, 28), until [room] takes it away.
  void fullFrom(int k) {
    _fullFromRename = k;
  }

  /// Takes away the no-room error [fullFrom] set.
  void room() {
    _fullFromRename = null;
  }

  void _refuseRename(String fromPath) {
    renameCalls++;
    final from = _fullFromRename;
    if (from != null && renameCalls >= from) {
      throw FileSystemException(
        'No space left on device',
        fromPath,
        const OSError('No space left on device', 28),
      );
    }
    final error = _refusedRenames[fromPath];
    if (error != null) throw error;
  }

  final Map<String, int> _shortPrefixes = {};

  /// Every [readFilePrefix] of [path] returns at most [bytes] bytes, as reads
  /// that come back short do, each time: two reads that agree are both short.
  void shortPrefix(String path, int bytes) {
    _shortPrefixes[path] = bytes;
  }

  // ── Order ──

  int _devices = 0;

  /// How many barriers the disk has taken.
  int _barriers = 0;

  /// The folders with a pending change that was flushed, and the files with
  /// ordered bytes: what a full flush of their device makes durable.
  final Set<_Folder> _flushedFolders = {};
  final Set<_Inode> _orderedInodes = {};

  /// Awaited before a full flush does anything, with the folders it names: what
  /// a power cut could still lose just before is on the disk after it.
  Future<void> Function(List<String> folders)? beforeFullFlush;

  /// Makes the folder at [path] the root of a second device, as a mounted disk
  /// is. A barrier or a full flush on one device says nothing of another, and
  /// nothing is renamed between them.
  Future<void> mount(String path) async {
    await createFolder(path);
    (_lookup(path)! as _Folder).device = ++_devices;
  }

  /// Adds [op] to the pending changes of [folder], stamped with the barriers
  /// before it.
  void _change(_Folder folder, _EntryOp op) {
    op
      ..madeAfter = _barriers
      ..device = folder.device;
    if (op is _Link && op.unlink == null) op.target.device = folder.device;
    folder.pending.add(op);
  }

  /// Issues a barrier on [device]: every name change flushed there so far is on
  /// the disk before any change made from now on.
  void _barrier(int device) {
    _barriers++;
    for (final folder in _flushedFolders) {
      if (folder.device != device) continue;
      for (final op in folder.pending) {
        if (op.flushed) op.flushedBy ??= _barriers;
      }
    }
  }

  /// Drains [device]: what was flushed there before is durable.
  void _drain(int device) {
    for (final folder in _flushedFolders.toList()) {
      if (folder.device != device) continue;
      _makeDurable(folder, [
        for (final op in folder.pending)
          if (op.flushed) op,
      ]);
      _flushedFolders.remove(folder);
    }
    for (final inode in _orderedInodes.toList()) {
      if (inode.device != device) continue;
      inode
        ..durable = inode.ordered ?? inode.durable
        ..ordered = null;
      _orderedInodes.remove(inode);
    }
  }

  /// Whether a crash state may keep [kept] of the pending changes [all]: the
  /// two rename rules, and the order the barriers gave.
  static bool _mayKeep(Set<_EntryOp> kept, Iterable<_EntryOp> all) {
    // The first barrier, by device, that put a lost change before later ones.
    final lost = <int, int>{};
    for (final op in all) {
      final by = op.flushedBy;
      if (by == null || kept.contains(op)) continue;
      final first = lost[op.device];
      if (first == null || by < first) lost[op.device] = by;
    }
    for (final op in kept) {
      final first = lost[op.device];
      if (first != null && op.madeAfter >= first) return false;
      // A rename never removes the old name before the new one is on disk: a
      // state that keeps the unlink and loses its link is not one.
      if (op is _Unlink &&
          op.link != null &&
          !kept.contains(op.link) &&
          op.linkFolder!.pending.contains(op.link)) {
        return false;
      }
      // An atomic rename keeps both halves or neither.
      if (op is _Link &&
          op.unlink != null &&
          !kept.contains(op.unlink) &&
          op.unlinkFolder!.pending.contains(op.unlink)) {
        return false;
      }
    }
    return true;
  }

  /// Whether the barriers put [earlier] on the disk before [later].
  static bool _before(_EntryOp earlier, _EntryOp later) =>
      earlier.device == later.device &&
      earlier.flushedBy != null &&
      earlier.flushedBy! <= later.madeAfter;

  // ── Crash states ──

  /// Every disk state the pending work allows, each an independent copy
  /// with nothing pending.
  ///
  /// For each folder, every subset of its pending operations is kept, in
  /// their original order; a kept operation that no longer applies is
  /// skipped. Under [FlushModel.barrier] a state that loses a change keeps none
  /// that was made after the barrier that ordered it. For each inode with
  /// pending data: the durable data (empty when
  /// there is none), the pending data whole, or the pending data cut to half
  /// its length. The result is the product of these. Throws [StateError]
  /// when it would be more than [maxCrashStates].
  List<VolatileFileSystem> crashStates() => _crashStates(once: false).toList();

  /// The disks of [crashStates], each once. A cut that loses the name of a
  /// folder leaves the same disk whatever became of the names in it, so a tree
  /// made or removed since the last flush gives most of its disks many times
  /// over. A repeat is seen before it is built, by what can be reached from the
  /// root; what is left is held apart by [image].
  List<VolatileFileSystem> differentCrashStates() {
    final seen = <String>{};
    return [
      for (final state in _crashStates(once: true))
        if (seen.add(state.image)) state,
    ];
  }

  /// The pending changes of [kept] and the picks of [picks] that a disk which
  /// keeps them shows: those of the folders and files that can be reached from
  /// the root. Two states with the same answer are one disk.
  String _shown(
    Set<_EntryOp> kept,
    Map<_Node, int> picks,
    Map<_EntryOp, int> numbers,
  ) {
    final out = StringBuffer();
    final met = <_Node>{};
    void look(_Node node) {
      if (!met.add(node)) return;
      switch (node) {
        case _Inode():
          final pick = picks[node];
          if (pick != null) out.write('i$pick;');
        case _Folder():
          var entries = node.durable;
          if (node.pending.isNotEmpty) {
            entries = Map.of(entries);
            for (final op in node.pending) {
              if (!kept.contains(op)) continue;
              out.write('${numbers[op]};');
              op.apply(entries);
            }
          }
          out.write('(');
          entries.values.forEach(look);
          out.write(')');
      }
    }

    look(_root);
    return out.toString();
  }

  Iterable<VolatileFileSystem> _crashStates({required bool once}) sync* {
    final folders = <_Folder>[];
    final inodes = <_Inode>[];
    _collect(_root, <_Node>{}, folders, inodes);

    final folderChoices = <_Folder>[
      for (final f in folders)
        if (f.pending.isNotEmpty) f,
    ];
    final inodeChoices = <_Inode>[
      for (final i in inodes)
        if (i.pending != null || i.ordered != null) i,
    ];
    var total = 1;
    for (final f in folderChoices) {
      if (f.pending.length > 12) throw _tooManyStates();
      total *= 1 << f.pending.length;
      if (total > maxCrashStates) throw _tooManyStates();
    }
    for (final i in inodeChoices) {
      total *= _choicesOf(i);
      if (total > maxCrashStates) throw _tooManyStates();
    }

    final allOps = [for (final f in folderChoices) ...f.pending];
    // The name changes a state may keep, found once: the barriers rule most of
    // them out before any bytes are looked at.
    final names = <Set<_EntryOp>>[];
    for (var mask = 0; mask < 1 << allOps.length; mask++) {
      final kept = <_EntryOp>{
        for (var i = 0; i < allOps.length; i++)
          if (mask >> i & 1 == 1) allOps[i],
      };
      if (_mayKeep(kept, allOps)) names.add(kept);
    }

    final numbers = {for (var i = 0; i < allOps.length; i++) allOps[i]: i};
    final shown = <String>{};
    for (var index = 0; index < total >> allOps.length; index++) {
      var rest = index;
      final picks = <_Node, int>{};
      for (final i in inodeChoices) {
        final choices = _choicesOf(i);
        picks[i] = rest % choices;
        rest ~/= choices;
      }
      for (final kept in names) {
        // A kept operation made after a flush keeps the bytes that flush
        // ordered: only a state whose bytes are whole, or a pending choice,
        // can hold such a name.
        final possible = kept.every((op) {
          final pick = picks[op.moved];
          return !op.afterFlush ||
              pick == null ||
              _keepsOrdered(op.moved! as _Inode, pick);
        });
        if (!possible) continue;
        if (once && !shown.add(_shown(kept, picks, numbers))) continue;
        yield _copy(
          keep: (folder, opIndex) => kept.contains(folder.pending[opIndex]),
          dataOf: (i) => _bytesOf(i, picks[i] ?? 0),
        );
      }
    }
  }

  /// The disk states a power cut leaves, for a disk with many pending units,
  /// where [crashStates] would be too many: a unit is one pending entry
  /// operation or one file with unflushed bytes, and a disk with n units gives
  /// at most 2n + 2 states: all durable, all lost, each unit alone lost with the
  /// rest durable, and each unit alone durable with the rest lost. A state that
  /// the rename rules of [crashStates] forbid is skipped. Under
  /// [FlushModel.barrier] a unit is lost with every change a barrier put after
  /// it, and kept with every change a barrier put before it.
  ///
  /// It does not cover a defect that needs two units lost together and a third
  /// kept, nor one that needs a unit lost in a particular partial length. A
  /// test that relies on either must use [crashStates] on a smaller disk.
  List<VolatileFileSystem> oneOffStates() {
    final folders = <_Folder>[];
    final inodes = <_Inode>[];
    _collect(_root, <_Node>{}, folders, inodes);
    final entryOps = <_EntryOp>[for (final f in folders) ...f.pending];
    final dataInodes = <_Inode>[
      for (final i in inodes)
        if (i.pending != null) i,
    ];
    final units = <Object>[...entryOps, ...dataInodes];
    bool ordered(Object earlier, Object later) =>
        earlier is _EntryOp && later is _EntryOp && _before(earlier, later);
    final states = <VolatileFileSystem>[];

    void add(Set<Object> durable) {
      final keptOps = <_EntryOp>{
        for (final op in entryOps)
          if (durable.contains(op)) op,
      };
      if (!_mayKeep(keptOps, entryOps)) return;
      states.add(
        _copy(
          keep: (folder, opIndex) => keptOps.contains(folder.pending[opIndex]),
          dataOf: (i) {
            final pending = i.pending;
            if (pending == null) return i.ordered ?? i.durable ?? Uint8List(0);
            return durable.contains(i)
                ? pending
                : (i.ordered ?? i.durable ?? Uint8List(0));
          },
        ),
      );
    }

    final everything = units.toSet();
    add(everything);
    add(<Object>{});
    for (final unit in units) {
      add({
        for (final other in units)
          if (other != unit && !ordered(unit, other)) other,
      });
      add({
        unit,
        for (final other in units)
          if (ordered(other, unit)) other,
      });
    }
    return states;
  }

  /// The pending name changes in the folders whose path [relevant] accepts:
  /// how many there are, and each disk that a power cut may leave of them. A
  /// state keeps every change that is not counted, and the bytes a kept change
  /// names are whole.
  ///
  /// The walk decides the changes in the order they were made, and leaves a
  /// branch as soon as it is forbidden: it would keep a change after losing one
  /// of the same device that a barrier had put on the disk before it. Nothing
  /// further down that branch can be a state, so the walk visits the states of
  /// [crashStates] and no more, and its length follows them, not the subsets.
  ({int count, Iterable<VolatileFileSystem> states}) nameChanges({
    required bool Function(String folder) relevant,
  }) {
    final paths = <_Folder, String>{};
    void walk(_Folder folder, String path) {
      if (paths.containsKey(folder)) return;
      paths[folder] = path;
      for (final MapEntry(key: name, value: node) in [
        ...folder.durable.entries,
        ...folder.view().entries,
      ]) {
        if (node is _Folder) walk(node, '$path/$name');
      }
    }

    walk(_root, '');
    final ops = [
      for (final MapEntry(key: folder, value: path) in paths.entries)
        if (relevant(path)) ...folder.pending,
    ]..sort((a, b) => a.madeAfter.compareTo(b.madeAfter));
    Iterable<VolatileFileSystem> from(int index, Set<_EntryOp> lost) sync* {
      if (index == ops.length) {
        // The changes left out are kept in every state, so they forbid none.
        if (!_mayKeep(ops.toSet().difference(lost), ops)) return;
        yield _copy(
          keep: (folder, at) => !lost.contains(folder.pending[at]),
          dataOf: (i) => i.pending ?? i.ordered ?? i.durable ?? Uint8List(0),
        );
        return;
      }
      final op = ops[index];
      if (!lost.any((gone) => _before(gone, op))) yield* from(index + 1, lost);
      yield* from(index + 1, {...lost, op});
    }

    return (count: ops.length, states: from(0, const {}));
  }

  /// The state after a process kill: everything pending applied, nothing
  /// lost.
  VolatileFileSystem afterKill() => _copy(
    keep: (folder, opIndex) => true,
    dataOf: (i) => i.pending ?? i.ordered ?? i.durable ?? Uint8List(0),
  );

  /// The disk a killed process leaves: a copy in which every pending name and
  /// every pending byte is still pending, so a power cut after it may keep any
  /// subset of them, and no lock is held. Unlike [afterKill] nothing is applied.
  VolatileFileSystem killed() {
    final copier = _KilledCopy();
    final root = copier.node(_root) as _Folder;
    return VolatileFileSystem._(
        root,
        _now,
        _folderNow,
        _roundTo,
        _foldsCase,
        _renameKeeps,
        _windowsStyle,
        flushModel,
      )
      ..dropsTrailingDots = dropsTrailingDots
      ..lockSupported = lockSupported
      .._devices = _devices
      .._barriers = _barriers
      .._flushedFolders.addAll([
        for (final folder in _flushedFolders) copier.node(folder) as _Folder,
      ])
      .._orderedInodes.addAll([
        for (final inode in _orderedInodes) copier.node(inode) as _Inode,
      ]);
  }

  /// Makes everything pending durable, as an orderly shutdown would, so a
  /// test can set up a disk whose content a crash cannot touch. Counts no
  /// mutation.
  void settle() {
    final folders = <_Folder>[];
    final inodes = <_Inode>[];
    _collect(_root, <_Node>{}, folders, inodes);
    for (final folder in folders) {
      for (final op in folder.pending) {
        op.apply(folder.durable);
      }
      folder.pending.clear();
    }
    for (final inode in inodes) {
      final visible = inode.pending ?? inode.ordered;
      if (visible != null) inode.durable = visible;
      inode.pending = null;
      inode.ordered = null;
      inode.dropped = false;
    }
  }

  /// Makes everything pending durable except the name of [path] in its parent,
  /// which stays pending: the one name a crash may still lose. The other
  /// pending entry operations of that parent are applied, and no lock is held
  /// by the copy of the disk: this changes the disk, so only tests call it.
  /// Counts no mutation.
  void settleExcept(String path) {
    final parent = _parentOf(path);
    if (parent == null) throw _missing(path);
    final name = _nameOf(path);
    final folders = <_Folder>[];
    final inodes = <_Inode>[];
    _collect(_root, <_Node>{}, folders, inodes);
    for (final folder in folders) {
      final kept = <_EntryOp>[];
      for (final op in folder.pending) {
        if (identical(folder, parent) && op is _Link && op.name == name) {
          kept.add(op);
        } else {
          op.apply(folder.durable);
        }
      }
      folder.pending
        ..clear()
        ..addAll(kept);
    }
    for (final inode in inodes) {
      final visible = inode.pending ?? inode.ordered;
      if (visible != null) inode.durable = visible;
      inode.pending = null;
      inode.ordered = null;
      inode.dropped = false;
    }
  }

  FileSystemException _otherDevice(String path) => FileSystemException(
    'Rename failed',
    path,
    const OSError('Invalid cross-device link', 18),
  );

  StateError _tooManyStates() => StateError(
    'more than $maxCrashStates crash states: crash a smaller unit of work',
  );

  void _collect(
    _Folder folder,
    Set<_Node> seen,
    List<_Folder> folders,
    List<_Inode> inodes,
  ) {
    folders.add(folder);
    final reachable = <_Node>[
      ...folder.durable.values,
      for (final op in folder.pending)
        if (op is _Link) op.target,
    ];
    for (final node in reachable) {
      if (!seen.add(node)) continue;
      switch (node) {
        case _Folder():
          _collect(node, seen, folders, inodes);
        case _Inode():
          inodes.add(node);
      }
    }
  }

  VolatileFileSystem _copy({
    required bool Function(_Folder folder, int opIndex) keep,
    required Uint8List Function(_Inode inode) dataOf,
  }) {
    final memo = <_Node, _Node>{};
    _Node copyNode(_Node node) => memo[node] ??= switch (node) {
      _Folder() => _copyFolder(node, keep, copyNode),
      _Inode() =>
        _Inode()
          ..durable = Uint8List.fromList(dataOf(node))
          ..modified = node.modified
          ..device = node.device,
    };
    final root = _copyFolder(_root, keep, copyNode);
    return VolatileFileSystem._(
        root,
        _now,
        _folderNow,
        _roundTo,
        _foldsCase,
        _renameKeeps,
        _windowsStyle,
        flushModel,
      )
      ..dropsTrailingDots = dropsTrailingDots
      ..lockSupported = lockSupported;
  }

  /// Everything a call can learn from this disk: each folder and file that can
  /// be reached from the root, in the order a listing gives them, with its time,
  /// its device, its bytes, and which names are one file. Two disks of one test
  /// with the same image, and with nothing pending, are the same disk to every
  /// caller.
  String get image {
    final out = StringBuffer();
    final numbers = <_Inode, int>{};
    void add(String name, _Node node) {
      out.write('${name.length}:$name');
      switch (node) {
        case _Folder():
          out.write('/${node.modified.microsecondsSinceEpoch},${node.device}(');
          node.view().forEach(add);
          out.write(')');
        case _Inode():
          final known = numbers[node];
          if (known != null) {
            out.write('=$known;');
            return;
          }
          numbers[node] = numbers.length;
          final bytes = node.visible;
          out
            ..write(
              '@${node.modified.microsecondsSinceEpoch},${node.device},'
              '${bytes.length}:',
            )
            ..write(String.fromCharCodes(bytes));
      }
    }

    add('', _root);
    return out.toString();
  }

  _Folder _copyFolder(
    _Folder folder,
    bool Function(_Folder folder, int opIndex) keep,
    _Node Function(_Node node) copyNode,
  ) {
    final entries = Map<String, _Node>.of(folder.durable);
    for (var i = 0; i < folder.pending.length; i++) {
      if (keep(folder, i)) folder.pending[i].apply(entries);
    }
    final copy = _Folder()
      ..modified = folder.modified
      ..device = folder.device;
    for (final entry in entries.entries) {
      copy.durable[entry.key] = copyNode(entry.value);
    }
    return copy;
  }

  // ── Flushes ──

  /// Flushes the pending data of the file at [path], in a call of its own: under
  /// [FlushModel.durable], and with [full], it becomes durable, else only
  /// ordered. A barrier flush that an injected fault fails marks the file
  /// dropped.
  Future<void> flushFile(String path, {bool full = false}) async {
    await _syncFile(path, full: full);
    _endFlush({_lookup(path)?.device ?? 0}, full: full);
  }

  /// Flushes the pending entry operations of the folder at [path], in a call of
  /// its own. Under [FlushModel.durable], and with [full], they become durable,
  /// in order. Under [FlushModel.barrier] they stay pending, and are on the
  /// disk before every later change on the same device.
  Future<void> flushFolder(String path, {bool full = false}) async {
    await _syncFolder(path);
    _endFlush({_lookup(path)?.device ?? 0}, full: full);
  }

  /// Ends a flush call that named paths on [devices]: a barrier on each, or a
  /// drain of each when the call is [full].
  void _endFlush(Set<int> devices, {required bool full}) {
    if (flushModel == FlushModel.durable) return;
    for (final device in devices) {
      if (full) _drain(device);
      _barrier(device);
    }
  }

  Future<void> _syncFile(String path, {required bool full}) async {
    await eventLoopTurn();
    if (flushModel == FlushModel.barrier &&
        !readOnly &&
        _throwAt == _mutations + 1) {
      final failing = _lookup(path);
      if (failing is _Inode) failing.dropped = true;
    }
    _countFlush();
    _mutate();
    final node = _lookup(path);
    if (node is! _Inode) throw _missing(path);
    if (node.dropped) return;
    if (full || flushModel == FlushModel.durable) {
      node
        ..durable = node.pending ?? node.ordered ?? node.durable
        ..ordered = null
        ..pending = null;
      return;
    }
    final pending = node.pending;
    if (pending == null) return;
    node
      ..ordered = pending
      ..pending = null;
    _orderedInodes.add(node);
  }

  /// Under [FlushModel.barrier] the changes are only marked flushed, in a full
  /// flush too: the drain that ends the call makes them durable together with
  /// what a barrier ordered before them.
  Future<void> _syncFolder(String path) async {
    await eventLoopTurn();
    await beforeFlush?.call(path);
    _countFlush();
    _mutate();
    final node = _lookup(path);
    if (node is! _Folder) throw _missing(path);
    if (flushModel == FlushModel.barrier) {
      for (final op in node.pending) {
        op.flushed = true;
      }
      _flushedFolders.add(node);
      return;
    }
    _makeDurable(node, node.pending.toList());
  }

  /// Makes [ops], the first pending changes of [folder], durable in order.
  void _makeDurable(_Folder folder, List<_EntryOp> ops) {
    for (final op in ops) {
      // An unlink that completes a rename makes its link durable first.
      if (op is _Unlink) _otherHalf(op.linkFolder, op.link);
      // The link of an atomic rename makes its unlink durable with it.
      if (op is _Link) _otherHalf(op.unlinkFolder, op.unlink);
      if (folder.pending.remove(op)) op.apply(folder.durable);
    }
  }

  /// Makes [half], one half of a rename, durable in its folder [home]. What
  /// happened to the same name there before goes with it: a name is not removed
  /// on the disk and then made by an older change.
  void _otherHalf(_Folder? home, _EntryOp? half) {
    final at = half == null ? -1 : home!.pending.indexOf(half);
    if (at < 0) return;
    final names = half!.names;
    for (final op in home!.pending.sublist(0, at + 1)) {
      if (op != half && !op.names.any(names.contains)) continue;
      if (home.pending.remove(op)) op.apply(home.durable);
    }
  }

  // ── The port: mutations ──

  @override
  Future<void> deleteFile(String path) async {
    await eventLoopTurn();
    _mutate();
    final node = _lookup(path);
    if (node is! _Inode) return;
    _change(_parentOf(path)!, _Unlink(_nameOf(path)));
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) async {
    await eventLoopTurn();
    await beforeRename?.call(fromPath);
    _nameFits(toPath);
    _refuseLong(toPath);
    _mutate();
    _refuseRename(fromPath);
    final node = _lookup(fromPath);
    if (node is! _Inode) throw _missing(fromPath);
    final fromParent = _parentOf(fromPath)!;
    final toParent = _parentOf(toPath);
    if (toParent == null) throw _missing(toPath);
    if (fromParent.device != toParent.device) throw _otherDevice(fromPath);
    final existing = toParent.view()[_nameOf(toPath)];
    if (existing is _Folder) throw _notAFile(toPath);
    final fromName = _nameOf(fromPath);
    final toName = _rawNameOf(toPath);
    // Two names of one file: a rename to the file's own other case spells the
    // new name, and any other rename between them does nothing.
    if (identical(existing, node)) {
      if (identical(fromParent, toParent) && toName != fromName) {
        _change(fromParent, _Rename(fromName, toName, node));
      }
      return;
    }
    // Over an entry of another case the spelling is the disk's choice: the new
    // one as NTFS keeps it, else the entry's own as APFS keeps it.
    final target = _renameKeeps ? toName : _nameOf(toPath);
    if (target != _nameOf(toPath)) {
      _change(toParent, _Unlink(_nameOf(toPath)));
    }
    if (identical(fromParent, toParent)) {
      _change(fromParent, _Rename(fromName, target, node));
    } else {
      final link = _Link(target, node);
      _change(toParent, link);
      _change(fromParent, _Unlink(fromName, link: link, linkFolder: toParent));
    }
  }

  /// Makes the newest pending change of the folder of [path] durable, as a
  /// rename that is written through is, with the changes that gave a renamed
  /// file its old name. Every other change stays pending.
  void writeThrough(String path) {
    final folder = _parentOf(path)!;
    final last = folder.pending.lastOrNull;
    if (last == null) return;
    _makeDurable(folder, [
      if (last case _Rename(:final from))
        for (final op in folder.pending)
          if ((op is _Link && op.name == from) ||
              (op is _Rename && op != last && op.to == from))
            op,
      last,
    ]);
  }

  @override
  Future<void> renameFolder(String fromPath, String toPath) async {
    await eventLoopTurn();
    _nameFits(toPath);
    _refuseLong(toPath);
    _mutate();
    _refuseRename(fromPath);
    final node = _lookup(fromPath);
    final fromParent = _parentOf(fromPath);
    if (node is! _Folder || fromParent == null) throw _missing(fromPath);
    final toParent = _parentOf(toPath);
    if (toParent == null) throw _missing(toPath);
    if (fromParent.device != toParent.device) throw _otherDevice(fromPath);
    if (toParent.view().containsKey(_nameOf(toPath))) {
      throw FileSystemException('File exists', toPath);
    }
    toParent.modified = _folderNow();
    _takeLinks(fromPath, toPath);
    if (identical(fromParent, toParent)) {
      _change(fromParent, _Rename(_nameOf(fromPath), _nameOf(toPath), node));
      return;
    }
    final link = _Link(_nameOf(toPath), node);
    final unlink = _Unlink(_nameOf(fromPath), link: link, linkFolder: toParent);
    link
      ..unlink = unlink
      ..unlinkFolder = fromParent;
    _change(toParent, link);
    _change(fromParent, unlink);
  }

  /// The fake numbers a refused folder rename as Windows numbers a sharing
  /// violation: 32.
  @override
  bool isFolderInUse(FileSystemException error) =>
      error.osError?.errorCode == 32;

  /// The fake numbers a rename across filesystems as POSIX numbers `EXDEV`:
  /// 18.
  @override
  bool isCrossDevice(FileSystemException error) =>
      error.osError?.errorCode == 18;

  @override
  Future<bool> keepsOrder(String first, {required String? then}) async {
    if (flushModel == FlushModel.durable) return true;
    final device = _lookup(first)?.device;
    return then != null && device != null && device == _lookup(then)?.device;
  }

  /// The fake's disk is a Mac's: a path too long answers `ENAMETOOLONG`, 63.
  @override
  bool isAbsent(FileSystemException error) => error is PathNotFoundException;

  @override
  bool isFolderGone(FileSystemException error) => isAbsent(error);

  /// As on a Mac: `EINVAL` 22 is an answer for a folder that is being removed.
  @override
  bool mayBeFolderGoing(FileSystemException error) =>
      error.osError?.errorCode == 22;

  @override
  bool isPathTooLong(FileSystemException error) =>
      error.osError?.errorCode == 63;

  @override
  Future<List<String>> createFolder(String path) async {
    await eventLoopTurn();
    _nameFits(path);
    _mutate();
    final made = <String>[];
    final names = _segments(path);
    final lead = path.startsWith('/') ? '/' : '';
    var folder = _root;
    for (var i = 0; i < names.length; i++) {
      final child = folder.view()[names[i]];
      if (child is _Inode) throw _notAFolder(path);
      if (child is _Folder) {
        folder = child;
      } else {
        _refuseLong('$lead${names.sublist(0, i + 1).join('/')}');
        final created = _Folder()..modified = _folderNow();
        folder.modified = created.modified;
        _change(folder, _Link(names[i], created));
        folder = created;
        made.add('$lead${names.sublist(0, i + 1).join('/')}');
      }
    }
    return made;
  }

  /// Whether the flushes that wait together share the call to a device, as on
  /// macOS and iOS. Off by default: each call then flushes for itself.
  bool groupsFlushes = false;

  /// The groups made so far, each as the number of requests in it.
  final List<int> flushGroups = [];

  late final GroupedFlush<
    ({List<String> files, List<String> folders, bool full})
  >
  _group = GroupedFlush((jobs) async {
    flushGroups.add(jobs.length);
    final failures = List<FileSystemException?>.filled(jobs.length, null);
    final full = <int, bool>{};
    for (final (i, job) in jobs.indexed) {
      final devices = <int>{};
      try {
        for (final path in job.files) {
          flushLog.add(path);
          // Ordered only: the device's call at the end makes it durable.
          await _syncFile(path, full: false);
          devices.add(_lookup(path)?.device ?? 0);
        }
        for (final path in job.folders) {
          await _syncFolder(path);
          devices.add(_lookup(path)?.device ?? 0);
        }
      } on FileSystemException catch (error) {
        failures[i] = error;
        continue;
      }
      for (final device in devices) {
        full[device] = (full[device] ?? false) || job.full;
      }
    }
    for (final MapEntry(key: device, value: full) in full.entries) {
      _mutate();
      _endFlush({device}, full: full);
    }
    return failures;
  });

  /// Flushes each file, then each folder, as one call with one barrier on each
  /// device it names.
  /// At [Durability.strict] a flush makes its work durable under both models,
  /// as a full flush does on a store that asks for barriers elsewhere.
  @override
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    await eventLoopTurn();
    final full = level == Durability.strict;
    if (full) await beforeFullFlush?.call(folders);
    if (groupsFlushes) {
      return _group.add((files: files, folders: folders, full: full));
    }
    for (final path in files) {
      flushLog.add(path);
      await _syncFile(path, full: full);
    }
    for (final path in folders) {
      await _syncFolder(path);
    }
    _endFlush({
      for (final path in [...files, ...folders]) _lookup(path)?.device ?? 0,
    }, full: full);
  }

  @override
  Future<void> writeFile(String path, Uint8List bytes) async {
    await eventLoopTurn();
    _nameFits(path);
    _refuseLong(path);
    // Two mutations, as the real call has two: it truncates or creates the
    // file, then writes the data, which stays pending until a flush.
    _mutate();
    final parent = _parentOf(path);
    if (parent == null) throw _missing(path);
    final existing = parent.view()[_nameOf(path)];
    if (existing is _Folder) throw _notAFile(path);
    final _Inode inode;
    if (existing is _Inode) {
      inode = existing;
      inode.pending = Uint8List(0);
    } else {
      inode = _Inode()..durable = Uint8List(0);
      _change(parent, _Link(_nameOf(path), inode));
    }
    _mutate();
    inode.pending = Uint8List.fromList(bytes);
    inode.modified = _rounded(_now());
  }

  @override
  Future<FileWriter> openWrite(String path) async {
    await eventLoopTurn();
    onOpenWrite?.call(path);
    _nameFits(path);
    _refuseLong(path);
    _mutate();
    final parent = _parentOf(path);
    if (parent == null) throw _missing(path);
    final existing = parent.view()[_nameOf(path)];
    if (existing is _Folder) throw _notAFile(path);
    final inode = existing is _Inode ? existing : _Inode();
    inode.pending = Uint8List(0);
    inode.modified = _rounded(_now());
    if (existing is! _Inode) {
      _change(parent, _Link(_nameOf(path), inode));
    }
    return _Writer(this, inode);
  }

  @override
  Future<void> copyFile(String fromPath, String toPath) async {
    await eventLoopTurn();
    _nameFits(toPath);
    _refuseLong(toPath);
    // Two mutations, as the real call has two: it opens the destination,
    // truncating it or creating it, then copies the data in.
    _mutate();
    locksHeldAtCopy.add(heldLockPaths);
    final source = _lookup(fromPath);
    if (source is! _Inode) throw _missing(fromPath);
    final parent = _parentOf(toPath);
    if (parent == null) throw _missing(toPath);
    parent.modified = _folderNow();
    final existing = parent.view()[_nameOf(toPath)];
    if (existing is _Folder) throw _notAFile(toPath);
    final _Inode inode;
    if (existing is _Inode) {
      inode = existing;
      inode.pending = Uint8List(0);
    } else {
      inode = _Inode();
      _change(parent, _Link(_nameOf(toPath), inode));
    }
    _mutate();
    inode.pending = Uint8List.fromList(source.visible);
    inode.modified = _rounded(_now());
    await onCopyFile?.call(fromPath, toPath);
  }

  /// When true, [hardLink] throws as a filesystem that has no links does.
  bool refuseHardLinks = false;

  /// Whether [holdOpen] answers a descriptor's own path, as the POSIX systems
  /// do, rather than null, which the fake answers by default.
  bool holdsDescriptors = false;

  int _descriptors = 0;

  @override
  Future<HeldFile?> holdOpen(String path) async {
    await eventLoopTurn();
    if (!holdsDescriptors) return null;
    _alive();
    final node = _lookup(path);
    if (node is! _Inode) throw _missing(path);
    return (path: '/dev/fd/${++_descriptors}', close: () async {});
  }

  @override
  Future<void> hardLink(String existingPath, String linkPath) async {
    await eventLoopTurn();
    _nameFits(linkPath);
    _refuseLong(linkPath);
    _mutate();
    if (refuseHardLinks) {
      throw FileSystemException(
        'links refused',
        linkPath,
        const OSError('EPERM', 1),
      );
    }
    final source = _lookup(existingPath);
    if (source is! _Inode) {
      throw PathNotFoundException(
        existingPath,
        const OSError('No such file or directory', 2),
      );
    }
    final parent = _parentOf(linkPath);
    if (parent == null) throw _missing(linkPath);
    if (parent.view().containsKey(_nameOf(linkPath))) {
      throw FileSystemException(
        'File exists',
        linkPath,
        const OSError('EEXIST', 17),
      );
    }
    parent.modified = _folderNow();
    _change(parent, _Link(_nameOf(linkPath), source));
  }

  /// How many locks were held, by any backend on this disk, at each
  /// [copyFile] and at each recursive [deleteFolder], in order.
  final List<Set<String>> locksHeldAtCopy = [];

  /// See [locksHeldAtCopy].
  final List<Set<String>> locksHeldAtRecursiveDelete = [];

  /// Called after each [copyFile] has copied its data, with its two paths: a
  /// test changes the source here, as an engine writing during a copy does.
  Future<void> Function(String fromPath, String toPath)? onCopyFile;

  @override
  Future<void> deleteFolder(String path, {required bool recursive}) async {
    await eventLoopTurn();
    _mutate();
    if (recursive) locksHeldAtRecursiveDelete.add(heldLockPaths);
    final node = _lookup(path);
    final parent = _parentOf(path);
    if (node is! _Folder || parent == null) throw _missing(path);
    if (!recursive && node.view().isNotEmpty) {
      throw FileSystemException('Directory not empty', path);
    }
    if (recursive) {
      _unlinkEntries(node);
      _takeLinks(path, null);
    }
    _change(parent, _Unlink(_nameOf(path)));
  }

  /// Adds the removal of every entry below [folder], depth first. No system
  /// removes a tree in one step: each name goes by its own call, in an order
  /// the caller does not choose, so a crash state keeps any subset of them.
  void _unlinkEntries(_Folder folder) {
    for (final MapEntry(key: name, value: node) in folder.view().entries) {
      if (node is _Folder) _unlinkEntries(node);
      _change(folder, _Unlink(name));
    }
  }

  @override
  Future<String> createTempFolder(String prefix) async {
    await eventLoopTurn();
    final path = '/tmp/$prefix${_tempCounter++}';
    await createFolder(path);
    return path;
  }

  // ── The port: reads ──

  @override
  Future<bool> fileExists(String path) async {
    await eventLoopTurn();
    _count('fileExists');
    _alive();
    _answerable(path);
    return _lookup(path) is _Inode;
  }

  @override
  Future<DateTime?> statFolder(String path) async {
    await eventLoopTurn();
    _count('statFolder');
    _alive();
    _answerable(path);
    final node = _lookup(path);
    return node is _Folder ? node.modified : null;
  }

  @override
  Future<bool> sameFile(String pathA, String pathB) async {
    await eventLoopTurn();
    _count('sameFile');
    _alive();
    final a = _lookup(pathA);
    final b = _lookup(pathB);
    if (a == null) throw _missing(pathA);
    if (b == null) throw _missing(pathB);
    return identical(a, b);
  }

  @override
  Future<bool> folderExists(String path) async {
    await eventLoopTurn();
    _count('folderExists');
    _alive();
    _answerable(path);
    return _lookup(path) is _Folder;
  }

  @override
  Future<FileFacts?> statFile(String path) async {
    await eventLoopTurn();
    _count('statFile');
    _alive();
    _answerable(path);
    final before = beforeStat;
    if (before != null) {
      beforeStat = null;
      await before(path);
    }
    final node = _lookup(path);
    if (node is! _Inode) return null;
    return FileFacts(size: node.visible.length, modified: node.modified);
  }

  @override
  Future<Uint8List> readFile(String path) async {
    await eventLoopTurn();
    _count('readFile');
    readPaths.add(path);
    _alive();
    if (path.length > pathLimit) {
      throw FileSystemException(
        'Cannot open file',
        path,
        const OSError('File name too long', 63),
      );
    }
    _readable(path);
    _readsInFlight++;
    if (_readsInFlight > maxReadsInFlight) maxReadsInFlight = _readsInFlight;
    try {
      if (readTakesTurn) await eventLoopTurn();
      final node = _lookup(path);
      if (node is! _Inode) throw _missing(path);
      return Uint8List.fromList(node.visible);
    } finally {
      _readsInFlight--;
    }
  }

  @override
  Stream<List<int>> openRead(String path) async* {
    await eventLoopTurn();
    _count('openRead');
    readPaths.add(path);
    _alive();
    _readable(path);
    final run = hook;
    hook = null;
    if (run != null) await run();
    final node = _lookup(path);
    if (node is! _Inode) throw _missing(path);
    yield Uint8List.fromList(node.visible);
    _readable(path);
  }

  @override
  @override
  Future<Uint8List> readFilePrefix(String path, {required int max}) async {
    await eventLoopTurn();
    _count('readFilePrefix');
    _alive();
    _readable(path);
    _readsInFlight++;
    if (_readsInFlight > maxReadsInFlight) maxReadsInFlight = _readsInFlight;
    try {
      if (readTakesTurn) await eventLoopTurn();
      final node = _lookup(path);
      if (node is! _Inode) throw _missing(path);
      final data = node.visible;
      final cut = _shortPrefixes[path];
      final limit = cut == null || max < cut ? max : cut;
      final to = limit < data.length ? limit : data.length;
      return Uint8List.fromList(Uint8List.sublistView(data, 0, to));
    } finally {
      _readsInFlight--;
    }
  }

  @override
  Future<Uint8List> readFileRange(
    String path, {
    required int start,
    required int length,
  }) async {
    await eventLoopTurn();
    _count('readFileRange');
    readPaths.add(path);
    _alive();
    _readable(path);
    final run = hook;
    hook = null;
    if (run != null) await run();
    final node = _lookup(path);
    if (node is! _Inode) throw _missing(path);
    final data = node.visible;
    final from = start < data.length ? start : data.length;
    final to = from + length < data.length ? from + length : data.length;
    return Uint8List.fromList(Uint8List.sublistView(data, from, to));
  }

  @override
  Stream<FolderEntry> listFolder(
    String path, {
    required bool recursive,
  }) async* {
    await eventLoopTurn();
    _count('listFolder');
    listings.add((path: path, recursive: recursive));
    _alive();
    _readableFolder(path);
    await beforeList?.call(path);
    final node = _lookup(path);
    // A folder that is gone lists as empty, as on the real disk.
    if (node == null) return;
    if (node is! _Folder) throw _notAFolder(path);
    final entries = node.view();
    await afterList?.call(path);
    final folder = _in(path);
    final prefix = folder.endsWith('/') ? folder : '$folder/';
    final listed = _list(entries, prefix, recursive);
    if (!_windowsStyle) {
      yield* listed;
      return;
    }
    // The system lists below the long form of the folder, with a backslash
    // between names; the shipped functions cut each entry back to cellar's form.
    await for (final entry in listed) {
      final below = entry.path.substring(prefix.length).replaceAll('/', r'\');
      final native = '${listingPath(folder)}\\$below';
      yield FolderEntry(
        path: listedFormsOf(folder)(native),
        isFile: entry.isFile,
      );
    }
  }

  /// The links on this disk, by path, as a test puts them there: [listFolder]
  /// leaves them out and [linksUnder] gives them, as the real disk does. A rename
  /// or a removal of a folder takes the links in it along. A crash state holds
  /// none.
  final Set<String> links = {};

  @override
  Stream<String> linksUnder(String path) async* {
    await eventLoopTurn();
    _count('linksUnder');
    _alive();
    _readableFolder(path);
    for (final link in links.toList()..sort()) {
      if (link.startsWith('${_in(path)}/')) yield link;
    }
  }

  /// Moves the links under [from] to [to], or removes them where it is null.
  void _takeLinks(String from, String? to) {
    final prefix = '${_in(from)}/';
    for (final link in links.where((l) => l.startsWith(prefix)).toList()) {
      links.remove(link);
      if (to != null) links.add('${_in(to)}/${link.substring(prefix.length)}');
    }
  }

  Stream<FolderEntry> _list(
    Map<String, _Node> entries,
    String prefix,
    bool recursive,
  ) async* {
    for (final name in entries.keys.toList()..sort()) {
      final child = entries[name]!;
      final childPath = '$prefix$name';
      yield FolderEntry(path: childPath, isFile: child is _Inode);
      if (recursive && child is _Folder) {
        await beforeDescend?.call(childPath);
        // Looked up again: a folder another instance removed is not listed.
        final now = _lookup(childPath);
        if (now == null) continue;
        if (now is! _Folder) throw _notAFolder(childPath);
        yield* _list(now.view(), '$childPath/', recursive);
      }
    }
  }

  @override
  Future<void> sweepTombstones(
    String baseDir, {
    required bool Function(String path) isTombstone,
  }) async {
    await eventLoopTurn();
    _alive();
  }

  /// The fake numbers its errors as Linux does: `ENOSPC` 28, `EDQUOT` 122.
  @override
  bool isStoreFull(FileSystemException error) {
    final code = error.osError?.errorCode;
    return code == 28 || code == 122;
  }

  /// Whether every mutating call throws `EROFS`, as a read-only volume does.
  /// Reads are answered as before.
  bool readOnly = false;

  /// The longest path the fake's disk takes: 1,023 characters, the limit of a
  /// Mac's whole path. A longer path is refused by a change with the system's
  /// own error, and a lookup of it finds nothing, as the real disk answers.
  int pathLimit = 1023;

  void _refuseLong(String path) {
    if (path.length > pathLimit) {
      throw FileSystemException(
        'File name too long',
        path,
        const OSError('File name too long', 63),
      );
    }
  }

  /// The fake numbers `EROFS` as Linux does: 30.
  @override
  bool isReadOnlyVolume(FileSystemException error) =>
      error.osError?.errorCode == 30;

  /// The fake answers as Linux does: see [linuxFlushRefusals].
  @override
  bool isFlushRefusal(FileSystemException error) =>
      linuxFlushRefusals.contains(error.osError?.errorCode);

  /// Whether a file or folder is at [path] now, with pending work applied.
  /// Counts no mutation, so a hook may ask it.
  bool exists(String path) => _lookup(path) != null;

  /// Whether the folder at [path] has an entry now, pending work applied.
  /// Counts no mutation.
  bool hasEntries(String path) {
    final node = _lookup(path);
    return node is _Folder && node.view().isNotEmpty;
  }

  /// Whether a lock file that does not exist yet can be made. A full disk
  /// refuses a new file while it still answers reads and changes of existing
  /// files; a test sets this to model that.
  bool refusesNewFiles = false;

  /// Whether this disk has file locks. A test sets it to false to model a
  /// network volume; [lockFile] then creates the file and holds nothing.
  @override
  bool lockSupported = true;

  @override
  SystemCrc32? get systemCrc32 => null;

  /// Whether this disk drops the trailing dots of a name, as Windows does for a
  /// path without the long form. Off by default; a test turns it on.
  @override
  bool dropsTrailingDots = false;

  @override
  bool get olderWriteDeletedFirst => _windowsStyle;

  /// Whether this disk's system cleans its cache folder file by file.
  @override
  bool cacheRootIsCleanedFileByFile = false;

  /// While true, [lockFile] holds nothing and waits for nothing: a writer that
  /// is not cellar takes none of its locks.
  bool ignoreLocks = false;

  /// The files whose lock is held now, by any backend built on this disk: the
  /// path each was locked at, and how it is held, [_exclusiveHold] or the number
  /// of shared holds. A lock belongs to the file: one that was deleted and made
  /// again is another. A state that [afterKill] or [crashStates] builds holds
  /// none, since every lock dies with its process.
  final Map<_Inode, ({String path, int holds})> _locked = {};

  /// How many locks are held now.
  int get locksHeld => _locked.length;

  /// The paths of the locks held now.
  Set<String> get heldLockPaths => {
    for (final (:path, holds: _) in _locked.values) path,
  };

  /// How many lock files were opened, by [lockFile] and by the lock files that
  /// stay open, and how many were closed.
  int lockFilesOpened = 0;

  /// See [lockFilesOpened].
  int lockFilesClosed = 0;

  /// Creates the file when it is missing, as two mutations at most: the
  /// folders above it, then the file. A new file is created like any other: its
  /// name waits in its folder's pending operations until the folder is
  /// flushed, so a crash state may hold neither the name nor the file. The lock
  /// waits as the real one does, in a retry loop that never blocks.
  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) async {
    await eventLoopTurn();
    _alive();
    var file = await _lockFileAt(path);
    if (!lockSupported || ignoreLocks) return NoStoreLock();
    lockFilesOpened++;
    try {
      return await retryLock(path, wait, () async {
        _alive();
        // Each try opens the file at the path.
        if (_lookup(path) case final _Inode now) file = now;
        return _tryLock(file, path, shared: shared);
      });
    } finally {
      // Its close goes with the lock's release, or with the refusal.
      lockFilesClosed++;
    }
  }

  /// The file at [path], made first when it is missing.
  Future<_Inode> _lockFileAt(String path) async {
    final existing = _lookup(path);
    if (existing is _Folder) throw _notAFile(path);
    if (existing is _Inode) return existing;
    if (refusesNewFiles) {
      throw FileSystemException(
        'No space left on device',
        path,
        const OSError('No space left on device', 28),
      );
    }
    final folder = _in(path).substring(0, _in(path).lastIndexOf('/'));
    if (_lookup(folder) is! _Folder) {
      await createFolder(folder);
      // Another instance may have made it meanwhile: a create opens that one.
      if (_lookup(path) case final _Inode there) return there;
    }
    _mutate();
    final made = _Inode()..durable = Uint8List(0);
    _parentOf(path)!.pending.add(_Link(_nameOf(path), made));
    return made;
  }

  StoreLock? _tryLock(_Inode file, String path, {required bool shared}) {
    final held = _locked[file]?.holds;
    if (held != null && !(shared && held > 0)) return null;
    // Two spellings of one path are one path.
    final spelled = '/${_segments(path).join('/')}';
    _locked[file] = (
      path: spelled,
      holds: shared ? (held ?? 0) + 1 : _exclusiveHold,
    );
    return _HeldLock(_locked, file, shared: shared);
  }

  /// Stays open as on a POSIX system, by the same code; in Windows style it is
  /// opened for each lock.
  @override
  LockFile openLockFile(String path) => _windowsStyle
      ? ReopenedLockFile(this, path)
      : StandingLockFile(
          path,
          open: () async {
            await eventLoopTurn();
            _alive();
            final file = await _lockFileAt(path);
            lockFilesOpened++;
            return _VolatileLockFile(this, path, file);
          },
          lockAnew: ({required wait, required shared}) =>
              lockFile(path, wait: wait, shared: shared),
        );

  @override
  Future<bool?> isLockFree(String path) async {
    if (!lockSupported) return null;
    if (_lookup(path) is! _Inode) return false;
    try {
      await (await lockFile(path, wait: Duration.zero)).release();
      return true;
    } on FileSystemException {
      return false;
    }
  }

  /// Holds the lock while it deletes, as the POSIX ports do.
  @override
  Future<bool> deleteFreeLock(String path) async {
    if (!lockSupported) {
      await deleteFile(path);
      return true;
    }
    if (_lookup(path) is! _Inode) return false;
    final StoreLock lock;
    try {
      lock = await lockFile(path, wait: Duration.zero);
    } on FileSystemException {
      return false;
    }
    try {
      await deleteFile(path);
    } finally {
      await lock.release();
    }
    return true;
  }

  /// One mutation: the bytes replace the first bytes of the file, pending
  /// until a flush, and a longer file keeps its tail.
  @override
  Future<void> overwriteFile(String path, Uint8List bytes) async {
    await eventLoopTurn();
    _mutate();
    final node = _lookup(path);
    if (node is! _Inode) throw _missing(path);
    final visible = node.visible;
    final length = bytes.length > visible.length
        ? bytes.length
        : visible.length;
    node.pending = Uint8List(length)
      ..setRange(0, visible.length, visible)
      ..setRange(0, bytes.length, bytes);
    node.modified = _rounded(_now());
  }

  @override
  Future<void> setModified(String path, DateTime time) async {
    await eventLoopTurn();
    _count('setModified');
    _mutate();
    final node = _lookup(path);
    if (node is! _Inode) throw _missing(path);
    node.modified = _rounded(time);
  }

  /// What [now] answers when set: a law that must show the backend never reads
  /// the clock sets this to a function that throws. File times still come from
  /// the disk's own clock.
  DateTime Function()? readsClock;

  @override
  DateTime now() => (readsClock ?? _now)();

  @override
  Duration monotonic() => systemClock.monotonic();

  @override
  Future<bool> excludeFromBackup(String directoryPath) async {
    await eventLoopTurn();
    _alive();
    return false;
  }

  /// When set, [removeOwnExclusion] throws it; tests use it to make a failed
  /// removal.
  FileSystemException? backupRemovalFailure;

  /// How many times [removeOwnExclusion] was called.
  int backupRemovals = 0;

  @override
  Future<void> removeOwnExclusion(String directoryPath) async {
    await eventLoopTurn();
    _alive();
    backupRemovals++;
    final failure = backupRemovalFailure;
    if (failure != null) throw failure;
  }

  // ── Internals ──

  void _alive() {
    if (_crashed) throw SimulatedCrash(_mutations);
  }

  /// Counts one flush, and throws the injected flush fault when it is the one.
  void _countFlush() {
    _alive();
    _flushes++;
    if (_throwAtFlush == _flushes) {
      final error = _throwFlushError!;
      _throwAtFlush = null;
      _throwFlushError = null;
      throw error;
    }
  }

  void _mutate() {
    _alive();
    if (readOnly) {
      throw FileSystemException(
        'Read-only file system',
        '',
        const OSError('Read-only file system', 30),
      );
    }
    _mutations++;
    final crashAt = _crashAt;
    if (crashAt != null && _mutations >= crashAt) {
      _crashed = true;
      throw SimulatedCrash(_mutations);
    }
    final error = _throwError;
    if (error != null && _mutations == _throwAt) {
      _throwError = null;
      _throwAt = null;
      throw error;
    }
  }

  void _readable(String path) {
    final error = _readErrors[path];
    if (error != null) throw error;
    final node = _lookup(path);
    if (node is _Inode && node.unreadable) {
      throw FileSystemException(
        'Cannot open file',
        path,
        const OSError('Permission denied', 13),
      );
    }
  }

  /// The error of a listing of [path]. Windows names the folder of a failed
  /// listing with a `\*` at its end, in the long form.
  void _readableFolder(String path) {
    final error = _readErrors[path];
    if (error == null) return;
    if (!_windowsStyle) throw error;
    throw FileSystemException(
      error.message,
      '${listingPath(_in(path))}\\*',
      error.osError,
    );
  }

  void _answerable(String path) {
    final error = _existenceErrors[path];
    if (error != null) throw error;
  }

  /// The names of [path], each spelled as the entry it finds under its parent
  /// when the disk folds case. A name with no entry is kept as it is.
  List<String> _segments(String path) {
    final names = [
      for (final s in _in(path).split('/'))
        if (s.isNotEmpty && s != '.') s,
    ];
    if (!_foldsCase) return names;
    final spelled = <String>[];
    _Node? node = _root;
    for (final name in names) {
      if (node is _Folder) {
        final entries = node.view();
        final found = entries.containsKey(name)
            ? name
            : entries.keys.firstWhere(
                (key) => key.toLowerCase() == name.toLowerCase(),
                orElse: () => name,
              );
        spelled.add(found);
        node = entries[found];
      } else {
        spelled.add(name);
        node = null;
      }
    }
    return spelled;
  }

  String _nameOf(String path) => _segments(path).last;

  /// The last name of [path] as it is spelled there, not as the disk finds it.
  String _rawNameOf(String path) =>
      _in(path).split('/').lastWhere((s) => s.isNotEmpty && s != '.');

  _Node? _lookup(String path) {
    if (path.length > pathLimit) return null;
    _Node node = _root;
    for (final name in _segments(path)) {
      if (node is! _Folder) return null;
      final child = node.view()[name];
      if (child == null) return null;
      node = child;
    }
    return node;
  }

  /// The existing folder that holds [path], or null.
  _Folder? _parentOf(String path) {
    final segments = _segments(path);
    if (segments.isEmpty) return null;
    final parent = _lookup(segments.sublist(0, segments.length - 1).join('/'));
    return parent is _Folder ? parent : null;
  }

  /// Refuses a path with a name over 255 UTF-8 bytes, as every disk does. The
  /// number is macOS's `ENAMETOOLONG`, measured on the Mac; Linux's is 36.
  void _nameFits(String path) {
    for (final name in _in(path).split('/')) {
      if (utf8.encode(name).length > 255) {
        throw FileSystemException(
          'File name too long',
          path,
          const OSError('File name too long', 63),
        );
      }
    }
  }

  /// A missing file or folder fails as `dart:io` fails it: a
  /// [PathNotFoundException] with the OS error 2, so a catch of the base type
  /// holds and a catch of the subtype holds too.
  PathNotFoundException _missing(String path) => PathNotFoundException(
    path,
    const OSError('No such file or directory', 2),
  );

  FileSystemException _notAFile(String path) =>
      FileSystemException('Is a directory', path);

  FileSystemException _notAFolder(String path) =>
      FileSystemException('Not a directory', path);
}

/// How many states an inode's bytes have in a crash state: a pending inode
/// has four (see [_bytesOf]), an inode with only ordered bytes three.
int _choicesOf(_Inode inode) => inode.pending != null ? 4 : 3;

/// The bytes of [inode] in the crash state that takes choice [pick] of
/// [_choicesOf]. With pending bytes the choices are: what the disk held before
/// them (ordered, else durable, else empty), the first half of the pending
/// bytes, the pending bytes whole, and the pending length in zero bytes. With
/// ordered bytes only: what was durable, the first half of the ordered bytes,
/// the ordered bytes whole. Ordered and durable bytes are never zero-filled.
Uint8List _bytesOf(_Inode inode, int pick) {
  final pending = inode.pending;
  final ordered = inode.ordered;
  if (pending == null && ordered == null) {
    return inode.durable ?? Uint8List(0);
  }
  if (pending == null) {
    final bytes = ordered!;
    return switch (pick) {
      0 => inode.durable ?? Uint8List(0),
      1 => Uint8List.sublistView(bytes, 0, bytes.length ~/ 2),
      _ => bytes,
    };
  }
  final before = ordered ?? inode.durable ?? Uint8List(0);
  return switch (pick) {
    0 => before,
    1 => Uint8List.sublistView(pending, 0, pending.length ~/ 2),
    2 => pending,
    _ => Uint8List(pending.length),
  };
}

/// Whether a crash state that keeps a rename made after a flush can hold
/// [inode] with choice [pick]: its bytes are whole, or some pending bytes are
/// there, which the flush ordered before the rename.
bool _keepsOrdered(_Inode inode, int pick) =>
    inode.pending != null || pick == 2;

sealed class _Node {
  /// The device it lies on: 0, or the number [VolatileFileSystem.mount] gave.
  int device = 0;
}

final class _Inode extends _Node {
  Uint8List? durable;
  Uint8List? ordered;
  Uint8List? pending;
  DateTime modified = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  /// Set by a barrier flush that an injected fault failed: every later flush
  /// of the file succeeds and does nothing.
  bool dropped = false;

  /// Set by [VolatileFileSystem.makeUnreadable]: every read of the file fails.
  bool unreadable = false;

  Uint8List get visible => pending ?? ordered ?? durable ?? Uint8List(0);
}

final class _Folder extends _Node {
  /// The time the folder last gained an entry or was made.
  DateTime modified = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  final Map<String, _Node> durable = {};
  final List<_EntryOp> pending = [];

  Map<String, _Node> view() {
    final entries = Map<String, _Node>.of(durable);
    for (final op in pending) {
      op.apply(entries);
    }
    return entries;
  }
}

/// Whether a bytes-only inode is flushed at this moment: its pending bytes are
/// none and some bytes are ordered. An entry operation made now on it is
/// [_EntryOp.afterFlush].
bool _flushedAt(_Node? node) =>
    node is _Inode && node.pending == null && node.ordered != null;

sealed class _EntryOp {
  void apply(Map<String, _Node> entries);

  /// The names of its folder that the operation makes or removes.
  Set<String> get names;

  /// The inode this operation makes visible, or null for an operation that
  /// makes none visible.
  _Node? get moved => null;

  /// Whether the inode [moved] had its bytes ordered and no pending bytes when
  /// the operation was made. A crash state that keeps the operation keeps
  /// those bytes whole; see `crashStates`.
  bool afterFlush = false;

  /// The device the change was made on.
  int device = 0;

  /// How many barriers the disk had taken when the change was made.
  int madeAfter = 0;

  /// Whether the change's folder was flushed after it.
  bool flushed = false;

  /// The first barrier after that flush, or null. A crash state that loses the
  /// change keeps none made after it on the same device.
  int? flushedBy;
}

final class _Link extends _EntryOp {
  _Link(this.name, this.target) {
    afterFlush = _flushedAt(target);
  }

  final String name;
  final _Node target;

  /// For the link half of an atomic rename between folders: the unlink half
  /// and the folder that holds it. Null otherwise.
  _Unlink? unlink;
  _Folder? unlinkFolder;

  @override
  _Node get moved => target;

  @override
  void apply(Map<String, _Node> entries) => entries[name] = target;

  @override
  Set<String> get names => {name};
}

final class _Unlink extends _EntryOp {
  _Unlink(this.name, {this.link, this.linkFolder});

  final String name;

  /// For the unlink half of a rename between folders: the link half, and the
  /// folder that holds it. Null for a plain unlink.
  _Link? link;
  _Folder? linkFolder;

  @override
  void apply(Map<String, _Node> entries) => entries.remove(name);

  @override
  Set<String> get names => {name};
}

final class _Rename extends _EntryOp {
  _Rename(this.from, this.to, this.node) {
    afterFlush = _flushedAt(node);
  }

  final String from;
  final String to;

  /// The node the rename moves: a file or a folder.
  final _Node node;

  @override
  _Node get moved => node;

  @override
  void apply(Map<String, _Node> entries) {
    final node = entries.remove(from);
    if (node != null) entries[to] = node;
  }

  @override
  Set<String> get names => {from, to};
}

/// The count a lock holds a path with when it is exclusive.
const int _exclusiveHold = -1;

final class _HeldLock implements StoreLock {
  _HeldLock(this._locked, this._file, {required this.shared});

  final Map<_Inode, ({String path, int holds})> _locked;
  final _Inode _file;
  final bool shared;
  bool _released = false;

  @override
  Future<void> release() async {
    await eventLoopTurn();
    if (_released) return;
    _released = true;
    final held = _locked[_file];
    if (held == null) return;
    if (shared && held.holds > 1) {
      _locked[_file] = (path: held.path, holds: held.holds - 1);
    } else {
      _locked.remove(_file);
    }
  }
}

final class _VolatileLockFile implements OpenLockFile {
  _VolatileLockFile(this._disk, this._path, this._file);

  final VolatileFileSystem _disk;
  final String _path;
  final _Inode _file;

  @override
  Future<StoreLock?> tryLock({required bool shared}) async {
    _disk._alive();
    if (!_disk.lockSupported || _disk.ignoreLocks) return NoStoreLock();
    return _disk._tryLock(_file, _path, shared: shared);
  }

  @override
  Future<bool?> isAtItsPath() async {
    await eventLoopTurn();
    _disk._alive();
    return identical(_disk._lookup(_path), _file);
  }

  @override
  void close() => _disk.lockFilesClosed++;
}

final class _Writer implements FileWriter {
  _Writer(this._disk, this._inode);

  final VolatileFileSystem _disk;
  final _Inode _inode;

  @override
  Future<void> add(List<int> bytes) async {
    _disk._mutate();
    _inode.pending = Uint8List.fromList([..._inode.visible, ...bytes]);
    _inode.modified = _disk._now();
  }

  @override
  Future<void> close() async {
    await eventLoopTurn();
    _disk._mutate();
  }
}

/// Copies a disk's nodes and their pending entry operations, each once, so the
/// copy's rename halves point at the copy's own nodes.
final class _KilledCopy {
  final Map<_Node, _Node> _nodes = {};
  final Map<_EntryOp, _EntryOp> _ops = {};

  _Node node(_Node node) {
    final known = _nodes[node];
    if (known != null) return known;
    switch (node) {
      case _Inode():
        final copy = _Inode()
          ..modified = node.modified
          ..device = node.device
          ..dropped = node.dropped
          ..durable = node.durable == null
              ? null
              : Uint8List.fromList(node.durable!)
          ..ordered = node.ordered == null
              ? null
              : Uint8List.fromList(node.ordered!)
          ..pending = node.pending == null
              ? null
              : Uint8List.fromList(node.pending!);
        _nodes[node] = copy;
        return copy;
      case _Folder():
        final copy = _Folder()
          ..modified = node.modified
          ..device = node.device;
        _nodes[node] = copy;
        node.durable.forEach(
          (name, child) => copy.durable[name] = this.node(child),
        );
        for (final op in node.pending) {
          copy.pending.add(this.op(op));
        }
        return copy;
    }
  }

  _EntryOp op(_EntryOp op) {
    final known = _ops[op];
    if (known != null) return known;
    return _opCopy(op)
      ..madeAfter = op.madeAfter
      ..flushed = op.flushed
      ..flushedBy = op.flushedBy
      ..device = op.device;
  }

  _EntryOp _opCopy(_EntryOp op) {
    switch (op) {
      case _Link():
        final copy = _Link(op.name, node(op.target));
        copy.afterFlush = op.afterFlush;
        _ops[op] = copy;
        copy.unlink = op.unlink == null ? null : this.op(op.unlink!) as _Unlink;
        copy.unlinkFolder = op.unlinkFolder == null
            ? null
            : node(op.unlinkFolder!) as _Folder;
        return copy;
      case _Unlink():
        final copy = _Unlink(op.name);
        _ops[op] = copy;
        copy.link = op.link == null ? null : this.op(op.link!) as _Link;
        copy.linkFolder = op.linkFolder == null
            ? null
            : node(op.linkFolder!) as _Folder;
        return copy;
      case _Rename():
        final copy = _Rename(op.from, op.to, node(op.node));
        copy.afterFlush = op.afterFlush;
        _ops[op] = copy;
        return copy;
    }
  }
}
