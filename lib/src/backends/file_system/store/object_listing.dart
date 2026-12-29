import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show nameOf;
import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    as fsnames;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/failure_mapping.dart';
import 'package:cellar/src/backends/file_system/store/object_pairs.dart';
import 'package:cellar/src/backends/file_system/store/own_files.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_opening.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/foundation/event_loop/loop_share.dart';
import 'package:cellar/src/foundation/sort_in_turns.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;

/// A key of a walk, and whether its sidecar is in the folder listing it came
/// from.
typedef WalkKey = ({String key, bool sidecar});

/// A name of a folder listing, and what the listing is sorted by: the name, or
/// for a folder the name and `/`.
typedef _Listed = ({String name, String sortKey, bool isFile});

/// What one folder holds: every name in order, and the names of the files and of
/// the folders as sets. The sidecar of a body is in the same listing, so its name
/// is known here and a listing never stats a sidecar to learn whether it exists.
///
/// All of it lives until the folder is walked, and two names stand for each
/// object, so it holds no path: a path is the folder's and a name.
typedef _Names = ({
  List<_Listed> sorted,
  Set<String> files,
  Set<String> folders,
});

int _bySortKey(_Listed a, _Listed b) => a.sortKey.compareTo(b.sortKey);

/// Walks the tree and answers its keys and entries.
final class ObjectListing {
  /// Made once by the backend, after the parts it works with.
  ObjectListing({
    required this._context,
    required this._gate,
    required this._opening,
    required this._ownFiles,
    required this._pairs,
    required this._paths,
    required this._failures,
  });
  final StoreContext _context;
  final CommitGate _gate;
  final StoreOpening _opening;
  final OwnFiles _ownFiles;
  final ObjectPairs _pairs;
  final StorePaths _paths;
  final FailureMapping _failures;

  /// The nearest ancestor of [key] that is an object, or null. Called only
  /// after a write found a name on the way to be a file, so the common path
  /// never pays for it.
  Future<String?> objectAbove(String key) async {
    for (final ancestor in keys.keyAncestors(key)) {
      if (await _context.os.fileExists(_paths.file(ancestor))) return ancestor;
    }
    return null;
  }

  /// The first object under the folder of [key], or null. Called only after a
  /// write found the key's path to be a folder.
  Future<String?> objectBelow(String key) async {
    await for (final below in keysUnder('$key/')) {
      return below.key;
    }
    return null;
  }

  /// The body's facts and the information of one entry of a listing, of one
  /// version of the object: null when the object is gone. The information is null
  /// when it cannot be read, so one unreadable sidecar leaves its entry without
  /// information and the rest of the page whole. `head` of the key reports the
  /// failure.
  Future<({FileFacts facts, ObjectInfo? info})?> _listedInfo(
    String key,
    String path,
    FileFacts facts, {
    required bool? sidecarListed,
  }) async {
    try {
      final info = await _pairs.infoOf(
        key,
        path,
        facts,
        sidecarListed: sidecarListed,
      );
      return (facts: facts, info: info);
    } on Contended {
      // A listing holds no stripe. The entry is read again under the key's
      // stripe, from the body's facts taken there, so the listing never
      // reports an entry it could read as one without its information.
      return _gate.underStripes({_gate.stripeOf(key)}, (_) async {
        final now = await _context.os.statFile(path);
        if (now == null) return null;
        try {
          // The folder listing is old by now, so the sidecar is looked for.
          return (facts: now, info: await _pairs.infoOf(key, path, now));
        } on StorageError {
          return (facts: now, info: null);
        } on FileSystemException {
          return (facts: now, info: null);
        }
      });
    } on StorageError {
      return _unreadable(path);
    } on FileSystemException {
      return _unreadable(path);
    }
  }

  /// The entry of the object at [path], whose information could not be read:
  /// null when the object went meanwhile.
  Future<({FileFacts facts, ObjectInfo? info})?> _unreadable(
    String path,
  ) async {
    final now = await _context.os.statFile(path);
    return now == null ? null : (facts: now, info: null);
  }

  /// What `FileSystemBackend.listPage` does.
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    _context.checkNotDisposed();
    validatePageLimit(limit);
    final after = _cursorKey(cursor, prefix);
    return _opening.reading(prefix, () async {
      final keys = <WalkKey>[];
      var more = false;
      await for (final walked in keysUnder(prefix, after: after)) {
        if (keys.length == limit) {
          more = true;
          break;
        }
        keys.add(walked);
      }
      final entries = await _entriesOf(keys, withInfo: withInfo);
      await _gate.checkEpoch();
      return ListPage(
        entries: entries,
        cursor: more ? '$_cursorTag${keys.last.key}' : null,
      );
    });
  }

  /// What `FileSystemBackend.walk` does.
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    return _walkEntries(
      prefix,
      withInfo: withInfo,
      ready: _opening.forStream(prefix),
    );
  }

  /// The entries of a walk: each folder is listed once as [keysUnder] goes,
  /// and the entries are read in batches of [_batch] ahead of the caller, so
  /// an entry may describe an object removed after the caller paused. Nothing
  /// but the names of the folder being walked is held.
  Stream<ObjectEntry> _walkEntries(
    String prefix, {
    required bool withInfo,
    required Future<void>? ready,
  }) async* {
    yield* _walkWithin(prefix, withInfo: withInfo, ready: ready);
    // The walk's last answer is given under a mark this build may use.
    await _opening.reading(prefix, _gate.checkEpoch);
  }

  Stream<ObjectEntry> _walkWithin(
    String prefix, {
    required bool withInfo,
    required Future<void>? ready,
  }) async* {
    _context.checkNotDisposed();
    if (ready != null) await ready;
    var pending = <WalkKey>[];
    await for (final walked in _failures.stream(prefix, keysUnder(prefix))) {
      pending.add(walked);
      if (pending.length < _batch) continue;
      final batch = pending;
      pending = <WalkKey>[];
      final entries = await _opening.reading(
        prefix,
        () => _entriesOf(batch, withInfo: withInfo),
      );
      for (final entry in entries) {
        yield entry;
      }
    }
    if (pending.isEmpty) return;
    final entries = await _opening.reading(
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
    List<WalkKey> keys, {
    required bool withInfo,
  }) async {
    final entries = <ObjectEntry>[];
    for (var i = 0; i < keys.length; i += _batch) {
      final batch = keys.skip(i).take(_batch).toList();
      final facts = await Future.wait([
        for (final walked in batch)
          _context.os.statFile(_paths.file(walked.key)),
      ]);
      final read = await Future.wait([
        for (var j = 0; j < batch.length; j++)
          if (facts[j] case final fact?)
            withInfo
                ? _listedInfo(
                    batch[j].key,
                    _paths.file(batch[j].key),
                    fact,
                    sidecarListed: batch[j].sidecar,
                  )
                : Future.value((facts: fact, info: null))
          else
            Future<({FileFacts facts, ObjectInfo? info})?>.value(),
      ]);
      for (var j = 0; j < batch.length; j++) {
        final entry = read[j];
        if (entry == null) continue; // deleted since the walk saw it
        entries.add(
          ObjectEntry(
            key: batch[j].key,
            storedBytes: entry.facts.size,
            lastModified: entry.facts.modified.toUtc(),
            info: entry.info,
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

  /// The keys under [prefix] in the order of [listPage], skipping the keys up
  /// to and including [after] when it is given.
  ///
  /// RAW string-prefix contract: the walk starts in the deepest directory
  /// that fully contains every candidate (the prefix's last full segment) and
  /// takes the names there that begin with the rest of the prefix. One pass
  /// covers subtree keys ('photos/'), siblings sharing a partial segment
  /// ('photos' matching photos_old/x, photos2), and arbitrarily deep keys
  /// under either.
  Stream<WalkKey> keysUnder(String prefix, {String? after}) async* {
    final cut = prefix.lastIndexOf('/') + 1;
    final full = prefix.substring(0, cut);
    final startNames = full.isEmpty
        ? const <String>[]
        : fsnames.pathOf(full.substring(0, full.length - 1));
    final parent = _paths.folderOfNames(startNames);
    if (!await _context.os.folderExists(parent)) return;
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

  /// Lists [folder] and sorts what is in it.
  ///
  /// The names arrive in batches, so what is done for each of them is spread
  /// over the listing: the runs are sorted as they fill up, and only their
  /// merge is left for the end.
  Future<_Names> _namesIn(String folder) async {
    final runs = <List<_Listed>>[];
    var run = <_Listed>[];
    final files = <String>{};
    final folders = <String>{};
    var met = 0;
    await for (final entry in _context.os.listFolder(
      folder,
      recursive: false,
    )) {
      final name = nameOf(entry.path);
      (entry.isFile ? files : folders).add(name);
      run.add((
        name: name,
        sortKey: entry.isFile ? name : '$name/',
        isFile: entry.isFile,
      ));
      if (run.length == sortRunLength) {
        runs.add(run..sort(_bySortKey));
        run = [];
      }
      // The disk is faster than this loop, and its batches would queue up.
      if (LoopShare.dueAt(met++) case final turn?) await turn;
    }
    if (run.isNotEmpty) runs.add(run..sort(_bySortKey));
    return (
      sorted: await mergeInTurns(runs, _bySortKey),
      files: files,
      folders: folders,
    );
  }

  /// The keys in [folder], which sits [level] names below the bucket and under
  /// the decoded key [keyHead] (null at the bucket), in the order of the names
  /// on disk (folders sort as their name and `/`).
  ///
  /// A folder whose name is a split piece is entered with its name kept, so a
  /// segment is decoded once its pieces are whole, from the names of the file
  /// that ends it. A key is yielded only when [fsnames.keyOf] of its names
  /// gives it back and it starts with [prefix] as a key: the prefix's last part
  /// is matched on the decoded segment, never on the name. At the folder of the
  /// prefix's full segments ([startDepth]) a complete segment whose decoded
  /// form does not start with [partial] is skipped with its subtree. [after] is
  /// the names of the cursor's key; below its own level it resumes after the
  /// cursor's position.
  Stream<WalkKey> _walkFolder(
    String folder,
    String prefix, {
    required int level,
    required String? keyHead,
    required int startDepth,
    required String partial,
    required List<String>? after,
    required List<String> pending,
  }) async* {
    final _Names names;
    try {
      names = await _namesIn(folder);
    } on FileSystemException catch (error, stack) {
      // A folder removed since the walk reached it holds no keys.
      if (!await _context.os.folderExists(folder)) return;
      Error.throwWithStackTrace(error, stack);
    }
    final (:sorted, :files, :folders) = names;
    // The bucket's own folder is named with its slash.
    final within = folder.endsWith('/') ? folder : '$folder/';
    // The cursor's sort key at this level: its name, or its name and `/` when
    // the cursor lies below this name.
    String? cursorKey;
    if (after != null && level < after.length) {
      cursorKey = level < after.length - 1 ? '${after[level]}/' : after[level];
    }
    for (final (i, (:name, :sortKey, :isFile)) in sorted.indexed) {
      // A cursor near the end skips every name before it.
      if (LoopShare.dueAt(i) case final turn?) await turn;
      if (level == 0 && name == keys.reservedFolderName) continue;
      List<String>? below;
      if (cursorKey != null) {
        final order = sortKey.compareTo(cursorKey);
        if (order < 0) continue;
        if (order == 0) {
          // The cursor's own name: a file was the cursor and is done; a folder
          // on the path to the cursor is entered and resumed inside.
          if (isFile) continue;
          below = after;
        }
      }
      final ended = pending.isEmpty ? [name] : [...pending, name];
      if (isFile) {
        // A metadata file beside its object, the common case, costs no look.
        if (name.endsWith(keys.sidecarSuffix) &&
            files.contains(
              name.substring(0, name.length - keys.sidecarSuffix.length),
            )) {
          continue;
        }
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
        if (OwnFiles.mayBe(key) &&
            await _ownFiles.whose('$within$name') != FileOf.caller) {
          continue;
        }
        final sidecar = '$name${keys.sidecarSuffix}';
        yield (
          key: key,
          sidecar: files.contains(sidecar) || folders.contains(sidecar),
        );
      } else if (fsnames.isSplitPiece(name)) {
        yield* _walkFolder(
          '$within$name',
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
          '$within$name',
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
}
