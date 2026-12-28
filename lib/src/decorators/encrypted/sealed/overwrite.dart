import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/foundation/chunk_buffer/chunk_buffer.dart';

/// A list the browser made, on the web: compiled to WebAssembly, a copy from a
/// list of Dart's own into one of the browser's goes byte by byte, ten times
/// slower than `fillRange`, and the browser's ciphers answer lists of its own.
final Uint8List _zeros = newChunkBuffer(64 * 1024);

/// Writes zeros over [bytes], which held a key or a plaintext.
///
/// A copy from a block of zeros is a move of memory, where `fillRange` is a
/// loop over the bytes, many times slower.
void overwrite(Uint8List bytes) {
  for (var at = 0; at < bytes.length; at += _zeros.length) {
    bytes.setRange(at, min(at + _zeros.length, bytes.length), _zeros);
  }
}
