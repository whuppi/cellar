/// The proof of the instrument that `longestBlock` is: it sees work that holds
/// the isolate, whatever awaits that work has, and it does not see a wait.
library;

import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../harness/longest_block.dart';
import '../harness/real_time.dart';
import '../harness/timeouts.dart';

const Duration _long = Duration(milliseconds: 20);

/// Holds the isolate for [time].
void _spin(Duration time) {
  final clock = Stopwatch()..start();
  while (clock.elapsed < time) {}
}

/// Proves [longestBlock] on work whose block is known.
void runLongestBlockBattery() {
  group('longestBlock', () {
    test('sees work that holds the isolate, before and after a wait', () async {
      expect(
        await longestBlock(() async => _spin(_long)),
        greaterThanOrEqualTo(_long),
      );
      expect(
        await longestBlock(() async {
          await eventLoopTurn();
          _spin(_long);
        }),
        greaterThanOrEqualTo(_long),
      );
    }, timeout: t(10));

    test('sees awaits of what is already there as one block', () async {
      final block = await longestBlock(() async {
        for (var i = 0; i < 20; i++) {
          _spin(_long ~/ 20);
          await Future<void>.value();
        }
      });
      expect(block, greaterThanOrEqualTo(_long));
    }, timeout: t(10));

    test('sees the same work with a turn after each piece as short', () async {
      final blocks = await blockSpread(() async {
        for (var i = 0; i < 20; i++) {
          _spin(_long ~/ 20);
          await eventLoopTurn();
        }
      }, runs: 9);
      expect(blocks.min, greaterThanOrEqualTo(_long ~/ 20));
      expect(blocks.min, lessThan(_long ~/ 2));
    }, timeout: t(10));

    test('does not see a wait', () async {
      final blocks = await blockSpread(
        () => givenTime(_long, stays: 'the isolate free'),
        runs: 9,
      );
      expect(blocks.min, lessThan(_long ~/ 2));
    }, timeout: t(10));

    test('ends with the error of the work', () async {
      await expectLater(
        longestBlock(() async => throw StateError('the work failed')),
        throwsStateError,
      );
    }, timeout: t(10));
  });
}
