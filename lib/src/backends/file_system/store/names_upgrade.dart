import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/format/file_system_format.dart'
    show fileSystemFormatVersion, readFileSystemFormatMark;
import 'package:cellar/src/backends/file_system/format/file_system_names_rung.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/foundation/callbacks.dart';

/// Brings the file names an earlier build gave to the names of this one.
final class NamesUpgrade {
  /// Made once by the backend, after the parts it works with.
  NamesUpgrade({
    required this._context,
    required this._gate,
    required this._paths,
  });
  final StoreContext _context;
  final CommitGate _gate;
  final StorePaths _paths;

  /// Whether the names rung ran during the current opening, so the open sweep
  /// does not run it again over a volume that refused it.
  bool ranThisOpen = false;

  /// How long the names rung waits for a lock: as long as it takes. A dead
  /// holder frees its locks, and a live one is doing this same work.
  static const Duration lockWait = Duration(days: 3650);

  /// The names part of rung 2. The walk runs first, with no lock, and a store
  /// with nothing plain is left as it is. Otherwise the rung takes every stripe
  /// and the volume lock, in index order, reads the mark again, walks again,
  /// renames, flushes the folders it changed and writes the mark. Answers
  /// whether it wrote the mark.
  ///
  /// With [marked] it runs on a store that has its mark: an older build does
  /// not know the mark, so one that was used again after the upgrade leaves its
  /// new objects under plain names. The open sweep finds them and asks for
  /// this.
  ///
  /// Answers whether the names are all at their canonical spelling after the
  /// rung, so the mark may be written. A failed walk throws, and fails the
  /// opening. A failure taking the locks (a read-only volume, no room for the
  /// lock file) ends the rung before it starts: the walk still makes the set.
  Future<bool> renameAll({bool marked = false}) async {
    ranThisOpen = true;
    final rung = FileSystemNamesRung(
      os: _context.os,
      folder: _context.baseDir,
      durability: _context.durability,
      onNotice: _context.onNotice,
    );
    // The rung reads the disk as it is, never through the set: an opening that
    // failed after the set was made runs this again, and asks for each rename
    // once more.
    _context.kept.keep(const {});
    if (await rung.countPlain() == 0) return false;
    var renamed = false;
    var inRung = false;
    var kept = const <String, String>{};
    try {
      await _gate.changing(
        [for (var i = 0; i <= CommitGate.stripeCount; i++) i],
        (change) async {
          inRung = true;
          final mark = await readFileSystemFormatMark(
            _context.os,
            _paths.reservedFolder,
          );
          if (!marked && mark.version >= fileSystemFormatVersion) return;
          renamed = await rung.renameAll(change) > 0;
          kept = await rung.keptNames();
        },
        wait: lockWait,
      );
    } on FileSystemException catch (error, stack) {
      if (inRung) Error.throwWithStackTrace(error, stack);
      kept = await rung.keptNames();
    }
    _context.kept.keep(kept);
    if (kept.isNotEmpty) {
      tell(
        () => _context.onNotice?.call(
          StorageNotice(
            'cellar: ${kept.length} names stay under the names an earlier build gave '
            'them; they are read and deleted under those names, and a later open '
            'renames them. First error: ${rung.firstError}',
          ),
        ),
      );
    }
    return renamed && kept.isEmpty && !rung.vanished && rung.firstError == null;
  }
}
