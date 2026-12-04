import 'dart:async';

import 'package:cellar/src/core/key_queue.dart';
import 'package:test/test.dart';

/// The per-key serial queue the filesystem, chunk and encrypted layers use to
/// serialise the commits of one key.
void runKeyQueueBattery() {
  group('KeyQueue', () {
    const bound = Duration(seconds: 5);
    late KeyQueue queue;

    setUp(() => queue = KeyQueue());

    test('bodies of one key run one at a time, in the order asked', () async {
      final log = <String>[];
      final gateA = Completer<void>();
      final gateB = Completer<void>();
      final first = queue.run('k', () async {
        log.add('a start');
        await gateA.future;
        log.add('a end');
      });
      final second = queue.run('k', () async {
        log.add('b start');
        await gateB.future;
        log.add('b end');
      });
      final third = queue.run('k', () async => log.add('c'));
      await Future<void>.delayed(Duration.zero);
      expect(log, ['a start']);
      gateB.complete();
      await Future<void>.delayed(Duration.zero);
      expect(log, ['a start'], reason: 'b waits for a, whoever is ready');
      gateA.complete();
      await Future.wait([first, second, third]).timeout(bound);
      expect(log, ['a start', 'a end', 'b start', 'b end', 'c']);
      expect(queue.isIdle, isTrue);
    });

    test('keys do not wait for each other', () async {
      final gate = Completer<void>();
      final held = queue.run('a', () => gate.future);
      final other = await queue.run('b', () async => 'ran').timeout(bound);
      expect(other, 'ran');
      expect(queue.isIdle, isFalse);
      gate.complete();
      await held.timeout(bound);
      expect(queue.isIdle, isTrue);
    });

    test('a body returns its value to its own caller', () async {
      expect(await queue.run('k', () async => 7), 7);
      expect(await queue.runAll(['k', 'j'], () async => 8), 8);
    });

    test(
      'a body that throws releases its key; its error stays with it',
      () async {
        final failing = queue.run<void>('k', () async => throw StateError('x'));
        final after = queue.run('k', () async => 'after');
        await expectLater(failing, throwsStateError);
        expect(await after.timeout(bound), 'after');
        expect(queue.isIdle, isTrue);
      },
    );

    test(
      'a body that throws before its first await releases its keys',
      () async {
        final failing = queue.runAll<void>([
          'a',
          'b',
        ], () => throw StateError('x'));
        await expectLater(failing, throwsStateError);
        expect(await queue.run('a', () async => 1).timeout(bound), 1);
        expect(await queue.run('b', () async => 2).timeout(bound), 2);
        expect(queue.isIdle, isTrue);
      },
    );

    test('runAll holds every key, and a duplicate counts once', () async {
      final gate = Completer<void>();
      final holder = queue.runAll(['b', 'a', 'b'], () => gate.future);
      var ran = false;
      final waiter = queue.run('a', () async => ran = true);
      await Future<void>.delayed(Duration.zero);
      expect(ran, isFalse);
      gate.complete();
      await Future.wait([holder, waiter]).timeout(bound);
      expect(ran, isTrue);
      expect(queue.isIdle, isTrue);
    });

    test('runAll over overlapping sets in opposite orders finishes', () async {
      final done = <int>[];
      final calls = <Future<void>>[
        for (var i = 0; i < 40; i++)
          queue.runAll(i.isEven ? ['a', 'b', 'c'] : ['c', 'b', 'a'], () async {
            await Future<void>.delayed(Duration.zero);
            done.add(i);
          }),
        for (var i = 40; i < 60; i++)
          queue.runAll(
            i.isEven ? ['a', 'c'] : ['c', 'b'],
            () async => done.add(i),
          ),
      ];
      await Future.wait(calls).timeout(bound);
      expect(done.length, 60);
      expect(queue.isIdle, isTrue);
    });

    test(
      'a key with nothing running and nothing waiting holds no entry',
      () async {
        expect(queue.isIdle, isTrue);
        final gate = Completer<void>();
        final one = queue.run('k', () => gate.future);
        final two = queue.run('k', () async {});
        expect(queue.isIdle, isFalse);
        gate.complete();
        await Future.wait([one, two]).timeout(bound);
        expect(queue.isIdle, isTrue);
      },
    );
  });
}
