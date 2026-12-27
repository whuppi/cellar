import 'dart:typed_data';

/// [length] bytes, each the low eight bits of what [byteAt] answers for its
/// index. They are written in place: a list of numbers copied into bytes takes
/// several times the memory of the bytes.
Uint8List bytesBy(int length, int Function(int index) byteAt) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = byteAt(i);
  }
  return out;
}
