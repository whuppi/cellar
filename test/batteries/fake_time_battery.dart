import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

import '../harness/fake_time.dart';

Stream<int> _generated() async* {
  yield 1;
  yield 2;
}

/// The driver's laws: streams complete on every compiler, and a root-queue
/// continuation runs before a timer due at the same fake moment.
void runFakeTimeBattery() {
  group('fake time driver', () {
    test('await for over Stream.fromIterable completes', () async {
      var done = false;
      await runFakeTime((time) async {
        await for (final _ in Stream<int>.fromIterable([1, 2])) {}
        done = true;
      });
      expect(done, isTrue);
    });

    test('await for over async* completes', () async {
      var done = false;
      await runFakeTime((time) async {
        await for (final _ in _generated()) {}
        done = true;
      });
      expect(done, isTrue);
    });

    test('a root-queue continuation runs before a timer due at the same fake '
        'moment', () async {
      final log = <String>[];
      await runFakeTime((time) async {
        Timer(const Duration(milliseconds: 10), () => log.add('timer'));
        Zone.root.scheduleMicrotask(() => log.add('root'));
        await time.elapse(const Duration(milliseconds: 10));
        expect(log, ['root', 'timer']);
      });
    });

    test(
      'elapsing 30 days over a daily periodic timer fires 30 times, settling '
      'after each fire',
      () async {
        final log = <String>[];
        final watch = Stopwatch()..start();
        await runFakeTime((time) async {
          Timer.periodic(const Duration(days: 1), (_) {
            log.add('timer');
            Zone.root.scheduleMicrotask(() => log.add('root'));
          });
          await time.elapse(const Duration(days: 30));
        });
        watch.stop();
        expect(log.where((entry) => entry == 'timer').length, 30);
        expect(log, [
          for (var i = 0; i < 30; i++) ...['timer', 'root'],
        ]);
        expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      },
    );
  });
}

/// The canary for dart-lang/sdk#64167 on dart2js.
///
/// When this fails, the SDK has fixed #64167 and `runFakeTime`'s settle loop
/// can shrink back to `flushMicrotasks`.
void runFakeTimeCanary() {
  if (!fakeTimeIsDart2js) return;
  test('canary: plain flushMicrotasks still misses an await for done '
      'continuation on dart2js (dart-lang/sdk#64167); when this fails, shrink '
      'runFakeTime settle back to flushMicrotasks', () {
    fakeAsync((async) {
      var done = false;
      unawaited(() async {
        await for (final _ in Stream<int>.fromIterable([1, 2])) {}
        done = true;
      }());
      async.flushMicrotasks();
      expect(
        done,
        isFalse,
        reason:
            'dart-lang/sdk#64167 is fixed: the runFakeTime settle loop '
            'can shrink back to flushMicrotasks',
      );
    });
  });
}
