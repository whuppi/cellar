/// Something the lifecycle of a bucket could not do, as
/// `Cellar(onLifecycleError:)` hears it.
///
/// A pass tries to delete an object once: one that fails is skipped for the rest
/// of that pass. The next pass tries it again, unless this one stopped at eight
/// failures in a row: then it goes on after them (see `Lifecycle.maxBytes`).
///
/// A later minor version may add a field. The constructor is public so an
/// application can test its own callback.
final class LifecycleFailure {
  /// The failure [error] in [bucket], of the object at [key] where it is about
  /// one.
  const LifecycleFailure({
    required this.bucket,
    required this.error,
    required this.stackTrace,
    this.key,
  });

  /// The bucket whose lifecycle met the failure.
  final String bucket;

  /// The object that could not be deleted or given an age stamp, or whose
  /// `Lifecycle.canEvict` call failed. Null when the failure is of no one
  /// object: the pass itself failed (for example, the listing did), the bucket's
  /// saved record could not be read or saved, a sweep of leftovers failed, or
  /// the `trustedNow` function threw.
  final String? key;

  /// What was thrown.
  final Object error;

  /// Where [error] was thrown.
  final StackTrace stackTrace;

  @override
  String toString() =>
      'LifecycleFailure(${key == null ? bucket : '$bucket/$key'}): $error';
}
