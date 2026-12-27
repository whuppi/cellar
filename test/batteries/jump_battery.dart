/// The jump battery: the device's clock set four years ahead, then four years
/// behind, across opens, closes, every pass and the leftover sweep.
///
/// With a `trustedNow` nothing a right clock keeps is deleted by the jump.
/// Without one the README's stated limit holds: one reading of the device's
/// clock is never believed, and a clock set back deletes nothing
/// extra. Runs on every stack and in both runners.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/timeouts.dart';

Uint8List _bytes(int n) => bytesBy(n, (_) => 7);

const Duration _maxAge = Duration(days: 7);

const Lifecycle _lifecycle = Lifecycle(
  maxAge: _maxAge,
  runInterval: Duration(days: 1),
);

final DateTime _now = DateTime.utc(2026, 12, 16, 12);

/// The four-year jump, in days.
const Duration _jump = Duration(days: 365 * 4);

/// A device clock a test moves: its wall time is set, and its monotonic
/// reading only moves when [elapse] is called.
final class _DeviceClock implements Clock {
  _DeviceClock(this.wall);

  DateTime wall;
  Duration _monotonic = Duration.zero;

  void elapse(Duration by) => _monotonic += by;

  @override
  DateTime now() => wall;

  @override
  Duration monotonic() => _monotonic;
}

/// One open of the bucket at the clock's wall time: loads the record and lets
/// the open pass it starts end.
Future<LifecycleRunner> _open(
  StorageScope scope,
  _DeviceClock clock, {
  Future<DateTime?> Function()? trustedNow,
}) async {
  final runner = LifecycleRunner(
    clock: clock,
    now: () => clock.wall,
    trustedNow: trustedNow,
  );
  runner.register('b', scope, _lifecycle);
  await runner.loadStates();
  await runner.passesIdle;
  return runner;
}

Future<void> _sweep(StorageBackend backend, DateTime? deletionNow) async {
  await backend.capabilities.leftovers?.sweep(deletionNow: deletionNow);
}

void runJumpBattery(
  String label,
  StorageBackend Function() create, {
  Future<void> Function()? closeInner,
}) {
  group('clock jump over $label', () {
    test('with a trustedNow, a jump of four years ahead or behind deletes nothing a right clock keeps', () async {
      final backend = create();
      final scope = StorageScope(backend);
      final clock = _DeviceClock(_now);
      Future<DateTime?> source() async => _now;
      addTearDown(() async {
        await backend.dispose();
        await closeInner?.call();
      });

      // Right clock: a pass hears the source, then two objects are written
      // with the stamps a right clock and a trusted source give.
      var runner = await _open(scope, clock, trustedNow: source);
      await scope.write('fresh', _bytes(10));
      await scope.write(
        'recent',
        _bytes(10),
        WriteOptions(agedFrom: _now.subtract(const Duration(days: 3))),
      );
      await runner.dispose();

      for (final wall in [_now.add(_jump), _now.subtract(_jump)]) {
        clock.wall = wall;
        runner = await _open(scope, clock, trustedNow: source);
        await runner.evaluate('b');
        await _sweep(backend, _now);
        await runner.dispose();

        runner = await _open(scope, clock, trustedNow: source);
        await runner.evaluate('b');
        await _sweep(backend, _now);
        await runner.dispose();

        expect(
          await scope.exists('fresh'),
          isTrue,
          reason: 'a right clock keeps fresh; the device clock is at $wall',
        );
        expect(
          await scope.exists('recent'),
          isTrue,
          reason: 'a right clock keeps recent; the device clock is at $wall',
        );
      }
    }, timeout: t(30));

    test(
      'without a trustedNow, a clock four years behind deletes nothing extra',
      () async {
        final backend = create();
        final scope = StorageScope(backend);
        final clock = _DeviceClock(_now);
        addTearDown(() async {
          await backend.dispose();
          await closeInner?.call();
        });

        var runner = await _open(scope, clock);
        await scope.write('fresh', _bytes(10));
        await scope.write(
          'recent',
          _bytes(10),
          WriteOptions(agedFrom: _now.subtract(const Duration(days: 3))),
        );
        await runner.dispose();

        clock.wall = _now.subtract(_jump);
        for (var look = 0; look < 2; look++) {
          runner = await _open(scope, clock);
          await runner.evaluate('b');
          await _sweep(backend, clock.wall);
          await runner.dispose();
          expect(
            await scope.exists('fresh'),
            isTrue,
            reason: 'a clock set back deletes nothing extra, look $look',
          );
          expect(
            await scope.exists('recent'),
            isTrue,
            reason: 'a clock set back deletes nothing extra, look $look',
          );
        }
      },
      timeout: t(30),
    );

    test('without a trustedNow, the first look at a clock four years ahead is never believed', () async {
      final backend = create();
      final scope = StorageScope(backend);
      final clock = _DeviceClock(_now);
      addTearDown(() async {
        await backend.dispose();
        await closeInner?.call();
      });

      var runner = await _open(scope, clock);
      await scope.write('fresh', _bytes(10));
      await scope.write(
        'recent',
        _bytes(10),
        WriteOptions(agedFrom: _now.subtract(const Duration(days: 3))),
      );
      await runner.dispose();

      clock.wall = _now.add(_jump);
      // First look: open, sweep, close.
      runner = await _open(scope, clock);
      await _sweep(backend, clock.wall);
      await runner.dispose();
      expect(
        await scope.exists('fresh'),
        isTrue,
        reason: 'one reading of the device clock is never believed',
      );
      expect(
        await scope.exists('recent'),
        isTrue,
        reason: 'one reading of the device clock is never believed',
      );

      // Open again at the same ahead clock: this is the clock that is wrong
      // at two looks, which the README's stated limit says is believed; what
      // this second look and the sweep delete is that limit.
      runner = await _open(scope, clock);
      await runner.evaluate('b');
      await _sweep(backend, clock.wall);
      await runner.dispose();
    }, timeout: t(30));
  });
}
