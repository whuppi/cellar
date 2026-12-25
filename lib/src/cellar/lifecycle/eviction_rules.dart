import 'package:cellar/src/cellar/lifecycle/lifecycle.dart';

/// What one pass enforces: a stored-bytes limit with the reason its victims
/// carry, the size a pass that finds the bucket over the limit evicts down to
/// (the limit when [target] is null), and an age limit.
class EvictionRules {
  /// The rules of one pass. [target] is where a pass over the byte limit stops.
  EvictionRules(this.byteLimit, this.maxAge, this.byteReason, {int? target})
    : target = target ?? byteLimit;

  /// The most bytes the bucket may hold, or null.
  final int? byteLimit;

  /// The bytes a pass over the limit goes down to.
  final int? target;

  /// The oldest an object may get, or null.
  final Duration? maxAge;

  /// The reason told for an object that goes for its bytes.
  final EvictionReason byteReason;
}
