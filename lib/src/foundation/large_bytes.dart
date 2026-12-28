/// Work over the bytes of a large body, in slices: between two of them the
/// event loop takes a turn when one is due. A body of one slice takes none.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/event_loop/loop_share.dart';

const int _slice = 64 * 1024;

/// Adds [bytes] to [crc].
///
/// Other code runs during a turn, so [bytes] must be a list that nobody else
/// changes: for a caller's own list use [copyInTurns].
Future<void> addInTurns(Crc32 crc, Uint8List bytes) async {
  for (var at = 0; ; at += _slice) {
    final end = min(at + _slice, bytes.length);
    crc.add(Uint8List.sublistView(bytes, at, end));
    if (end == bytes.length) return;
    if (LoopShare.due() case final turn?) await turn;
  }
}

/// A copy of [bytes] from [start] to [end], added to [crc] as it is made: the
/// sum is of the bytes of the copy, also when the caller changes [bytes]
/// during a turn.
Future<Uint8List> copyInTurns(
  List<int> bytes,
  int start,
  int end,
  Crc32? crc,
) async {
  final copy = Uint8List(end - start);
  for (var at = 0; ; at += _slice) {
    final to = min(at + _slice, copy.length);
    copy.setRange(at, to, bytes, start + at);
    crc?.add(Uint8List.sublistView(copy, at, to));
    if (to == copy.length) return copy;
    if (LoopShare.due() case final turn?) await turn;
  }
}

/// The bytes of [pieces], one after the other. One piece alone is answered as
/// it is; several are copied.
Future<Uint8List> joinInTurns(List<Uint8List> pieces) async {
  if (pieces.length == 1) return pieces.single;
  final joined = Uint8List(
    pieces.fold(0, (length, piece) => length + piece.length),
  );
  var filled = 0;
  for (final piece in pieces) {
    joined.setAll(filled, piece);
    filled += piece.length;
    if (LoopShare.due() case final turn?) await turn;
  }
  return joined;
}

final Uint8List _zeros = Uint8List(_slice);

/// Writes zeros over [bytes].
///
/// A copy from a block of zeros is a move of memory, where `fillRange` is a
/// loop over the bytes: over a hundred times slower in a compiled program.
void overwrite(Uint8List bytes) {
  for (var at = 0; at < bytes.length; at += _slice) {
    bytes.setRange(at, min(at + _slice, bytes.length), _zeros);
  }
}
