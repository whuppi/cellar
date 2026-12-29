import 'package:cellar/src/foundation/event_loop/loop_share.dart';

/// How often [work] asks for a turn of the event loop. Every ask is given one,
/// so the count is the same on every machine and in every compiler.
Future<int> asksOf(Future<void> Function() work) async {
  final before = debugEveryAskTurns;
  var asks = 0;
  debugEveryAskTurns = () => asks++;
  try {
    await work();
  } finally {
    debugEveryAskTurns = before;
  }
  return asks;
}
