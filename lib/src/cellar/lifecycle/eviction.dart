import 'package:cellar/src/cellar/lifecycle/lifecycle.dart';
import 'package:cellar/src/contract/list_page.dart';

/// One object a lifecycle pass is about to evict, as `Lifecycle.canEvict` is
/// asked about it, or has evicted, as `Lifecycle.onEvicted` hears of it.
///
/// A later minor version may add a field. The constructor is public so an
/// application can test its own callback.
final class Eviction {
  /// The eviction of [entry] from [bucket] for [reason].
  const Eviction({
    required this.bucket,
    required this.entry,
    required this.reason,
  });

  /// The bucket the object is in.
  final String bucket;

  /// The object. Its key is the key the caller wrote.
  final ObjectEntry entry;

  /// The rule that takes the object.
  final EvictionReason reason;
}
