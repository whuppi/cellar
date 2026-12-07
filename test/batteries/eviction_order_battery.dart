/// `EvictionOrder.unreadFirst`: which objects a pass keeps, how the marks age,
/// and what counts as a read — pure, runs on every platform.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/cellar/eviction_marks.dart';
import 'package:cellar/src/cellar/lifecycle_runner.dart';
import 'package:cellar/src/core/key_hash.dart';
import 'package:test/test.dart';

import '../harness/capability_wrapper.dart';
import '../harness/in_memory_backend.dart';

const _bound = Duration(seconds: 10);

String _key(int i) => 'k${i.toString().padLeft(3, '0')}';

/// A store that counts the walks started on it.
final class _Counting extends CapabilityWrapper {
  _Counting({bool reports = true})
    : super(InMemoryBackend(), passesOn: reports);

  InMemoryBackend get memory => inner as InMemoryBackend;

  int walks = 0;

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  }) {
    if (cursor == null) walks++;
    return super.listPage(prefix, cursor: cursor, limit: limit);
  }
}

/// A runner built directly over one bucket `b`, closed after the test.
final class _Rig {
  /// With [reports] false the store reports no stored bytes, so a bucket with
  /// `enforceOnWrite` starts no pass of its own.
  _Rig(
    Lifecycle lifecycle, {
    DateTime Function()? now,
    int pageSize = 4,
    bool reports = true,
  }) : store = _Counting(reports: reports) {
    scope = StorageScope(store);
    runner = LifecycleRunner(
      pageSize: pageSize,
      now: now ?? DateTime.now,
      onEvicted: (bucket, entry, reason) => evicted.add(entry.key),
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

  Future<void> pass() => runner.evaluate('b').timeout(_bound);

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

void runEvictionOrderBattery() {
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
      expect(await rig.runner.shrinkTo('b', 10).timeout(_bound), 10);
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
      expect(await rig.runner.shrinkTo('b', 10).timeout(_bound), 10);
      expect(rig.evicted, [for (var i = 1; i < 10; i++) _key(i)]);

      for (var i = 10; i < 19; i++) {
        await rig.put(i);
      }
      rig.evicted.clear();
      // The pass began with 100 bytes again, and has 90 evicted before it:
      // the turn comes at the first eviction, and k000 only moves to
      // `previous`.
      expect(await rig.runner.shrinkTo('b', 10).timeout(_bound), 10);
      expect(rig.evicted, [for (var i = 10; i < 19; i++) _key(i)]);
      expect(await rig.scope.exists(_key(0)), isTrue);

      // Another full turnover drops it.
      for (var i = 19; i < 28; i++) {
        await rig.put(i);
      }
      rig.evicted.clear();
      await rig.runner.shrinkTo('b', 10).timeout(_bound);
      for (var i = 28; i < 37; i++) {
        await rig.put(i);
      }
      rig.evicted.clear();
      await rig.runner.shrinkTo('b', 10).timeout(_bound);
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
          canEvict: (entry) {
            asked.add(entry.key);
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

      await rig.pass();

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

      final left = await rig.runner.shrinkTo('b', 50).timeout(_bound);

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
      final sub = cellar.changes.listen((change) {
        if (change is KeyChanged) evicted.add(change.key);
      });
      await cellar.runLifecycle(bucket: 'cache');
      await pumpEventQueue();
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
      final sub = cellar.changes.listen((change) {
        if (change is KeyChanged) evicted.add(change.key);
      });
      await cellar.runLifecycle(bucket: 'cache');
      await pumpEventQueue();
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
