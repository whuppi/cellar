/// `trustedNow` and `deletionNow`: the time a deletion may believe (the
/// trusted-time rules), pure and run on every platform.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/fake_time.dart';
import '../harness/in_memory_backend.dart';
import '../harness/timeouts.dart';

Uint8List _bytes(int n) => bytesBy(n, (_) => 7);

/// A device clock a test moves: its wall time is set, and its monotonic
/// reading moves only when [elapse] says time went by.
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

/// One run of the application over [store]: a runner that loads the record,
/// runs its open pass, and is disposed. Returns the keys it evicted.
Future<List<String>> _run(
  InMemoryBackend store,
  _DeviceClock clock, {
  required Lifecycle lifecycle,
  Future<DateTime?> Function()? trustedNow,
  List<(String, String?, Object)>? errors,
}) async {
  final evicted = <String>[];
  final runner = LifecycleRunner(
    clock: clock,
    now: () => clock.wall,
    trustedNow: trustedNow,
    onEvicted: (eviction) => evicted.add(eviction.entry.key),
    onLifecycleError: (failure) =>
        errors?.add((failure.bucket, failure.key, failure.error)),
  );
  runner.register('b', StorageScope(store), lifecycle);
  await runner.loadStates();
  await runner.passesIdle;
  await runner.dispose();
  return evicted;
}

Future<void> _put(
  StorageScope scope,
  InMemoryBackend store,
  String key,
  DateTime at, {
  int size = 10,
}) async {
  await scope.write(key, _bytes(size));
  store.setLastModified(key, at);
  // A stamped object, as a write with a trusted answer records it: its age
  // counts from at, whatever its store date says.
  store.setAgedFrom(key, at);
}

void runTrustedNowBattery() {
  const maxAge = Duration(days: 7);
  final lifecycle = Lifecycle(
    maxAge: maxAge,
    runInterval: const Duration(days: 1),
  );

  group('trustedNow: the trusted-time rules', () {
    test('law 1: the source answers today and the device clock is at 2030: nothing younger than maxAge is deleted by age in any run or pass', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final today = DateTime.utc(2026, 12, 16, 12);
      final clock = _DeviceClock(DateTime.utc(2030, 12, 16));
      Future<DateTime?> source() async => today;
      await _put(
        scope,
        store,
        'fresh',
        today.subtract(const Duration(days: 1)),
      );
      await _put(scope, store, 'old', today.subtract(const Duration(days: 30)));

      await _run(store, clock, lifecycle: lifecycle, trustedNow: source);
      for (var i = 0; i < 3; i++) {
        await _run(store, clock, lifecycle: lifecycle, trustedNow: source);
      }

      expect(
        await store.exists('fresh'),
        isTrue,
        reason: 'the source is at today; the object is one day old',
      );
      expect(
        await store.exists('old'),
        isFalse,
        reason: 'the source is at today; the object is thirty days old',
      );
    }, timeout: t(10));

    test('law 2: the source answers today and the device clock is years behind: an object old by the source is deleted', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final today = DateTime.utc(2026, 12, 16);
      final clock = _DeviceClock(DateTime.utc(2020, 1, 1));
      await _put(scope, store, 'old', today.subtract(const Duration(days: 30)));
      await _put(
        scope,
        store,
        'fresh',
        today.subtract(const Duration(days: 1)),
      );

      await _run(
        store,
        clock,
        lifecycle: lifecycle,
        trustedNow: () async => today,
      );

      expect(
        await store.exists('old'),
        isFalse,
        reason: 'the device clock is not a brake on the trusted time',
      );
      expect(await store.exists('fresh'), isTrue);
    }, timeout: t(10));

    test('law 3: the source answers null with no earlier answer: nothing is deleted by age until a saved witnessed time allows it', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final today = DateTime.utc(2026, 12, 16);
      final clock = _DeviceClock(today);

      await _put(scope, store, 'old', today.subtract(const Duration(days: 30)));
      await _run(
        store,
        clock,
        lifecycle: lifecycle,
        trustedNow: () async => null,
      );
      expect(
        await store.exists('old'),
        isTrue,
        reason: 'no witnessed time is saved: nothing is deleted by age',
      );

      // A run whose source answers today saves the witnessed time.
      await _run(
        store,
        clock,
        lifecycle: lifecycle,
        trustedNow: () async => today,
      );
      expect(await store.exists('old'), isFalse);

      // A later run with the source null ages against the saved witness.
      await _put(scope, store, 'past', today.subtract(const Duration(days: 8)));
      await _put(
        scope,
        store,
        'young',
        today.subtract(const Duration(days: 6)),
      );
      await _run(
        store,
        clock,
        lifecycle: lifecycle,
        trustedNow: () async => null,
      );
      expect(
        await store.exists('past'),
        isFalse,
        reason: 'older than seven days before the witnessed time',
      );
      expect(await store.exists('young'), isTrue);
    }, timeout: t(10));

    test('law 4: the source answered once and then fails: monotonic time since that answer ages an object that became old in the same run', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final t0 = DateTime.utc(2026, 12, 16, 12);
      final clock = _DeviceClock(t0);
      var calls = 0;
      Future<DateTime?> source() async {
        calls++;
        if (calls == 1) return t0;
        throw StateError('the source is down');
      }

      await _put(
        scope,
        store,
        'becomesOld',
        t0.subtract(const Duration(days: 7)).add(const Duration(hours: 1)),
      );
      final errors = <(String, String?, Object)>[];
      final evicted = <String>[];
      final runner = LifecycleRunner(
        clock: clock,
        now: () => clock.wall,
        trustedNow: source,
        onEvicted: (eviction) => evicted.add(eviction.entry.key),
        onLifecycleError: (failure) =>
            errors.add((failure.bucket, failure.key, failure.error)),
      );
      runner.register('b', scope, lifecycle);
      addTearDown(runner.dispose);

      await runner.evaluate('b');
      expect(
        evicted,
        isEmpty,
        reason: 'at t0 the object is not yet seven days old',
      );

      clock.elapse(const Duration(days: 1));
      await runner.evaluate('b');
      expect(evicted, [
        'becomesOld',
      ], reason: 'an earlier answer plus the monotonic day makes it old');
      expect(errors, hasLength(1));
      expect(errors.single.$2, isNull);
      expect(errors.single.$3, isA<StateError>());
    }, timeout: t(10));

    test('law 5: after a trusted answer, ten runs with the source down and the device clock at 2030 delete nothing the witnessed time keeps', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final today = DateTime.utc(2026, 12, 16);
      final clock = _DeviceClock(today);
      await _put(scope, store, 'kept', today.subtract(const Duration(days: 3)));
      await _run(
        store,
        clock,
        lifecycle: lifecycle,
        trustedNow: () async => today,
      );
      expect(await store.exists('kept'), isTrue);

      clock.wall = DateTime.utc(2030, 12, 16);
      Future<DateTime?> down() async => null;
      for (var run = 0; run < 10; run++) {
        await _run(store, clock, lifecycle: lifecycle, trustedNow: down);
      }
      expect(
        await store.exists('kept'),
        isTrue,
        reason: 'the saved witnessed time is believed; the device clock is not',
      );
    }, timeout: t(10));

    test('law 6: the source throws: onLifecycleError hears it once for the pass with a null key, the pass completes, and maxBytes still evicts', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final clock = _DeviceClock(DateTime.utc(2026, 12, 16));
      final errors = <(String, String?, Object)>[];
      final evicted = <String>[];
      final runner = LifecycleRunner(
        clock: clock,
        now: () => clock.wall,
        trustedNow: () async => throw StateError('the source is down'),
        onEvicted: (eviction) => evicted.add(eviction.entry.key),
        onLifecycleError: (failure) =>
            errors.add((failure.bucket, failure.key, failure.error)),
      );
      addTearDown(runner.dispose);
      runner.register(
        'b',
        scope,
        const Lifecycle(
          maxBytes: 25,
          maxAge: maxAge,
          runInterval: Duration(days: 1),
        ),
      );
      for (var i = 0; i < 3; i++) {
        await _put(scope, store, 'k$i', clock.wall.add(Duration(seconds: i)));
      }

      await runner.evaluate('b');
      expect(errors, hasLength(1));
      expect(errors.single.$1, 'b');
      expect(errors.single.$2, isNull);
      expect(errors.single.$3, isA<StateError>());
      expect(evicted, [
        'k0',
      ], reason: 'the size limit still evicts although the source failed');

      await runner.evaluate('b');
      expect(errors, hasLength(2));
      expect(errors.last.$2, isNull);
    }, timeout: t(10));

    test('law 7: a source that never answers: the pass goes on without it and dispose returns within its bound', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final today = DateTime.utc(2026, 12, 16);
      await _put(scope, store, 'kept', today);
      await runFakeTime((time) async {
        final clock = time.clock(today);
        final asked = Completer<void>();
        final pending = Completer<DateTime?>();
        final runner = LifecycleRunner(
          clock: clock,
          now: clock.now,
          trustedNow: () {
            if (!asked.isCompleted) asked.complete();
            return pending.future;
          },
          stopBound: const Duration(seconds: 1),
        );
        runner.register('b', scope, lifecycle);

        final pass = runner.evaluate('b');
        await asked.future;
        expect(asked.isCompleted, isTrue);

        final startedAt = time.elapsed;
        await runner.dispose();
        expect(
          time.elapsed - startedAt,
          lessThan(const Duration(seconds: 1)),
          reason: 'dispose does not wait for an answer that has not come',
        );
        await pass;
        expect(await store.exists('kept'), isTrue);
      });
    }, timeout: t(10));

    test('a source that never answers does not hold a pass: maxBytes still evicts and nothing ages', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final today = DateTime.utc(2026, 12, 16);
      final clock = _DeviceClock(today);
      final pending = Completer<DateTime?>();
      final errors = <(String, String?, Object)>[];
      final evicted = <String>[];
      final runner = LifecycleRunner(
        clock: clock,
        now: () => clock.wall,
        trustedNow: () => pending.future,
        onEvicted: (eviction) => evicted.add(eviction.entry.key),
        onLifecycleError: (failure) =>
            errors.add((failure.bucket, failure.key, failure.error)),
      );
      addTearDown(runner.dispose);
      runner.register(
        'b',
        scope,
        Lifecycle(
          maxBytes: 25,
          maxAge: maxAge,
          runInterval: const Duration(days: 1),
          canEvict: (eviction) => eviction.entry.key != 'old',
        ),
      );
      await _put(scope, store, 'old', today.subtract(const Duration(days: 30)));
      await _put(
        scope,
        store,
        'newer',
        today.subtract(const Duration(hours: 2)),
      );
      await _put(
        scope,
        store,
        'newest',
        today.subtract(const Duration(hours: 1)),
      );

      await runner.evaluate('b');

      expect(evicted, [
        'newer',
      ], reason: 'maxBytes evicts although the source never answered');
      expect(
        await store.exists('old'),
        isTrue,
        reason: 'nothing ages while the source has not answered',
      );
      expect(await store.exists('newest'), isTrue);
      expect(errors, isEmpty, reason: 'a pending source is not an error');
    }, timeout: t(10));

    test('law 8: a source added over an unwitnessed saved time does not believe that time', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final today = DateTime.utc(2026, 12, 16);
      final clock = _DeviceClock(today);
      await _put(scope, store, 'old', today.subtract(const Duration(days: 30)));

      // The age rule's run saves an ordinary stamp at today and deletes
      // nothing.
      await _run(store, clock, lifecycle: lifecycle);
      expect(await store.exists('old'), isTrue);

      // The source is added and answers null: the unwitnessed stamp is not
      // believed, and nothing is deleted by age.
      await _run(
        store,
        clock,
        lifecycle: lifecycle,
        trustedNow: () async => null,
      );
      expect(
        await store.exists('old'),
        isTrue,
        reason: 'an unwitnessed saved time is not believed with a source',
      );

      // The first answer ages the object against itself: the stamp is believed
      // as written, whatever run wrote it.
      await _run(
        store,
        clock,
        lifecycle: lifecycle,
        trustedNow: () async => today,
      );
      expect(await store.exists('old'), isFalse);
    }, timeout: t(10));

    test('law 11: a pass with no answer of its own gives no stamp: an object '
        'written while the source is silent is not deleted when it answers '
        'again', () async {
      final store = InMemoryBackend();
      final t0 = DateTime.utc(2026, 12, 1);
      final clock = _DeviceClock(t0);
      // A run that hears t0 and saves it.
      await _run(
        store,
        clock,
        lifecycle: lifecycle,
        trustedNow: () async => t0,
      );

      // Twenty days later the source is silent, and an object is written.
      clock.wall = t0.add(const Duration(days: 20));
      final offline = LifecycleRunner(
        clock: clock,
        now: () => clock.wall,
        trustedNow: () async => null,
      );
      final scope = StorageScope(store);
      offline.register('b', scope, lifecycle);
      await offline.loadStates();
      await scope.write('fresh', _bytes(10));
      await offline.passesIdle;
      await offline.evaluate('b');
      await offline.dispose();
      expect(
        store.agedFromOf('fresh'),
        isNull,
        reason: 'the only time the pass had is an answer of twenty days ago',
      );

      // An hour later the source answers.
      final later = t0.add(const Duration(days: 20, hours: 1));
      clock.wall = later;
      await _run(
        store,
        clock,
        lifecycle: lifecycle,
        trustedNow: () async => later,
      );
      expect(
        await store.exists('fresh'),
        isTrue,
        reason: 'it was written an hour ago',
      );
      expect(store.agedFromOf('fresh'), later);
    }, timeout: t(10));

    test('law 12: a pass with no answer of its own leaves a stamp later than '
        'the saved time as it is', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final t0 = DateTime.utc(2026, 12, 1);
      final clock = _DeviceClock(t0);
      await _run(
        store,
        clock,
        lifecycle: lifecycle,
        trustedNow: () async => t0,
      );
      // Written two hours after the answer, in the run that heard it.
      final written = t0.add(const Duration(hours: 2));
      await _put(scope, store, 'later', written);

      await _run(
        store,
        clock,
        lifecycle: lifecycle,
        trustedNow: () async => null,
      );
      expect(store.agedFromOf('later'), written);

      // A pass that hears an answer still resets a stamp later than it.
      await _run(
        store,
        clock,
        lifecycle: lifecycle,
        trustedNow: () async => t0.add(const Duration(hours: 1)),
      );
      expect(store.agedFromOf('later'), t0.add(const Duration(hours: 1)));
    }, timeout: t(10));

    test('law 9: a source removed leaves the age rule\'s thirty-short-runs rule running from the witnessed time', () async {
      final base = DateTime.utc(2026, 1, 1);
      final store = InMemoryBackend();
      final clock = _DeviceClock(base);
      final scope = StorageScope(store);
      final sevenDays = Lifecycle(
        maxAge: maxAge,
        runInterval: const Duration(days: 30),
      );
      // A probe twenty days old by the device but only ten days older than
      // the source's answer: the source keeps it on its run and on the first
      // run after it is removed; the age rule from the witness lets it go one
      // run later, and no sooner.
      final witness = base.subtract(const Duration(days: 30));
      await _put(
        scope,
        store,
        'probe',
        base.subtract(const Duration(days: 20)),
      );
      clock.wall = base;
      await _run(
        store,
        clock,
        lifecycle: sevenDays,
        trustedNow: () async => witness,
      );
      expect(
        await store.exists('probe'),
        isTrue,
        reason: 'the source answered thirty days before today',
      );
      for (var day = 0; day < 30; day++) {
        final date = base.add(Duration(days: day));
        clock.wall = date;
        await _put(scope, store, 'o$day', date);
        await _run(store, clock, lifecycle: sevenDays);
        for (var d = 0; d <= day; d++) {
          final gone = d < day - 8;
          expect(
            await store.exists('o$d'),
            !gone,
            reason: 'run on day $day, object o$d',
          );
        }
        if (day == 0) {
          expect(
            await store.exists('probe'),
            isTrue,
            reason: 'the first run without the source ages against the witness',
          );
        }
        if (day == 1) {
          expect(
            await store.exists('probe'),
            isFalse,
            reason: 'the second run ages against the first run\'s stamp',
          );
        }
      }
    }, timeout: t(10));

    test('law 10: with a source, the dates of written objects, the etags, the timer interval and size eviction order are the same as without it', () async {
      Future<
        ({
          Map<String, ({DateTime modified, String? etag, int size})> infos,
          List<String> evicted,
          Duration? interval,
        })
      >
      scenario(Future<DateTime?> Function()? trustedNow) async {
        final store = InMemoryBackend();
        final scope = StorageScope(store);
        final clock = _DeviceClock(DateTime.utc(2026, 12, 16));
        final evicted = <String>[];
        final runner = LifecycleRunner(
          clock: clock,
          now: () => clock.wall,
          trustedNow: trustedNow,
          onEvicted: (eviction) => evicted.add(eviction.entry.key),
        );
        const pattern = Lifecycle(
          maxBytes: 25,
          runInterval: Duration(hours: 1),
        );
        runner.register('b', scope, pattern);
        final dates = [
          ('k0', DateTime.utc(2026, 12, 1)),
          ('k1', DateTime.utc(2026, 11, 1)),
          ('k2', DateTime.utc(2026, 10, 1)),
        ];
        for (final (key, date) in dates) {
          await scope.write(key, _bytes(10));
          store.setLastModified(key, date);
        }
        final infos = <String, ({DateTime modified, String? etag, int size})>{
          for (final (key, _) in dates)
            key: (
              modified: (await scope.head(key))!.lastModified.toUtc(),
              etag: (await scope.head(key))!.etag,
              size: (await scope.head(key))!.size,
            ),
        };
        await runner.evaluate('b');
        final interval = runner.currentInterval;
        await runner.dispose();
        return (infos: infos, evicted: evicted, interval: interval);
      }

      final plain = await scenario(null);
      final trusted = await scenario(() async => DateTime.utc(2020, 1, 1));

      expect(trusted.infos, plain.infos);
      expect(trusted.interval, plain.interval);
      expect(trusted.evicted, plain.evicted);
      expect(plain.evicted, ['k2']);
    }, timeout: t(10));
  });
}
