import 'dart:js_interop';
import 'dart:typed_data';

/// Whether the browser made [bytes], and not Dart.
///
/// Compiled to JavaScript every list is the browser's. Compiled to WebAssembly
/// there are two kinds, and the maker decides what a copy costs. Chrome 159 on
/// an M4 Pro, for 16 MiB:
///
/// | to, from | the time |
/// |---|---|
/// | two lists of one maker | 0.3 ms |
/// | Dart's, the browser's | 38 ms |
/// | the browser's, Dart's, by `toJS` | 40 ms |
/// | the browser's, Dart's, by `setRange` alone | 370 ms |
///
/// So a copy is made by the maker of what it copies, unless the browser reads
/// it next. The copy that `toJS` makes of a list of Dart's has a buffer of its
/// own, one byte long for a view of one byte. A list of one byte is told to be
/// Dart's, which costs nothing.
bool isPlatformMade(Uint8List bytes) {
  if (!const bool.fromEnvironment('dart.tool.dart2wasm')) return true;
  if (bytes.isEmpty) return false;
  final seen = Uint8List.sublistView(bytes, 0, 1).toJS.toDart;
  return seen.buffer.lengthInBytes > 1;
}

/// A new buffer for one chunk, [length] bytes long, that the browser made:
/// WebCrypto and IndexedDB read it with no copy.
Uint8List newChunkBuffer(int length) => JSUint8Array.withLength(length).toDart;

/// Copies [count] bytes of [bytes], from [start] on, into [buffer] at [at], in
/// the quickest way there is between the makers of the two (see
/// [isPlatformMade]).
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
  buffer.setRange(
    at,
    at + count,
    isPlatformMade(buffer) ? part.toJS.toDart : part,
  );
}
