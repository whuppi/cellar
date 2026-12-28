// Conditional re-export — the one import point for the buffer a chunk is
// gathered in. The web's is a list that the browser made; native's is a plain
// Uint8List.

export 'chunk_buffer_web.dart' if (dart.library.io) 'chunk_buffer_io.dart';
