import 'dart:typed_data';

import 'package:cellar/src/foundation/crc32.dart';

/// Whether this program was compiled before it runs. The VM's own compiler works
/// on the thread of the program it runs, so there a loop is held up by the
/// compile of itself, which no released application has.
const bool isCompiledAhead =
    bool.fromEnvironment('dart.vm.product') ||
    bool.fromEnvironment('dart.library.js_interop');

/// The largest piece of work that cellar does between two asks for a turn: one
/// slice of a file, 256 KiB, summed.
const int _largestPiece = 256 * 1024;

/// How fast this machine is at this moment: the time of [_largestPiece], and the
/// least difference the clock can show, which a browser makes coarse.
({Duration piece, Duration clockStep}) machinePace() {
  final clock = Stopwatch()..start();
  var step = const Duration(days: 1);
  for (var i = 0; i < 20; i++) {
    final from = clock.elapsed;
    var now = from;
    while (now == from) {
      now = clock.elapsed;
    }
    if (now - from < step) step = now - from;
  }
  // Repeated for longer than a coarse clock can miss, and the least of five, as
  // a busy machine only makes work longer.
  final enough = step * 10 > const Duration(milliseconds: 4)
      ? step * 10
      : const Duration(milliseconds: 4);
  final bytes = Uint8List(_largestPiece)..fillRange(0, _largestPiece, 7);
  var piece = const Duration(days: 1);
  for (var run = 0; run < 5; run++) {
    final from = clock.elapsed;
    var times = 0;
    var now = from;
    while (now - from < enough) {
      Crc32.of(bytes);
      times++;
      now = clock.elapsed;
    }
    final each = (now - from) ~/ times;
    if (each < piece) piece = each;
  }
  return (piece: piece, clockStep: step);
}
