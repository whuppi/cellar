import 'dart:typed_data';

/// Whether the platform made [bytes]: never, since every list here is Dart's.
bool isPlatformMade(Uint8List bytes) => false;

/// A new buffer for one chunk, [length] bytes long.
Uint8List newChunkBuffer(int length) => Uint8List(length);

/// Copies [count] bytes of [bytes], from [start] on, into [buffer] at [at].
void fillChunkBuffer(
  Uint8List buffer,
  int at,
  List<int> bytes,
  int start,
  int count,
) => buffer.setRange(at, at + count, bytes, start);
