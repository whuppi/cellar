// Conditional re-export — the one import point for the reading behind
// Clock.monotonic. Native reads a Stopwatch; the web reads performance.now().

export 'monotonic_web.dart' if (dart.library.io) 'monotonic_io.dart';
