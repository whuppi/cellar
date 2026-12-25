/// Callback for eviction failures. [key] is the object that could not be
/// deleted or given an age stamp, or whose `Lifecycle.canEvict` call failed. It
/// is null when the failure is of no one object: the bucket pass itself failed
/// (for example, the listing errored), the bucket's saved record could not be
/// read or saved, a sweep of leftovers failed, or `Cellar.trustedNow` threw. A
/// pass tries to delete an object once: one that fails is skipped for the rest
/// of that pass. The next pass tries it again, unless this one stopped at eight
/// failures in a row: then it goes on after them (see `Lifecycle.maxBytes`). A
/// throw from this callback goes to the zone's uncaught-error handler, once.
typedef EvictionErrorCallback = void Function(
  String bucket,
  String? key,
  Object error,
);
