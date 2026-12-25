import 'dart:async';

import 'package:cellar/src/foundation/callbacks.dart';
import 'package:test/test.dart';

/// The two kinds of callback: a telling one is never failed by its own throw, an
/// asking one answers the safe value when its call fails or runs past its bound.
void runCallbacksBattery() {
  group('a telling callback', () {
    test('a throw goes to the zone once, and the caller carries on', () async {
      final heard = <Object>[];
      var carriedOn = false;
      await runZonedGuarded(() async {
        tell(() => throw StateError('x'));
        carriedOn = true;
      }, (error, stack) => heard.add(error));
      expect(carriedOn, isTrue);
      expect(heard.single, isA<StateError>());
    });

    test('a call that does not throw reaches the zone with nothing', () async {
      final heard = <Object>[];
      var ran = false;
      await runZonedGuarded(
        () async => tell(() => ran = true),
        (error, stack) => heard.add(error),
      );
      expect(ran, isTrue);
      expect(heard, isEmpty);
    });
  });

  group('an asking callback', () {
    test(
      'a call that completes answers its value and reports nothing',
      () async {
        final reported = <Object>[];
        final answer = await ask<int>(
          () => 4,
          bound: const Duration(milliseconds: 20),
          safe: 7,
          report: reported.add,
        );
        expect(answer, 4);
        expect(reported, isEmpty);
      },
    );

    test('a call that never completes answers the safe value after its bound, '
        'and reports a TimeoutException', () async {
      final reported = <Object>[];
      final answer = await ask<int>(
        () => Completer<int>().future,
        bound: const Duration(milliseconds: 20),
        safe: 7,
        report: reported.add,
      );
      expect(answer, 7);
      expect(reported.single, isA<TimeoutException>());
    });

    test(
      'a call that throws answers the safe value and reports the error',
      () async {
        final reported = <Object>[];
        final answer = await ask<int>(
          () => throw StateError('boom'),
          bound: const Duration(milliseconds: 20),
          safe: 7,
          report: reported.add,
        );
        expect(answer, 7);
        expect(reported.single, isA<StateError>());
      },
    );
  });
}
