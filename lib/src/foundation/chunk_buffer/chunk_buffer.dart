// Conditional re-export — the one import point for a list of bytes the platform
// made, and the one home of what a copy between two makers costs. On the web the
// maker is the browser; native has one maker, and a plain Uint8List.

export 'chunk_buffer_web.dart' if (dart.library.io) 'chunk_buffer_io.dart';
