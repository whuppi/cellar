import 'package:cellar/src/backends/file_system/store/failure_mapping.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_flush.dart';
import 'package:cellar/src/contract/capabilities/durable_point.dart';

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

  @override
  Future<void> reach({required DurablePoint? source}) => _failures.write(
    '',
    () => _flusher.orderBefore(
      then: source is FileDurablePoint ? source._context.baseDir : null,
    ),
  );
}
