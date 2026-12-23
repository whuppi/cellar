// Conditional re-export — the one import point for a turn of the event loop.
// Native posts a message to a RawReceivePort; the web posts one through a
// MessageChannel.

export 'event_loop_web.dart' if (dart.library.io) 'event_loop_io.dart';
