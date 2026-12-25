/// Callback for eviction failures. [key] is the victim that could not be
/// deleted, or null when the bucket pass itself failed (e.g. the
/// listing errored). A failed delete is retried once per pass. A throw from
/// this callback goes to the zone's uncaught-error handler, once.
typedef EvictionErrorCallback = void Function(
  String bucket,
  String? key,
  Object error,
);
