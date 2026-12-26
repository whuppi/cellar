/// `EvictionOrder.unreadFirst`: which objects a pass keeps, how the marks age,
/// and what counts as a read — pure, runs on every platform.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/cellar/lifecycle/eviction_candidates.dart'
    show EvictionCandidates;
import 'package:cellar/src/cellar/lifecycle/eviction_marks.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/foundation/key_hash.dart';
import 'package:test/test.dart';

import '../harness/capability_wrapper.dart';
import '../harness/in_memory_backend.dart';
import '../harness/step_log.dart';

const _bound = Duration(seconds: 10);

String _key(int i) => 'k${i.toString().padLeft(3, '0')}';

/// A store that counts the walks started on it.
final class _Counting extends CapabilityWrapper {
  _Counting({bool reports = true, this.beforeHead})
    : super(InMemoryBackend(), passesOn: reports);

  /// Runs before each head, with the key it asks about: a test replaces an
  /// object here, between the walk that listed it and the head that judges it.
  final Future<void> Function(String key)? beforeHead;

  @override
  Future<ObjectInfo?> head(String key) async {
    await beforeHead?.call(key);
    return super.head(key);
  }

  InMemoryBackend get memory => inner as InMemoryBackend;

  int walks = 0;

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    walks++;
    return super.walk(prefix, withInfo: withInfo);
  }
}

/// A runner built directly over one bucket `b`, closed after the test.
final class _Rig {
  /// With [reports] false the store reports no stored bytes, so a bucket with
  /// `enforceOnWrite` starts no pass of its own.
  _Rig(
    Lifecycle lifecycle, {
    DateTime Function()? now,
    bool reports = true,
    Future<void> Function(String key)? beforeHead,
  }) : store = _Counting(reports: reports, beforeHead: beforeHead) {
    scope = StorageScope(store);
    runner = LifecycleRunner(
      now: now ?? DateTime.now,
      onEvicted: (eviction) => evicted.add(eviction.entry.key),
    );
    runner.register('b', scope, lifecycle);
    addTearDown(runner.dispose);
  }

  final _Counting store;
  late final StorageScope scope;
  late final LifecycleRunner runner;

  /// The keys evicted, in order.
  final List<String> evicted = [];

  /// Writes object [i] of [size] bytes; a larger [i] is written later.
  Future<void> put(int i, {int size = 10}) async {
    await scope.write(_key(i), Uint8List(size));
    store.memory.setLastModified(
      _key(i),
      DateTime.utc(2020).add(Duration(days: i)),
    );
  }

  Future<void> fill(int count, {int size = 10}) async {
    for (var i = 0; i < count; i++) {
      await put(i, size: size);
    }
  }

  void read(int i) => runner.noteRead('b', _key(i));

  Future<void> pass() =>
      runner.evaluate('b').boundedStep(_bound, 'the evaluation finishes');

  Future<List<String>> keys() async =>
      (await scope.listKeys('')).toList()..sort();
}

/// Two keys, `a…` and `b…`, whose hashes share the low ten bits.
(String, String) _collidingKeys() {
  final seen = <int, String>{};
  for (var i = 0; i < 100000; i++) {
    final key = 'x$i';
    final bit = keyHash(key) & 1023;
    final other = seen[bit];
    if (other != null) return (other, key);
    seen[bit] = key;
  }
  fail('no two keys shared a bit');
}

/// The laws of a clock that moves while a bucket is kept (plan A8, group 4):
/// objects age against the earlier of the clock and the time the last pass
/// saved, so a clock set forward is believed one pass late.
void _clockMoves() {
  group('Lifecycle pass: the clock moves', () {
    final t0 = DateTime.utc(2026, 12, 16);
    const maxAge = Duration(days: 1);
    const interval = Duration(days: 1);
    const hour = Duration(hours: 1);

    late InMemoryBackend memory;
    late StorageScope scope;
    late _DeviceClock clock;
    late LifecycleRunner runner;
    final evicted = <String>[];

    /// A runner over the bucket's store that reads [clock]. A new one reads
    /// the record the last one saved, as a reopened app does, and starts its
    /// monotonic reading at zero: a new process.
    Future<void> open() async {
      runner = LifecycleRunner(
        clock: clock,
        onEvicted: (eviction) => evicted.add(eviction.entry.key),
      );
      runner.register(
        'b',
        scope,
        const Lifecycle(maxAge: maxAge, runInterval: interval),
      );
      await runner.loadStates();
      await runner.passesIdle;
    }

    Future<void> putAt(String key, DateTime at) async {
      await scope.write(key, Uint8List(10));
      memory.setLastModified(key, at);
    }

    /// A pass that is not the interval timer's: a write's, a caller's.
    Future<void> pass() =>
        runner.evaluate('b').boundedStep(_bound, 'the pass finishes');

    /// The interval timer's pass: the monotonic reading has gone one measured
    /// interval on since the last pass, as the timer measures it.
    Future<void> timerPass() {
      clock.elapse(interval);
      return runner
          .evaluate('b', fromTimer: true)
          .boundedStep(_bound, 'the timer pass finishes');
    }

    setUp(() {
      memory = InMemoryBackend();
      scope = StorageScope(memory);
      clock = _DeviceClock(t0);
      evicted.clear();
    });
    tearDown(() => runner.dispose());

    test('a clock set a year forward while the app runs: passes that are not '
        'the timer\'s evict nothing by age, and the timer pass one measured '
        'interval later does', () async {
      await open();
      await pass();
      await putAt('c', t0.add(const Duration(hours: 6)));
      clock.wall = t0.add(const Duration(days: 365));
      await pass();
      await pass();
      expect(
        evicted,
        isEmpty,
        reason: 'a pass that is not the timer\'s moves no stamp',
      );
      await timerPass();
      expect(
        evicted,
        isEmpty,
        reason: 'the timer pass ages against the stamp before the jump',
      );
      clock.wall = clock.wall.add(hour);
      await timerPass();
      expect(evicted, ['c']);
    });

    test('a clock set forward while the app is closed: the reopened bucket '
        'evicts nothing by age on the open pass or a pass that is not the '
        'timer\'s, and the timer pass one interval later believes the reading '
        'the open saved', () async {
      await open();
      await pass();
      await putAt('c', t0.add(const Duration(hours: 6)));
      await runner.dispose();
      clock = _DeviceClock(t0.add(const Duration(days: 365)));
      await open();
      await pass();
      expect(
        evicted,
        isEmpty,
        reason: 'the reopened bucket aged against its saved stamp',
      );
      await timerPass();
      expect(evicted, [
        'c',
      ], reason: 'the second observation of this run believes the first one');
    });

    test('a clock set back evicts nothing early, and an object goes at the '
        'timer pass after the clock has carried it past its maxAge', () async {
      await open();
      await pass();
      await putAt('x', t0.subtract(const Duration(hours: 12)));
      clock.wall = t0.subtract(const Duration(days: 365));
      await pass();
      expect(
        evicted,
        isEmpty,
        reason: 'a clock set back evicts nothing by itself',
      );
      for (
        var at = clock.wall;
        at.isBefore(t0.add(const Duration(days: 2)));
        at = at.add(const Duration(hours: 6))
      ) {
        clock.wall = at;
        await pass();
      }
      expect(
        evicted,
        isEmpty,
        reason:
            'passes that are not the timer\'s move no stamp, so none evicts '
            'by age while the clock catches up',
      );
      await timerPass();
      expect(evicted, isEmpty, reason: 'the stamp still reads before t0');
      clock.wall = clock.wall.add(hour);
      await timerPass();
      expect(evicted, ['x']);
    });

    test('an object dated ahead of now is never evicted by age while it is '
        'ahead', () async {
      await open();
      await pass();
      await putAt('x', t0.add(const Duration(days: 1)));
      await pass();
      expect(evicted, isEmpty);
    });

    test('a device that sleeps between passes: an object that expires in the '
        'sleep goes on the second timer pass after waking, never before its maxAge', () async {
      await open();
      await pass();
      await putAt('c', t0.subtract(const Duration(hours: 20)));
      clock.wall = t0.add(const Duration(hours: 8));
      await timerPass();
      expect(
        evicted,
        isEmpty,
        reason:
            'the first timer pass after waking ages against the stamp from '
            'before the sleep',
      );
      clock.wall = clock.wall.add(hour);
      await timerPass();
      expect(evicted, ['c']);
    });

    test(
      'a bucket with no saved pass deletes nothing by age on its first pass, '
      'and the next run ages against the stamp that pass saved',
      () async {
        await putAt('old', t0.subtract(const Duration(days: 2)));
        await open();
        await pass();
        expect(evicted, isEmpty, reason: 'a single reading is never believed');

        await runner.dispose();
        await open();
        expect(evicted, ['old'], reason: 'the stamp of the earlier run');
      },
    );
  });
}

/// A device clock a test moves: its wall time is set by the test, and its
/// monotonic reading moves only when [elapse] says time went by.
final class _DeviceClock implements Clock {
  _DeviceClock(this.wall);

  DateTime wall;
  Duration _monotonic = Duration.zero;

  /// Moves the monotonic reading on by [by], as the time between two timer
  /// ticks does.
  void elapse(Duration by) => _monotonic += by;

  @override
  DateTime now() => wall;

  @override
  Duration monotonic() => _monotonic;
}

/// One run of the application: a runner on [store] that loads the record, lets
/// its open passes finish, and is disposed (the run ends). Returns the keys
/// the run evicted.
Future<List<String>> _run(
  InMemoryBackend store,
  _DeviceClock clock,
  Lifecycle lifecycle,
) async {
  final evicted = <String>[];
  final runner = LifecycleRunner(
    clock: clock,
    now: () => clock.now(),
    onEvicted: (eviction) => evicted.add(eviction.entry.key),
  );
  runner.register('b', StorageScope(store), lifecycle);
  await runner.loadStates();
  // Open passes are not awaited by open; the law waits for them to end.
  await runner.passesIdle;
  await runner.dispose();
  return evicted;
}

void _ageRule() {
  final base = DateTime.utc(2026, 1, 1);
  final sevenDays = Lifecycle(
    maxAge: const Duration(days: 7),
    runInterval: const Duration(days: 30),
  );

  group('maxAge: the claim and its observations', () {
    test('thirty short runs over simulated days expire an object past maxAge '
        'by the second run after it is old', () async {
      final store = InMemoryBackend();
      final clock = _DeviceClock(base);
      final scope = StorageScope(store);
      for (var day = 0; day < 30; day++) {
        clock.wall = base.add(Duration(days: day));
        await scope.write('o$day', Uint8List(10));
        store.setLastModified('o$day', clock.wall);
        await _run(store, clock, sevenDays);
        // After run [day], the objects written before the day before minus
        // seven days are gone, and no other.
        for (var d = 0; d <= day; d++) {
          final gone = d < day - 8;
          expect(
            await store.exists('o$d'),
            !gone,
            reason: 'run on day $day, object o$d',
          );
        }
      }
    });

    test(
      'a clock set forward for one open and put back deletes nothing',
      () async {
        final store = InMemoryBackend();
        final clock = _DeviceClock(base);
        final scope = StorageScope(store);
        await scope.write('o1', Uint8List(10));
        store.setLastModified('o1', base);
        await _run(store, clock, sevenDays);

        clock.wall = base.add(const Duration(days: 400));
        await _run(store, clock, sevenDays);
        clock.wall = base.add(const Duration(days: 1));
        await _run(store, clock, sevenDays);

        expect(await store.exists('o1'), isTrue);
      },
    );

    test('a clock left forward across two opens is believed', () async {
      final store = InMemoryBackend();
      final clock = _DeviceClock(base);
      final scope = StorageScope(store);
      await scope.write('o1', Uint8List(10));
      store.setLastModified('o1', base.add(const Duration(days: 5)));
      await _run(store, clock, sevenDays);

      clock.wall = base.add(const Duration(days: 400));
      await _run(store, clock, sevenDays);
      expect(await store.exists('o1'), isTrue, reason: 'one reading');

      await _run(store, clock, sevenDays);
      expect(await store.exists('o1'), isFalse, reason: 'two observations');
    });

    test(
      'a bucket with no stamp deletes nothing by age on its first pass',
      () async {
        final store = InMemoryBackend();
        final clock = _DeviceClock(base);
        final scope = StorageScope(store);
        await scope.write('o1', Uint8List(10));
        store.setLastModified('o1', base.subtract(const Duration(days: 30)));
        final evicted = <String>[];
        final runner = LifecycleRunner(
          clock: clock,
          now: () => clock.now(),
          onEvicted: (eviction) => evicted.add(eviction.entry.key),
        );
        runner.register('b', scope, sevenDays);
        await runner.loadStates();

        await runner.evaluate('b');
        await runner.dispose();

        expect(evicted, isEmpty);
        expect(await store.exists('o1'), isTrue);
      },
    );
  });
}

void runEvictionOrderBattery() {
  _ageRule();
  _clockMoves();
  _order();
  _turns();
  _rules();
  _reads();
  _sizes();
}

void _order() {
  group('unreadFirst: the order', () {
    test('the three oldest unread objects go, in order, past the read '
        'ones', () async {
      final rig = _Rig(
        const Lifecycle(
          maxBytes: 70,
          order: EvictionOrder.unreadFirst,
          runInterval: Duration(days: 30),
        ),
      );
      await rig.fill(10);
      for (var i = 0; i < 5; i++) {
        rig.read(i);
      }

      await rig.pass();

      expect(rig.evicted, [_key(5), _key(6), _key(7)]);
      expect(rig.store.walks, 1);
    });

    test('oldestFirst evicts the three oldest, read or not', () async {
      final rig = _Rig(
        const Lifecycle(maxBytes: 70, runInterval: Duration(days: 30)),
      );
      await rig.fill(10);
      for (var i = 0; i < 5; i++) {
        rig.read(i);
      }

      await rig.pass();

      expect(rig.evicted, [_key(0), _key(1), _key(2)]);
    });

    test('a collision keeps an unread object whose bit a read one set, and '
        'nothing else', () async {
      final (first, second) = _collidingKeys();
      final rig = _Rig(
        const Lifecycle(
          maxBytes: 20,
          order: EvictionOrder.unreadFirst,
          runInterval: Duration(days: 30),
        ),
      );
      for (final (i, key) in [first, second, 'plain1', 'plain2'].indexed) {
        await rig.scope.write(key, Uint8List(10));
        rig.store.memory.setLastModified(
          key,
          DateTime.utc(2020).add(Duration(days: i)),
        );
      }
      rig.runner.noteRead('b', first);

      await rig.pass();

      expect(rig.evicted, ['plain1', 'plain2']);
      expect(await rig.keys(), [first, second]..sort());
    });

    test('objects that share one modification time go in key order, the same '
        'on every run', () async {
      Future<List<String>> oneRun() async {
        final rig = _Rig(
          const Lifecycle(maxBytes: 70, runInterval: Duration(days: 30)),
        );
        // Written out of key order, so no insertion order can stand in for the
        // key: the heap keeps what it is given in the order it was given.
        for (final i in [5, 0, 9, 2, 7, 1, 8, 3, 6, 4]) {
          await rig.scope.write(_key(i), Uint8List(10));
          rig.store.memory.setLastModified(_key(i), DateTime.utc(2020));
        }
        await rig.pass();
        return rig.evicted;
      }

      final first = await oneRun();
      final second = await oneRun();

      expect(first, [_key(0), _key(1), _key(2)]);
      expect(second, first);
    });

    test('the candidates that share one time keep the lowest keys, whatever '
        'order they are offered in', () {
      final candidates = EvictionCandidates(3);
      for (final i in [5, 0, 9, 2, 7, 1, 8, 3, 6, 4]) {
        candidates.add(
          ObjectEntry(
            key: _key(i),
            storedBytes: 10,
            lastModified: DateTime.utc(2020),
          ),
        );
      }
      candidates.finish();

      expect(
        [for (var i = 0; i < 3; i++) candidates.takeOldest().key],
        [_key(0), _key(1), _key(2)],
      );
    });

    test('canEvict is asked about the version the delete names: the head read '
        'after the walk', () async {
      final seen = <ObjectEntry>[];
      final stamp = DateTime.utc(2020);
      var replaced = false;
      late _Rig rig;
      rig = _Rig(
        Lifecycle(
          maxBytes: 15,
          runInterval: const Duration(days: 30),
          canEvict: (eviction) async {
            seen.add(eviction.entry);
            return true;
          },
        ),
        beforeHead: (key) async {
          if (replaced || key != _key(0)) return;
          replaced = true;
          // Another size under the same time: the walk listed the old one.
          await rig.store.write(_key(0), Uint8List(20));
          rig.store.memory.setLastModified(_key(0), stamp);
        },
      );
      await rig.store.write(_key(0), Uint8List(10));
      rig.store.memory.setLastModified(_key(0), stamp);
      await rig.store.write(_key(1), Uint8List(10));
      rig.store.memory.setLastModified(
        _key(1),
        stamp.add(const Duration(days: 1)),
      );

      await rig.pass();

      expect(seen, isNotEmpty);
      expect(
        seen.first.storedBytes,
        20,
        reason: 'the entry canEvict judges is the version the delete names',
      );
    });
  });
}

void _turns() {
  group('unreadFirst: the marks turn', () {
    // Twenty objects of ten bytes against a limit of 100: each pass evicts
    // 100 bytes, which is one turnover.
    Future<_Rig> makeRig() async {
      final rig = _Rig(
        const Lifecycle(
          maxBytes: 100,
          order: EvictionOrder.unreadFirst,
          runInterval: Duration(days: 30),
        ),
      );
      await rig.fill(20);
      return rig;
    }

    test('a mark survives one turnover and is gone after the second', () async {
      final rig = await makeRig();
      rig.read(0);

      await rig.pass();
      expect(rig.evicted, [for (var i = 1; i <= 10; i++) _key(i)]);
      expect(await rig.scope.exists(_key(0)), isTrue);

      for (var i = 20; i < 30; i++) {
        await rig.put(i);
      }
      await rig.pass();
      // The turnover after the first pass moved the mark to `previous`: still
      // held. This pass evicts 100 bytes and turns again.
      expect(await rig.scope.exists(_key(0)), isTrue);

      for (var i = 30; i < 40; i++) {
        await rig.put(i);
      }
      await rig.pass();
      expect(
        await rig.scope.exists(_key(0)),
        isFalse,
        reason: 'two turnovers without a read',
      );
    });

    test('an object read again between turnovers stays', () async {
      final rig = await makeRig();
      rig.read(0);
      await rig.pass();
      rig.read(0);
      for (var i = 20; i < 30; i++) {
        await rig.put(i);
      }
      await rig.pass();
      for (var i = 30; i < 40; i++) {
        await rig.put(i);
      }
      await rig.pass();

      expect(await rig.scope.exists(_key(0)), isTrue);
    });

    test('a shrinkTo that evicts less than a turnover of the bucket leaves '
        'the marks as they are', () async {
      final rig = _Rig(
        const Lifecycle(
          maxBytes: 100,
          order: EvictionOrder.unreadFirst,
          runInterval: Duration(days: 30),
        ),
      );
      await rig.fill(10);
      rig.read(0);

      // 90 bytes evicted, against a turnover of 100: no turn, however small
      // the size asked for.
      expect(
        await rig.runner
            .shrinkTo('b', 10)
            .boundedStep(_bound, 'the shrink to the limit finishes'),
        10,
      );
      expect(rig.evicted, [for (var i = 1; i < 10; i++) _key(i)]);

      for (var i = 10; i < 20; i++) {
        await rig.put(i);
      }
      rig.evicted.clear();
      await rig.pass();
      expect(rig.evicted, [_key(10)], reason: 'k000 is still marked');
      expect(await rig.scope.exists(_key(0)), isTrue);
    });

    test('with enforceOnWrite the marks turn at nine tenths of maxBytes, '
        'the default target', () async {
      final rig = _Rig(
        const Lifecycle(
          maxBytes: 100,
          enforceOnWrite: true,
          order: EvictionOrder.unreadFirst,
          runInterval: Duration(days: 30),
        ),
        reports: false,
      );
      await rig.fill(19);
      rig.read(0);

      // 100 bytes evicted down to the target of 90: one turn, at 90 of them.
      await rig.pass();
      expect(rig.evicted, [for (var i = 1; i <= 10; i++) _key(i)]);

      // 90 more bytes (k011 to k019): 10 left from the last turn, so the
      // second turn comes at the eighth, and k000 loses its mark.
      for (var i = 19; i < 27; i++) {
        await rig.put(i);
      }
      await rig.put(27, size: 5);
      rig.evicted.clear();
      await rig.pass();
      expect(rig.evicted, [for (var i = 11; i <= 19; i++) _key(i)]);
      expect(await rig.scope.exists(_key(0)), isTrue);

      for (var i = 28; i < 30; i++) {
        await rig.put(i);
      }
      rig.evicted.clear();
      await rig.pass();
      expect(rig.evicted, [_key(0), _key(20)], reason: 'k000 is unmarked');
    });

    test('a bucket without maxBytes turns its marks when a shrinkTo has '
        'evicted what the bucket held when the pass began', () async {
      final rig = _Rig(
        const Lifecycle(
          order: EvictionOrder.unreadFirst,
          runInterval: Duration(days: 30),
        ),
      );
      await rig.fill(10);
      rig.read(0);

      // 90 of the 100 bytes the pass began with: no turn.
      expect(
        await rig.runner
            .shrinkTo('b', 10)
            .boundedStep(_bound, 'the shrink to the limit finishes'),
        10,
      );
      expect(rig.evicted, [for (var i = 1; i < 10; i++) _key(i)]);

      for (var i = 10; i < 19; i++) {
        await rig.put(i);
      }
      rig.evicted.clear();
      // The pass began with 100 bytes again, and has 90 evicted before it:
      // the turn comes at the first eviction, and k000 only moves to
      // `previous`.
      expect(
        await rig.runner
            .shrinkTo('b', 10)
            .boundedStep(_bound, 'the shrink to the limit finishes'),
        10,
      );
      expect(rig.evicted, [for (var i = 10; i < 19; i++) _key(i)]);
      expect(await rig.scope.exists(_key(0)), isTrue);

      // Another full turnover drops it.
      for (var i = 19; i < 28; i++) {
        await rig.put(i);
      }
      rig.evicted.clear();
      await rig.runner
          .shrinkTo('b', 10)
          .boundedStep(_bound, 'the shrink to the limit finishes');
      for (var i = 28; i < 37; i++) {
        await rig.put(i);
      }
      rig.evicted.clear();
      await rig.runner
          .shrinkTo('b', 10)
          .boundedStep(_bound, 'the shrink to the limit finishes');
      expect(rig.evicted.first, _key(0));
    });

    test('a bucket where everything is marked ends within three walks, '
        'evicting the oldest first, and holds no mark afterwards', () async {
      final rig = _Rig(
        const Lifecycle(
          maxBytes: 50,
          order: EvictionOrder.unreadFirst,
          runInterval: Duration(days: 30),
        ),
      );
      await rig.fill(10);
      for (var i = 0; i < 10; i++) {
        rig.read(i);
      }

      await rig.pass();

      expect(rig.evicted, [for (var i = 0; i < 5; i++) _key(i)]);
      // Two turns walk again, and the walk after the second ignores marks.
      expect(rig.store.walks, 3);

      // No object holds a mark: new objects push the bucket over its limit
      // again, and the oldest five go in one walk.
      for (var i = 10; i < 15; i++) {
        await rig.put(i);
      }
      rig.store.walks = 0;
      rig.evicted.clear();
      await rig.pass();
      expect(rig.evicted, [for (var i = 5; i < 10; i++) _key(i)]);
      expect(rig.store.walks, 1);
    });
  });
}

void _rules() {
  group('unreadFirst: the other rules', () {
    test('canEvict is not asked about a marked object', () async {
      final asked = <String>[];
      final rig = _Rig(
        Lifecycle(
          maxBytes: 70,
          order: EvictionOrder.unreadFirst,
          runInterval: const Duration(days: 30),
          canEvict: (eviction) {
            asked.add(eviction.entry.key);
            return true;
          },
        ),
      );
      await rig.fill(10);
      for (var i = 0; i < 5; i++) {
        rig.read(i);
      }

      await rig.pass();

      expect(
        asked.toSet().intersection({for (var i = 0; i < 5; i++) _key(i)}),
        isEmpty,
      );
      expect(asked, isNotEmpty);
    });

    test('maxAge evicts a marked object that is too old', () async {
      final now = DateTime.utc(2020, 1, 20);
      final rig = _Rig(
        const Lifecycle(
          maxBytes: 1000,
          maxAge: Duration(days: 12),
          order: EvictionOrder.unreadFirst,
          runInterval: Duration(days: 30),
        ),
        now: () => now,
      );
      await rig.fill(20);
      rig.read(0);
      rig.read(15);

      // The first run only saves the stamp: a bucket with no stamp ages nothing.
      await rig.pass();
      expect(rig.evicted, isEmpty);
      await rig.runner.dispose();

      // The next run ages against the stamp that run saved.
      final next = LifecycleRunner(
        now: () => now,
        onEvicted: (eviction) => rig.evicted.add(eviction.entry.key),
      );
      next.register(
        'b',
        rig.scope,
        const Lifecycle(
          maxBytes: 1000,
          maxAge: Duration(days: 12),
          order: EvictionOrder.unreadFirst,
          runInterval: Duration(days: 30),
        ),
      );
      await next.loadStates();
      await next.passesIdle;
      await next.dispose();

      // Objects 0 to 6 are older than twelve days at the fake now, marked or
      // not; the marked 15 is not old.
      expect(rig.evicted, [for (var i = 0; i < 7; i++) _key(i)]);
      expect(await rig.scope.exists(_key(15)), isTrue);
    });

    test('shrinkTo follows the marks', () async {
      final rig = _Rig(
        const Lifecycle(
          maxBytes: 1000,
          order: EvictionOrder.unreadFirst,
          runInterval: Duration(days: 30),
        ),
      );
      await rig.fill(10);
      for (var i = 0; i < 5; i++) {
        rig.read(i);
      }

      final left = await rig.runner
          .shrinkTo('b', 50)
          .boundedStep(_bound, 'the shrink to the limit finishes');

      expect(left, 50);
      expect(rig.evicted, [for (var i = 5; i < 10; i++) _key(i)]);
    });
  });
}

void _reads() {
  group('unreadFirst: what a read is', () {
    Future<Cellar> open() async {
      final memory = InMemoryBackend();
      final cellar = Cellar.withBackends(
        {'cache': memory},
        defaultBucket: 'cache',
        lifecycles: {
          'cache': const Lifecycle(
            maxBytes: 10,
            order: EvictionOrder.unreadFirst,
            runInterval: Duration(days: 30),
          ),
        },
      );
      await cellar.open();
      addTearDown(cellar.dispose);
      return cellar;
    }

    Future<void> fillFive(Cellar cellar) async {
      for (var i = 0; i < 5; i++) {
        await cellar.write('k$i', Uint8List(10));
      }
    }

    test('read, readStream and readRange mark; materialize marks even when it '
        'throws', () async {
      final cellar = await open();
      await fillFive(cellar);
      await cellar.read('k0');
      await cellar.readStream('k1').drain<void>();
      await cellar.readRange('k2', start: 0, length: 1);
      await expectLater(
        Future<void>.sync(() => cellar.materialize('k3')),
        throwsA(anything),
      );

      // Only k4 is unmarked and the bucket is over its limit by 40 bytes: k4
      // goes first, then the marks turn and the rest follow, oldest first.
      // What matters here is that k4 went first.
      final evicted = <String>[];
      final marker = Completer<void>();
      final sub = cellar.changes.listen((change) {
        if (change is KeyChanged) {
          if (change.key == 'barrier') {
            if (!marker.isCompleted) marker.complete();
          } else {
            evicted.add(change.key);
          }
        }
      });
      await cellar.runLifecycle(bucket: 'cache');
      await cellar.write('barrier', Uint8List(0));
      await marker.future.boundedStep(_bound, 'the announced changes arrive');
      await sub.cancel();
      expect(evicted.first, 'k4');
    });

    test('a read that fails marks the key, and nothing else happens', () async {
      final cellar = await open();
      await expectLater(
        cellar.read('ghost'),
        throwsA(isA<ObjectNotFoundError>()),
      );
      await cellar.write('ghost', Uint8List(10));
      await cellar.write('other', Uint8List(10));

      await cellar.runLifecycle(bucket: 'cache');

      // The bucket is over its limit by one object, and the key the failed
      // read named was marked before the object existed.
      expect(await cellar.listKeys(''), ['ghost']);
    });

    test('head, exists, list and listPage do not mark', () async {
      final cellar = await open();
      await fillFive(cellar);
      for (var i = 0; i < 5; i++) {
        await cellar.head('k$i');
        await cellar.exists('k$i');
      }
      await cellar.list('');
      await cellar.listPage('', limit: 10);

      final evicted = <String>[];
      final marker = Completer<void>();
      final sub = cellar.changes.listen((change) {
        if (change is KeyChanged) {
          if (change.key == 'barrier') {
            if (!marker.isCompleted) marker.complete();
          } else {
            evicted.add(change.key);
          }
        }
      });
      await cellar.runLifecycle(bucket: 'cache');
      await cellar.write('barrier', Uint8List(0));
      await marker.future.boundedStep(_bound, 'the announced changes arrive');
      await sub.cancel();

      expect(evicted, ['k0', 'k1', 'k2', 'k3']);
    });
  });
}

void _sizes() {
  group('unreadFirst: the size of the marks', () {
    test('the bit count follows the object count of a walk, in steps of four '
        'at least', () {
      expect(EvictionMarks.bitsFor(0), 1024);
      expect(EvictionMarks.bitsFor(128), 1024);
      expect(EvictionMarks.bitsFor(129), 2048);
      expect(EvictionMarks.bitsFor(1 << 17), 1 << 20);
      expect(EvictionMarks.bitsFor(1 << 30), 1 << 20);

      final marks = EvictionMarks();
      expect(marks.resizeFor(256), isFalse, reason: '2048 is two times');
      expect(marks.bits, 1024);
      expect(marks.resizeFor(257), isTrue, reason: '4096 is four times');
      expect(marks.bits, 4096);
      expect(marks.resizeFor(1 << 13), isTrue);
      expect(marks.bits, 1 << 16);
      expect(marks.resizeFor(2049), isFalse, reason: '32768 is two below');
      expect(marks.resizeFor(2048), isTrue, reason: '16384 is four below');
      expect(marks.bits, 1 << 14);
      expect(marks.resizeFor(0), isTrue);
      expect(marks.bits, 1024);
    });

    test('both sets start empty after a change, and a mark is kept by no '
        'other change', () {
      final marks = EvictionMarks();
      marks.mark('a');
      marks.turn();
      marks.mark('b');
      expect(marks.isMarked('a'), isTrue);
      expect(marks.isMarked('b'), isTrue);

      expect(marks.resizeFor(10), isFalse);
      expect(marks.isMarked('a'), isTrue);
      expect(marks.isMarked('b'), isTrue);

      expect(marks.resizeFor(1000), isTrue);
      expect(marks.isMarked('a'), isFalse);
      expect(marks.isMarked('b'), isFalse);
    });
  });
}
