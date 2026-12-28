/// The elapsed-time reading of the Dart VM.
library;

final Stopwatch _elapsed = Stopwatch()..start();

/// The time elapsed since the first call. It never goes back. On Android and
/// Linux it stands still while the device sleeps; on macOS and Windows it goes
/// on.
Duration monotonicNow() => _elapsed.elapsed;
