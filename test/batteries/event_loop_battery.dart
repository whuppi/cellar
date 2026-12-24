import 'dart:async';

import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../harness/no_timers.dart';
import '../harness/timeouts.dart';

/// The event loop seam: a turn of the event loop is a message, never a timer,
/// and completes only after every microtask queued before it has ended.
void runEventLoopBattery() {
  group('eventLoopTurn', () {
    test('100 awaited turns make no timer', () async {
      await withoutTimers(() async {
        for (var i = 0; i < 100; i++) {
          await eventLoopTurn();
        }
      });
    }, timeout: t(10));

    test('a turn comes after a chain of 1,000 microtasks has ended', () async {
      var hops = 0;
      void hop() {
        if (++hops < 1000) scheduleMicrotask(hop);
      }

      scheduleMicrotask(hop);
      await eventLoopTurn();
      expect(hops, 1000);
    }, timeout: t(10));

    test(
      'an async* source yields its next chunk only when the consumer asks',
      () async {
        var resumed = false;
        Stream<List<int>> source() async* {
          yield [1];
          resumed = true;
          yield [2];
        }

        final release = Completer<void>();
        final gotFirst = Completer<void>();
        final done = Completer<void>();
        final got = <int>[];
        unawaited(() async {
          await for (final chunk in source()) {
            got.addAll(chunk);
            if (!gotFirst.isCompleted) gotFirst.complete();
            await release.future;
          }
          done.complete();
        }());
        await gotFirst.future;
        await eventLoopTurn();
        expect(
          resumed,
          isFalse,
          reason: 'the generator waits while the consumer body awaits',
        );
        release.complete();
        await done.future;
        expect(resumed, isTrue);
        expect(got, [1, 2]);
      },
      timeout: t(10),
    );
  });
}
