/// Work over the bytes of a large body, in slices: between two of them the
/// event loop takes a turn when one is due. A body of one slice takes none.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/foundation/chunk_buffer/chunk_buffer.dart';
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

/// Copies [count] bytes of [bytes], from [start] on, into [to] at [at], and adds
/// them to [crc] as they are copied: the sum is of the bytes of the copy, also
/// when the caller changes [bytes] during a turn.
Future<void> fillInTurns(
  Uint8List to,
  int at,
  List<int> bytes,
  int start,
  int count, [
  Crc32? crc,
]) async {
  for (var done = 0; ; done += _slice) {
    final take = min(_slice, count - done);
    fillChunkBuffer(to, at + done, bytes, start + done, take);
    // Nothing runs between the copy and its sum, so [bytes] still hold what was
    // copied. In WebAssembly a list of the browser's is three times slower to
    // read byte by byte than one of Dart's.
    crc?.add(
      bytes is Uint8List
          ? Uint8List.sublistView(bytes, start + done, start + done + take)
          : Uint8List.sublistView(to, at + done, at + done + take),
    );
    if (done + take == count) return;
    if (LoopShare.due() case final turn?) await turn;
  }
}

/// A copy of [bytes] from [start] to [end], made by [fillInTurns]. It is written
/// [into] a list of that length, or into a new one of the maker of [bytes].
Future<Uint8List> copyInTurns(
  List<int> bytes,
  int start,
  int end,
  Crc32? crc, {
  Uint8List? into,
}) async {
  final copy = into ?? listLike(bytes, end - start);
  await fillInTurns(copy, 0, bytes, start, end - start, crc);
  return copy;
}

/// The bytes of [pieces], one after the other. One piece alone is answered as
/// it is; several are copied.
Future<Uint8List> joinInTurns(List<Uint8List> pieces) async {
  if (pieces.isEmpty) return Uint8List(0);
  if (pieces.length == 1) return pieces.single;
  final joined = listLike(
    pieces.first,
    pieces.fold(0, (length, piece) => length + piece.length),
  );
  var filled = 0;
  for (final piece in pieces) {
    await fillInTurns(joined, filled, piece, 0, piece.length);
    filled += piece.length;
    if (LoopShare.due() case final turn?) await turn;
  }
  return joined;
}

/// A new list, [length] bytes long, of the maker of [bytes].
Uint8List listLike(List<int> bytes, int length) =>
    bytes is Uint8List && isPlatformMade(bytes)
    ? newChunkBuffer(length)
    : Uint8List(length);
