import 'package:cellar/src/contract/storage_backend.dart';
import 'package:meta/meta.dart';

/// Puts what a backend has committed out of reach of a power cut, for a caller
/// that is about to remove the only other copy.
///
/// The commits of one store on one device keep their order by themselves. Two
/// stores on two devices do not: after a power cut the removal of the source
/// may be there and the copy not.
///
/// Only cellar's own stores have a point (see [durablePointOf]). A store of an
/// application must make its writes durable itself.
@internal
abstract interface class DurablePoint {
  /// Completes when every change this backend had committed before the call
  /// survives any power cut that the next change of the store of [source]
  /// survives. [source] is null for a store that has no point.
  Future<void> reach({required DurablePoint? source});
}

final Expando<DurablePoint> _points = Expando('durable point');

/// Says that [point] is the durable point of [backend]. It is kept beside the
/// backend, not on it, so a public class shows no member for it.
@internal
void offerDurablePoint(StorageBackend backend, DurablePoint point) =>
    _points[backend] = point;

/// The durable point of [backend], or null when it has none.
@internal
DurablePoint? durablePointOf(StorageBackend backend) => _points[backend];
