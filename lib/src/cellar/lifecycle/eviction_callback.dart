/// Callback for eviction failures. [key] is the victim that could not be
/// deleted, or null when the bucket pass itself failed (e.g. the
/// listing errored). Without an observer, a permanently failing delete
/// retries forever with zero visibility.
typedef EvictionErrorCallback = void Function(
  String bucket,
  String? key,
  Object error,
);
