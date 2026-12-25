import 'package:cellar/src/backends/file_system/store/failure_mapping.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_flush.dart';
import 'package:cellar/src/contract/capabilities/durable_point.dart';
import 'package:cellar/src/contract/durability.dart';

/// The durable point of a bucket on the file system.
final class FileDurablePoint implements DurablePoint {
  /// Made once by the backend, after the parts it works with.
  FileDurablePoint({
    required this._context,
    required this._failures,
    required this._flusher,
  });
  final StoreContext _context;
  final FailureMapping _failures;
  final StoreFlush _flusher;

  /// At `strict` every commit is on the media already. At `relaxed` a commit
  /// flushed its files and folders: where that keeps the order with [source],
  /// nothing is left to do, and elsewhere one full flush of the bucket's device
  /// carries all of them.
  @override
  Future<void> reach({required DurablePoint? source}) async {
    if (_context.durability == Durability.strict) return;
    final base = _context.baseDir;
    final then = source is FileDurablePoint ? source._context.baseDir : null;
    if (await _context.os.keepsOrder(base, then: then)) return;
    await _failures.write('', () => _flusher.foldersInFull({base}));
  }
}
