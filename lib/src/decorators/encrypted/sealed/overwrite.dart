import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/foundation/chunk_buffer/chunk_buffer.dart';
import 'package:cellar/src/foundation/event_loop/loop_share.dart';

const int _block = 64 * 1024;

/// A block of zeros of each maker: a copy between two lists of one maker is a
/// move of memory.
final Uint8List _zeros = Uint8List(_block);
final Uint8List _platformZeros = newChunkBuffer(_block);

/// Writes zeros over [bytes], which held a key or a plaintext.
///
/// A copy from a block of zeros is a move of memory, where `fillRange` is a
/// loop over the bytes, many times slower.
void overwrite(Uint8List bytes) {
  final zeros = isPlatformMade(bytes) ? _platformZeros : _zeros;
  for (var at = 0; at < bytes.length; at += _block) {
    bytes.setRange(at, min(at + _block, bytes.length), zeros);
  }
}

/// Writes zeros over all of [lists], the plaintext of a large body, and lets the
/// event loop turn when a turn is due.
Future<void> overwriteInTurns(Iterable<Uint8List> lists) async {
  for (final bytes in lists) {
    for (var at = 0; at < bytes.length; at += _block) {
      overwrite(
        Uint8List.sublistView(bytes, at, min(at + _block, bytes.length)),
      );
      if (LoopShare.due() case final turn?) await turn;
    }
  }
}
