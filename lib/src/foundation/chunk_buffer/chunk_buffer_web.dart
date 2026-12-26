import 'dart:js_interop';
import 'dart:typed_data';

/// A new buffer for one chunk, [length] bytes long, that the browser made.
///
/// Compiled to WebAssembly, the SDK copies a list Dart made byte by byte each
/// time WebCrypto reads it, so with a buffer of Dart's own, bytes that came
/// from the browser were sealed and opened at about 330 MB/s, and with this one
/// at about 2,000. Bytes in a list Dart made stay at about 560 MB/s either way,
/// since that one copy is the limit.
Uint8List newChunkBuffer(int length) => JSUint8Array.withLength(length).toDart;

/// Copies [count] bytes of [bytes], from [start] on, into [buffer] at [at].
///
/// `toJS` comes before `setRange`: it answers a list the browser made as it is,
/// and copies any other several times faster than `setRange` alone does.
void fillChunkBuffer(
  Uint8List buffer,
  int at,
  List<int> bytes,
  int start,
  int count,
) {
  final part = bytes is Uint8List
      ? Uint8List.sublistView(bytes, start, start + count)
      : (Uint8List(count)..setRange(0, count, bytes, start));
  buffer.setRange(at, at + count, part.toJS.toDart);
}
