/// The names rung: renames each name an earlier build wrote plain to the name
/// the format gives its key.
///
/// A plain name is one the name grammar does not accept as a segment: `aA`,
/// `My File.txt`, `!notes!.txt`, a name over the limit made of capitals. Every
/// name it writes comes from `pathOf`, and the format's door holds it to that.
///
/// The rung works in phases over the whole store, each walk with one rule, and
/// each phase from the second on ends with one flush of the folders changed:
///
/// Pairs, before all others: a sidecar that differs from its body's name only
/// in case is renamed to the body's spelling, so the object keeps its content
/// type and metadata. Such a sidecar is an earlier object's spelling that a
/// folding disk left beside this body. A refused rename leaves the pair plain
/// for this run, and `keptNames` reads it whole.
///
/// A body whose name lost its trailing dots: some systems drop them from a file's
/// name, so the object `Mr.` lies in the file `Mr`, while its sidecar, whose dots
/// are not trailing, is `Mr..meta.json`. That sidecar is the only evidence. On a
/// port that says its system drops them, such a body goes to the name of the key
/// the sidecar spells, with the bodies, and its sidecar follows with the
/// sidecars. Two sidecars that could claim one body prove nothing: both stay.
///
/// 0. Folders, top down: a plain folder whose target is free is renamed; one
///    whose target exists is merged into it, its contents moving on in the
///    later phases.
/// 1. Stale sidecars: a plain body with no plain sidecar takes its target's
///    sidecar away, before any body moves.
/// 2. Bodies: every plain body is renamed over its target.
/// 3. Sidecars: every plain sidecar left with no plain body beside it is renamed
///    over its target.
/// 4. Merged folders, now empty, are removed.
///
/// In a folder that is merged every body moves, plain or not, with its sidecar.
///
/// The order is what makes a cut safe. No sidecar moves before every body is
/// durable, so a target's sidecar beside a plain body can only be an older
/// object's, and a lost delete of phase 1 is done again, since no body has
/// moved yet. A disk may keep a later rename and lose an earlier one, so two
/// renames that must keep their order lie in two phases.
///
/// Strangers, write temps, tombstones and the pieces of split names are left as
/// they are.
library;

import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/format/file_system_keys.dart'
    show sidecarSuffix, tombstoneSuffix, writeTempSuffix;
import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show nameOf, parentOf;
import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    as fsnames;
import 'package:cellar/src/backends/file_system/os/file_system_os.dart'
    show FolderEntry, isGoneNow;
import 'package:cellar/src/backends/file_system/os/spec_checked_os.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:cellar/src/core/key_validation.dart' show isStateKey;

/// How many renames pass between two progress notices.
const int namesRungNoticeEvery = 5000;

/// The names an earlier build left plain under one bucket, renamed in place.
final class FileSystemNamesRung {
  /// A rung over the bucket at [folder].
  FileSystemNamesRung({
    required this.os,
    required this.folder,
    required this.durability,
    this.onNotice,
    this.noticeEvery = namesRungNoticeEvery,
  });

  /// The operating system behind the format's door.
  final SpecCheckedFileSystemOs os;

  /// The bucket's folder.
  final String folder;

  /// How a flush is made durable.
  final Durability durability;

  /// Where progress is reported, or null.
  final void Function(String message)? onNotice;

  /// How many renames pass between two progress notices.
  final int noticeEvery;

  /// The folders the current phase changed, by their path.
  final Set<String> _touched = {};

  /// The bodies and sidecars of pairs whose rename was refused: they move in
  /// no phase of this run, so each keeps its partner beside it.
  final Set<String> _paired = {};

  int _pending = 0;
  int _renamed = 0;
  int _failures = 0;

  /// The failure that stopped the phases, when the volume as a whole cannot
  /// change: no room, a read-only volume, or a flush that failed.
  FileSystemException? _stopped;

  /// The first failure of the rung, of any kind, or null when none came.
  FileSystemException? firstError;

  bool _vanished = false;

  /// Whether a folder the rung listed was gone: its listing was empty because
  /// it had vanished, not because it was empty. The rung's answer is then no
  /// answer for the whole store, so no mark may follow it.
  bool get vanished => _vanished;

  /// How many names one rename refused without stopping the rung.
  int get failures => _failures;

  /// Whether [entry], met by a walk that knows nothing of the folders above it,
  /// may be plain. A piece of a split name is answered no: only [countPlain]
  /// reads it with the pieces before it.
  static bool looksPlain(FolderEntry entry) {
    final name = nameOf(entry.path);
    if (name.startsWith('!-') || _isPiece(name)) return false;
    if (!entry.isFile) return _isPlainFolder(name);
    return _isSidecar(name) ? _isPlainOrphanSidecar(name) : _isPlainFile(name);
  }

  /// How many names are plain under the bucket. Reads only.
  Future<int> countPlain() => _countIn(folder);

  /// The names still plain once the phases ran, as the failure set: the
  /// canonical full path of each to its actual full path. A name below a plain
  /// folder is in the set whether it is plain or not, since its key moved with
  /// the folder. A plain folder whose canonical folder exists is no entry: it is
  /// a merge that did not finish, and the names below it are entries. Reads only.
  Future<Map<String, String>> keptNames() async {
    final kept = <String, String>{};
    await _keptIn(folder, folder, below: false, inPiece: false, kept: kept);
    // A name another instance removed after its listing is no kept name.
    for (final MapEntry(:key, :value) in kept.entries.toList()) {
      if (await isGoneNow(os, value)) kept.remove(key);
    }
    return kept;
  }

  /// [inPiece] says the folder is a piece of a split name: a file in it is the
  /// name's last piece, judged with the pieces before it, so it is canonical
  /// unless a plain folder above it makes it an entry.
  Future<void> _keptIn(
    String actualDir,
    String canonicalDir, {
    required bool below,
    required bool inPiece,
    required Map<String, String> kept,
  }) async {
    final entries = await _list(actualDir);
    final names = {
      for (final entry in entries)
        if (entry.isFile) nameOf(entry.path),
    };
    final pairs = await _pairsIn(actualDir, names);
    for (final MapEntry(key: body, value: sidecar) in pairs.entries) {
      // Read whole under the body's spelling; it moves at the next open.
      final canonical = '${_piecesOf(body).join('/')}$sidecarSuffix';
      kept['$canonicalDir/$canonical'] = '$actualDir/$sidecar';
    }
    final dotted = await _dottedIn(names, canonicalDir);
    for (final MapEntry(key: body, value: key) in dotted.entries) {
      final canonical = fsnames.pathOf(key).join('/');
      kept['$canonicalDir/$canonical'] = '$actualDir/$body';
      kept['$canonicalDir/$canonical$sidecarSuffix'] =
          '$actualDir/$key$sidecarSuffix';
    }
    final paired = {
      ...pairs.values,
      ...dotted.keys,
      for (final key in dotted.values) '$key$sidecarSuffix',
    };
    for (final entry in entries) {
      final name = nameOf(entry.path);
      if (_isLeftAlone(name)) continue;
      // The entries of a pair are above; its own names are none.
      if (entry.isFile && paired.contains(name)) continue;
      final actual = '$actualDir/$name';
      if (!entry.isFile) {
        if (_isPiece(name)) {
          await _keptIn(
            actual,
            '$canonicalDir/$name',
            below: below,
            inPiece: true,
            kept: kept,
          );
          continue;
        }
        final plain = !inPiece && _isPlainFolder(name);
        final canonical = plain
            ? '$canonicalDir/${fsnames.pathOf(name).join('/')}'
            : '$canonicalDir/$name';
        // A folder whose canonical folder exists is a merge that did not finish:
        // only the names below it are entries.
        if ((plain || below) && !await os.folderExists(canonical)) {
          kept[canonical] = actual;
        }
        await _keptIn(
          actual,
          canonical,
          below: below || plain,
          inPiece: false,
          kept: kept,
        );
        continue;
      }
      final plain = inPiece
          ? false
          : _isSidecar(name)
          ? _isPlainOrphanSidecar(name)
          : _isPlainFile(name);
      if (!plain && !below) continue;
      final String canonical;
      if (!plain) {
        canonical = '$canonicalDir/$name';
      } else if (_isSidecar(name)) {
        final pieces = _piecesOf(_bodyOf(name));
        final last = '${pieces.last}$sidecarSuffix';
        canonical =
            '$canonicalDir/${[...pieces.sublist(0, pieces.length - 1), last].join('/')}';
      } else {
        canonical = '$canonicalDir/${_piecesOf(name).join('/')}';
      }
      kept[canonical] = actual;
    }
  }

  /// Renames every plain name under the bucket, in the phases of the library
  /// comment, flushing at the end of each. Answers how many names it renamed.
  Future<int> renameAll() async {
    // Pairs are not plain names: they are renamed before the count, and are
    // not counted in the notices.
    await _pairsPhase(folder);
    final count = await countPlain();
    if (count == 0) {
      await _flushPhase();
      return 0;
    }
    onNotice?.call(
      'cellar: renaming $count names an earlier build wrote plain',
    );
    _pending = count;
    _renamed = 0;
    // A folder renamed late or never changes nothing for what lies in it, so
    // the folders are flushed with the next phase.
    await _foldersPhase(folder, folder);
    await _stalePhase(folder, folder);
    await _flushPhase();
    await _bodiesPhase(folder, folder);
    await _flushPhase();
    await _sidecarsPhase(folder, folder);
    await _flushPhase();
    await _removeMergedPhase(folder, folder);
    await _flushPhase();
    return _renamed;
  }

  /// Flushes the folders the phase changed, each with its chain up to the
  /// bucket, in one call. A phase that changed nothing makes no call. A flush
  /// that fails stops the phases: the volume is not taking the names.
  Future<void> _flushPhase() async {
    if (_touched.isEmpty) return;
    final chains = <String>{folder};
    for (final dir in _touched) {
      var current = dir;
      while (current.length > folder.length) {
        chains.add(current);
        current = parentOf(current);
      }
    }
    _touched.clear();
    try {
      await os.flush(
        files: const [],
        folders: chains.toList(),
        level: durability,
      );
    } on FileSystemException catch (error) {
      firstError ??= error;
      _stopped ??= error;
    }
  }

  /// Runs one rename of a phase. A failure that says the volume as a whole
  /// cannot change (no room, a read-only volume) stops the phases. Any other
  /// failure leaves this name plain, counts it, and the walk goes on.
  Future<bool> _attempt(
    Future<void> Function() act, {
    bool gated = true,
  }) async {
    if (gated && _stopped != null) return false;
    try {
      await act();
      return true;
    } on FileSystemException catch (error) {
      firstError ??= error;
      if (os.isStoreFull(error) || os.isReadOnlyVolume(error)) {
        _stopped = error;
      } else {
        _failures++;
      }
      return false;
    }
  }

  // Pairs: a sidecar of another spelling of its body's name takes the body's
  // spelling. Only a folding disk answers the body's exact sidecar name yes, so
  // the rename happens there alone; the folder is flushed with phase 1.
  Future<void> _pairsPhase(String dir) async {
    final names = {
      for (final entry in await _list(dir))
        if (entry.isFile) nameOf(entry.path),
    };
    final pairs = await _pairsIn(dir, names);
    for (final MapEntry(key: name, value: sidecar) in pairs.entries) {
      final moved = await _attempt(() async {
        await os.renameOverPlain('$dir/$sidecar', '$dir/$name$sidecarSuffix');
        _touched.add(dir);
      });
      if (!moved) {
        _paired
          ..add('$dir/$name')
          ..add('$dir/$sidecar');
      }
    }
    for (final sub in await _foldersOf(dir)) {
      await _pairsPhase(sub.path);
    }
  }

  /// The bodies of a listing [names] whose name lost its trailing dots, each
  /// with the segment its lone sidecar spells, when the name that segment gets
  /// under [dst] is free. Empty where the system keeps every name as given.
  Future<Map<String, String>> _dottedIn(Set<String> names, String dst) async {
    if (!os.dropsTrailingDots) return const {};
    final claims = <String, List<String>>{};
    for (final name in names) {
      if (!_isSidecar(name) || _isLeftAlone(name)) continue;
      final segment = _bodyOf(name);
      final stored = _withoutTrailingDots(segment);
      if (stored != segment) claims.putIfAbsent(stored, () => []).add(segment);
    }
    final dotted = <String, String>{};
    for (final MapEntry(key: stored, value: segments) in claims.entries) {
      if (segments.length != 1 ||
          !names.contains(stored) ||
          names.contains(segments.single) ||
          names.contains('$stored$sidecarSuffix')) {
        continue;
      }
      if (await os.fileExists(
        [dst, ...fsnames.pathOf(segments.single)].join('/'),
      )) {
        continue;
      }
      dotted[stored] = segments.single;
    }
    return dotted;
  }

  static String _withoutTrailingDots(String name) {
    var end = name.length;
    while (end > 0 && name[end - 1] == '.') {
      end--;
    }
    return name.substring(0, end);
  }

  /// The pairs of [dir], whose files are [names]: a body to the sidecar whose
  /// name differs from its own only in case. Neither has a partner of its exact
  /// name, and the disk itself answers for the body's sidecar, which only a
  /// folding disk does. A listing with no lone sidecar costs one pass over it.
  Future<Map<String, String>> _pairsIn(String dir, Set<String> names) async {
    final lone = <String, String>{
      for (final name in names)
        if (_isSidecar(name) &&
            !_isLeftAlone(name) &&
            !names.contains(_bodyOf(name)))
          _bodyOf(name).toLowerCase(): name,
    };
    if (lone.isEmpty) return const {};
    final pairs = <String, String>{};
    for (final body in names) {
      if (_isSidecar(body) || _isLeftAlone(body)) continue;
      final sidecar = lone[body.toLowerCase()];
      if (sidecar == null || names.contains('$body$sidecarSuffix')) continue;
      if (await os.fileExists('$dir/$body$sidecarSuffix')) {
        pairs[body] = sidecar;
      }
    }
    return pairs;
  }

  // Phase 0: folders, top down. A folder whose target exists stays: the next
  // phases take its content over.
  Future<void> _foldersPhase(String src, String dst) async {
    for (final sub in await _foldersOf(src)) {
      if (_stopped != null) return;
      if (src == dst && !sub.plain) {
        await _foldersPhase(sub.path, sub.path);
        continue;
      }
      // A folder that holds a refused pair stays under its name for this run.
      if (_paired.any((path) => path.startsWith('${sub.path}/'))) continue;
      var target = '';
      var renamed = false;
      final done = await _attempt(() async {
        final parent = await _folderFor(
          dst,
          sub.pieces.sublist(0, sub.pieces.length - 1),
        );
        target = '$parent/${sub.pieces.last}';
        if (await os.fileExists(target)) {
          throw FileSystemException('a file holds the name', target);
        }
        if (await os.folderExists(target)) return;
        try {
          await os.renameFolder(sub.path, target);
        } on FileSystemException catch (error, stack) {
          // Gone since it was listed: nothing is left to rename.
          if (await isGoneNow(os, sub.path)) return;
          Error.throwWithStackTrace(error, stack);
        }
        _touched
          ..add(parentOf(sub.path))
          ..add(parent);
        _count();
        renamed = true;
      });
      if (!done) continue;
      await _foldersPhase(renamed ? target : sub.path, target);
    }
  }

  // Phase 1: a body with no sidecar beside it takes its target's sidecar away.
  Future<void> _stalePhase(String src, String dst) async {
    final entries = await _list(src);
    final names = {for (final entry in entries) nameOf(entry.path)};
    final dotted = await _dottedIn(names, dst);
    for (final entry in entries) {
      final name = nameOf(entry.path);
      if (!entry.isFile || !_bodyMoves(name, src, dst)) continue;
      if (_paired.contains('$src/$name')) continue;
      if (names.contains('$name$sidecarSuffix')) continue;
      if (dotted.containsKey(name)) continue;
      final pieces = _piecesOf(name);
      final dir = await _existingFolder(
        dst,
        pieces.sublist(0, pieces.length - 1),
      );
      if (dir == null) continue;
      final sidecar = '$dir/${pieces.last}$sidecarSuffix';
      if (!await os.fileExists(sidecar)) continue;
      // Not gated by a stop: a body that stays plain must not keep the sidecar
      // of the older object it replaces.
      await _attempt(() async {
        await os.deleteFile(sidecar);
        _touched.add(dir);
      }, gated: false);
    }
    for (final child in await _children(src, dst)) {
      await _stalePhase(child.src, child.dst);
    }
  }

  // Phase 2: every body that moves is renamed over its target.
  Future<void> _bodiesPhase(String src, String dst) async {
    final entries = await _list(src);
    final dotted = await _dottedIn({
      for (final entry in entries)
        if (entry.isFile) nameOf(entry.path),
    }, dst);
    for (final entry in entries) {
      final name = nameOf(entry.path);
      final segment = dotted[name];
      if (!entry.isFile) continue;
      if (segment == null && !_bodyMoves(name, src, dst)) continue;
      if (_paired.contains('$src/$name')) continue;
      final pieces = segment == null
          ? _piecesOf(name)
          : fsnames.pathOf(segment);
      final moved = await _attempt(() async {
        final dir = await _folderFor(dst, pieces.sublist(0, pieces.length - 1));
        final target = '$dir/${pieces.last}';
        if (await os.folderExists(target)) {
          throw FileSystemException('a folder holds the name', target);
        }
        await _moveFile(src, name, dir, pieces.last);
      });
      // Its sidecar stays beside it: alone it would be evidence of nothing.
      if (!moved && segment != null) {
        _paired
          ..add('$src/$name')
          ..add('$src/$segment$sidecarSuffix');
      }
    }
    for (final child in await _children(src, dst)) {
      await _bodiesPhase(child.src, child.dst);
    }
  }

  // Phase 3: every sidecar whose body has moved is renamed over its target.
  Future<void> _sidecarsPhase(String src, String dst) async {
    final entries = await _list(src);
    final names = {for (final entry in entries) nameOf(entry.path)};
    for (final entry in entries) {
      final name = nameOf(entry.path);
      if (!entry.isFile || !_isSidecar(name)) continue;
      final body = _bodyOf(name);
      if (names.contains(body) || !_bodyMoves(body, src, dst)) continue;
      if (_paired.contains('$src/$name')) continue;
      final pieces = _piecesOf(body);
      await _attempt(() async {
        final dir = await _folderFor(dst, pieces.sublist(0, pieces.length - 1));
        await _moveFile(src, name, dir, '${pieces.last}$sidecarSuffix');
      });
    }
    for (final child in await _children(src, dst)) {
      await _sidecarsPhase(child.src, child.dst);
    }
  }

  // Phase 4: a merged folder is removed once it is empty. One that still holds
  // a file that is not the store's (a stranger, a write temp) stays: no key
  // names it, so no listing enters it.
  Future<void> _removeMergedPhase(String src, String dst) async {
    for (final child in await _children(src, dst)) {
      await _removeMergedPhase(child.src, child.dst);
      if (child.src == child.dst || (await _list(child.src)).isNotEmpty) {
        continue;
      }
      await _attempt(() async {
        await os.deleteFolder(child.src, recursive: false);
        _touched.add(parentOf(child.src));
        _count();
      });
    }
  }

  /// Renames the file [name] of [src] to [target] in [dir].
  ///
  /// A power cut can leave one file under both names when the rename crossed
  /// two folders, and a rename between two names of one file does nothing: the
  /// old name is then removed by itself.
  Future<void> _moveFile(
    String src,
    String name,
    String dir,
    String target,
  ) async {
    final from = '$src/$name';
    final to = '$dir/$target';
    try {
      if (src != dir && await _isOneFile(from, to)) {
        await os.deleteFile(from);
      } else {
        await os.renameOver(from, to);
      }
    } on FileSystemException catch (error, stack) {
      // Gone since it was listed, moved by another instance: nothing of this
      // name is left to rename, which is what the rename wanted.
      if (!await isGoneNow(os, from)) Error.throwWithStackTrace(error, stack);
      return;
    }
    _touched
      ..add(src)
      ..add(dir);
    _count();
  }

  Future<bool> _isOneFile(String a, String b) async =>
      await os.fileExists(b) && await os.sameFile(a, b);

  /// The folders of [src] that a phase walks into, each with the folder its
  /// content goes to under [dst]; a folder that is in place goes to itself.
  Future<List<({String src, String dst})>> _children(
    String src,
    String dst,
  ) async {
    final children = <({String src, String dst})>[];
    for (final sub in await _foldersOf(src)) {
      if (src == dst && !sub.plain) {
        children.add((src: sub.path, dst: sub.path));
        continue;
      }
      final to = await _existingFolder(dst, sub.pieces);
      if (to != null) children.add((src: sub.path, dst: to));
    }
    return children;
  }

  /// The folders of keys in [dir]. A split name is one folder: its path runs
  /// through its pieces, so what lies in it is walked like any other content.
  Future<List<({String path, List<String> pieces, bool plain})>> _foldersOf(
    String dir, [
    List<String> before = const [],
  ]) async {
    final folders = <({String path, List<String> pieces, bool plain})>[];
    for (final entry in await _list(dir)) {
      if (entry.isFile) continue;
      final name = nameOf(entry.path);
      final path = '$dir/$name';
      final names = [...before, name];
      if (_isPiece(name)) {
        folders.addAll(await _foldersOf(path, names));
      } else if (before.isNotEmpty) {
        if (fsnames.segmentOf(names) != null) {
          folders.add((path: path, pieces: names, plain: false));
        }
      } else if (!_isStranger(name)) {
        final plain = _isPlainFolder(name);
        folders.add((
          path: path,
          pieces: plain ? fsnames.pathOf(name) : names,
          plain: plain,
        ));
      }
    }
    return folders;
  }

  /// The folder [pieces] makes under [dir], created where it is missing. Each
  /// folder created is flushed before anything is renamed into it, so its name
  /// is on the disk first.
  Future<String> _folderFor(String dir, List<String> pieces) async {
    var current = dir;
    for (final piece in pieces) {
      final next = '$current/$piece';
      if (await os.fileExists(next)) {
        throw FileSystemException('a file holds the name', next);
      }
      if (!await os.folderExists(next)) {
        await os.createFolder(next);
        await os.flush(files: const [], folders: [current], level: durability);
      }
      current = next;
    }
    return current;
  }

  /// The folder [pieces] names under [dir], or null when one of them is missing.
  Future<String?> _existingFolder(String dir, List<String> pieces) async {
    var current = dir;
    for (final piece in pieces) {
      current = [current, piece].join('/');
      if (!await os.folderExists(current)) return null;
    }
    return current;
  }

  /// Counts the plain names under [dir]: bodies, orphan sidecars and folders.
  Future<int> _countIn(String dir) async {
    var count = 0;
    final entries = await _list(dir);
    final names = {for (final entry in entries) nameOf(entry.path)};
    for (final entry in entries) {
      final name = nameOf(entry.path);
      if (entry.isFile) {
        if (_isSidecar(name)) {
          if (!names.contains(_bodyOf(name)) && _isPlainOrphanSidecar(name)) {
            count++;
          }
        } else if (_isPlainFile(name)) {
          count++;
        }
      }
    }
    for (final sub in await _foldersOf(dir)) {
      if (sub.plain && !await _isLeftover(sub.path, dir, sub.pieces)) count++;
      count += await _countIn(sub.path);
    }
    final files = {
      for (final entry in entries)
        if (entry.isFile) nameOf(entry.path),
    };
    return count + (await _dottedIn(files, dir)).length;
  }

  /// Whether the plain folder at [path] is what a finished merge leaves: its
  /// target exists, and it holds only files that are not the store's.
  Future<bool> _isLeftover(String path, String dir, List<String> pieces) async {
    if (await _existingFolder(dir, pieces) == null) return false;
    return _holdsOnlyStrangers(path);
  }

  Future<bool> _holdsOnlyStrangers(String path) async {
    final entries = await _list(path);
    for (final entry in entries) {
      final name = nameOf(entry.path);
      if (entry.isFile ? _isLeftAlone(name) : _isStranger(name)) continue;
      if (entry.isFile || !await _holdsOnlyStrangers('$path/$name')) {
        return false;
      }
    }
    return entries.isNotEmpty;
  }

  void _count() {
    _renamed++;
    if (_renamed == _pending) {
      onNotice?.call('cellar: renamed $_renamed names');
    } else if (_renamed % noticeEvery == 0) {
      onNotice?.call('cellar: renamed $_renamed of $_pending names');
    }
  }

  Future<List<FolderEntry>> _list(String dir) async {
    final listed = await os.listFolder(dir, recursive: false).toList();
    if (listed.isEmpty && await isGoneNow(os, dir)) _vanished = true;
    return listed;
  }

  static String _bodyOf(String sidecar) =>
      sidecar.substring(0, sidecar.length - sidecarSuffix.length);

  static bool _isSidecar(String name) => name.endsWith(sidecarSuffix);

  /// A dot name that is no record: a stranger the rung does not touch.
  static bool _isStranger(String name) =>
      name.startsWith('.') && !isStateKey(name);

  /// A non-final piece of a split name: a folder whose name ends in the split
  /// marker.
  static bool _isPiece(String name) => name.endsWith('!-');

  /// A write temp, a tombstone or a stranger: never renamed.
  static bool _isLeftAlone(String name) =>
      _isStranger(name) ||
      name.contains(writeTempSuffix) ||
      name.contains(tombstoneSuffix);

  /// Whether the format gives [name] to a segment, or it is one of the bucket's
  /// records. A segment is asked and not a whole key: a record under a folder is
  /// a segment that starts with an escaped dot, which alone would be no key.
  static bool _isNamed(String name) =>
      fsnames.segmentOf([name]) != null || isStateKey(name);

  /// Whether the file [name] is a plain body: a name no key's segment gives.
  static bool _isPlainFile(String name) =>
      !_isSidecar(name) && !_isLeftAlone(name) && !_isNamed(name);

  /// Whether the sidecar [name] is plain with no body beside it: its body is
  /// the name of no key.
  static bool _isPlainOrphanSidecar(String name) {
    if (_isLeftAlone(name)) return false;
    return !_isNamed(_bodyOf(name));
  }

  /// Whether the body [name] of [src] goes over to [dst]: a plain one always,
  /// and any body of a folder that is merged into another.
  static bool _bodyMoves(String name, String src, String dst) =>
      _isPlainFile(name) ||
      (src != dst && !_isSidecar(name) && !_isLeftAlone(name));

  /// The names [name] gets: its own when a key gives it, else those of the key
  /// the name spells.
  static List<String> _piecesOf(String name) =>
      _isNamed(name) ? [name] : fsnames.pathOf(name);

  /// Whether the folder [name] is plain: its segment is no key's.
  static bool _isPlainFolder(String name) =>
      !_isLeftAlone(name) && fsnames.segmentOf([name]) == null;
}
