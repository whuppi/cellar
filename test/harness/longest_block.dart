import 'dart:async';

import 'package:cellar/src/foundation/event_loop/event_loop.dart';

/// Runs [work] while a chain of event loop turns keeps time, and answers the
/// longest time between two turns: the longest time in which this isolate could
/// not have started a frame.
///
/// The first gap begins just before [work] is called and the last ends one turn
/// after it has completed, so what it does before its first wait and after its
/// last one counts too.
Future<Duration> longestBlock(Future<void> Function() work) async {
  var over = false;
  var longest = Duration.zero;
  final clock = Stopwatch()..start();
  Future<void> keepTime() async {
    var last = clock.elapsed;
    while (!over) {
      await eventLoopTurn();
      final now = clock.elapsed;
      if (now - last > longest) longest = now - last;
      last = now;
    }
  }

  final kept = keepTime();
  try {
    await work();
  } finally {
    over = true;
    await kept;
  }
  return longest;
}

/// The longest [longestBlock] among [times] calls of [work], one after another.
/// [before] runs before each of them and is not measured.
Future<Duration> longestBlockOf(
  Future<void> Function() work, {
  int times = 1,
  Future<void> Function()? before,
}) async {
  var longest = Duration.zero;
  for (var i = 0; i < times; i++) {
    await before?.call();
    final block = await longestBlock(work);
    if (block > longest) longest = block;
  }
  return longest;
}

/// The smallest, the middle and the largest [longestBlock] of several runs of one
/// work.
///
/// A garbage collection or a busy machine only makes a gap longer, and the work
/// is the same on every run. So the smallest is the work's own block, and the
/// other two show the spread.
typedef BlockSpread = ({Duration min, Duration median, Duration max});

/// Measures [work] [runs] times. [before] runs before each of them and is not
/// measured.
Future<BlockSpread> blockSpread(
  Future<void> Function() work, {
  required int runs,
  Future<void> Function()? before,
}) async {
  final blocks = <Duration>[];
  for (var i = 0; i < runs; i++) {
    blocks.add(await longestBlockOf(work, before: before));
  }
  blocks.sort();
  return (min: blocks.first, median: blocks[runs ~/ 2], max: blocks.last);
}
