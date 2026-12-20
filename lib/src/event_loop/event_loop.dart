// Conditional re-export — the one import point for a turn of the event loop.
// Native posts a message to a RawReceivePort; the web posts one through a
// MessageChannel; the stub is the default target and throws.

export 'event_loop_stub.dart'
    if (dart.library.io) 'event_loop_native.dart'
    if (dart.library.js_interop) 'event_loop_web.dart';
