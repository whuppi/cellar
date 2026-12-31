import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:meta/meta.dart';

/// Test hook: while it is set, every ask of [LoopShare] is given a turn, however
/// fast the machine works, and this is called for each. Null outside tests.
@visibleForTesting
void Function()? debugEveryAskTurns;

/// Lets the event loop take a turn when the last one taken here is older than
/// the share. The clock runs on while the isolate waits, so a loop that begins
/// after a pause of its own takes one turn it did not need, and no more than one
/// in each share.
///
/// A loop over a large body asks between two pieces of its work:
///
/// ```dart
/// if (LoopShare.due() case final turn?) await turn;
/// ```
///
/// The share is time and not a number of bytes, so it is right on a slow phone
/// and in a slow browser alike. All loops of an isolate have one share, since
/// they run in one event loop: a cipher's loop that feeds a checksum's loop
/// takes no longer than either alone.
///
/// An await of something that is already there is no turn: it goes on before
/// the event loop takes its next event.
abstract final class LoopShare {
  /// How long the loops of an isolate may work between two turns. With one
  /// piece of work on top of it, it stays well under the 8.3 ms of a frame at
  /// 120 a second.
  static const Duration share = Duration(microseconds: 500);

  static Duration _lastTurn = systemClock.monotonic();

  /// A turn to await, or null while the share is not used up.
  static Future<void>? due() {
    if (debugEveryAskTurns case final asked?) {
      asked();
      return _turn();
    }
    return systemClock.monotonic() - _lastTurn < share ? null : _turn();
  }

  /// [due], for the piece at [index] of many small ones, such as the names of a
  /// folder: it asks at every 256th. An ask reads the clock, about 30 ns in a
  /// compiled program, which is as much as the work on one name in some loops.
  static Future<void>? dueAt(int index) => index % 256 == 255 ? due() : null;

  static Future<void> _turn() async {
    await eventLoopTurn();
    _lastTurn = systemClock.monotonic();
  }
}
