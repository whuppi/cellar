import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/object_pairs.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';

/// The modification time of a body that is about to be committed: a sidecar
/// tells two generations apart by it.
final class BodyTimes {
  /// Made once by the commit that uses it.
  BodyTimes({required this._context, required this._pairs});
  final StoreContext _context;
  final ObjectPairs _pairs;

  /// How far the temp body's time is moved to leave the time of the body it
  /// replaces, shortest first: a microsecond disk keeps the first step, a disk
  /// of whole seconds the third.
  static const List<Duration> _tieSteps = [
    Duration(microseconds: 1),
    Duration(milliseconds: 1),
    Duration(seconds: 1),
    Duration(seconds: 2),
  ];

  /// Gives a moved body back its own time when the move fails after its time
  /// step: the source's sidecar describes the body by the time it had, so a
  /// changed time would turn the source's etag weak. A source already renamed
  /// away is left alone: the destination holds the body.
  Future<void> restoreMoved(
    MayChange change,
    String bodyPath,
    FileFacts? movedFacts,
  ) async {
    if (movedFacts == null) return;
    final now = await _context.os.statFile(bodyPath);
    if (now == null) return;
    if (now.modified.microsecondsSinceEpoch ==
        movedFacts.modified.microsecondsSinceEpoch) {
      return;
    }
    await change.os.setModified(bodyPath, movedFacts.modified);
  }

  /// The facts of the body at [bodyPath], a temp or a moved file, moved to a
  /// time the replaced body [replaced] does not have when the two tie by size
  /// and time. The sidecar of a commit names both generations, and a tie would
  /// let a read name the old bytes with the new rev. A filesystem that keeps no
  /// distinct time fails the commit, before the sidecar is committed.
  Future<FileFacts> offTie(
    MayChange change,
    String bodyPath,
    FileFacts facts,
    FileFacts? replaced,
  ) async {
    if (replaced == null || !_pairs.sameBody(facts, replaced)) return facts;
    for (final step in _tieSteps) {
      await change.os.setModified(bodyPath, facts.modified.add(step));
      final moved = await _context.os.statFile(bodyPath);
      if (moved == null) {
        throw FileSystemException('Write temp is gone', bodyPath);
      }
      if (!_pairs.sameBody(moved, replaced)) return moved;
    }
    throw FileSystemException(
      'The filesystem cannot record distinct modification times',
      bodyPath,
    );
  }
}
