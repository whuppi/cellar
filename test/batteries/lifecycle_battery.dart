/// The lifecycle runner: how a pass walks a bucket, what it deletes, and what
/// it leaves behind when it is interrupted — pure, runs on every platform.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/cellar/lifecycle_runner.dart';
import 'package:test/test.dart';

import '../harness/atomic_backend.dart';
import '../harness/fake_encryptor.dart';
import '../harness/in_memory_backend.dart';

void runLifecycleBattery() {
  _walk();
  _bounds();
  _steering();
  _extraPass();
  _interruption();
  _storedBytes();
  _shrinking();
  _stacks();
}

/// An in-memory bucket that records every call the runner makes, can hold a
/// listing open, and can act in the gap between a listing and what follows.
class _Probe extends ForwardingBackend {
  _Probe() : super(InMemoryBackend());

  InMemoryBackend get memory => inner as InMemoryBackend;

  /// Every call, as `list`, `listPage`, `head:key` or `delete:key`.
  final List<String> calls = [];

  /// The calls made after [closed] was set.
  final List<String> callsAfterClose = [];

  /// The keys deleted, in order.
  final List<String> deleted = [];

  /// The page sizes the listings asked for.
  final List<int> pageLimits = [];

  /// A delete of one of these keys throws.
  final Set<String> failingDeletes = {};

  /// Set by a test when `Cellar.close` has returned.
  bool closed = false;

  /// Listings that began with no cursor: the walks started.
  int walksStarted = 0;

  /// While set, a listing waits for it before it answers.
  Completer<void>? hold;

  /// Completes when the first listing has begun.
  final Completer<void> listingBegun = Completer<void>();

  /// Runs once, after the next listing has its answer and before the caller
  /// sees it: an object can change between what a walk saw and what follows.
  Future<void> Function()? afterListing;

  void _log(String call) {
    calls.add(call);
    if (closed) callsAfterClose.add(call);
  }

  Future<void> _gap() async {
    if (!listingBegun.isCompleted) listingBegun.complete();
    final waiting = hold;
    if (waiting != null) await waiting.future;
  }

  Future<void> _after() async {
    final act = afterListing;
    afterListing = null;
    await act?.call();
  }

  @override
  Future<List<ObjectInfo>> list(String prefix) async {
    _log('list');
    walksStarted++;
    await _gap();
    final result = await super.list(prefix);
    await _after();
    return result;
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  }) async {
    _log('listPage');
    pageLimits.add(limit);
    if (cursor == null) walksStarted++;
    await _gap();
    final result = await super.listPage(prefix, cursor: cursor, limit: limit);
    await _after();
    return result;
  }

  @override
  Future<ObjectInfo?> head(String key) {
    _log('head:$key');
    return super.head(key);
  }

  @override
  Future<void> delete(String key) async {
    _log('delete:$key');
    if (failingDeletes.contains(key)) throw StateError('object is held');
    await super.delete(key);
    deleted.add(key);
  }
}

Uint8List _bytes(int n, [int fill = 7]) =>
    Uint8List.fromList(List<int>.filled(n, fill));

/// A cellar over [probe] with one lifecycle bucket named `cache`, closed
/// after the test.
Future<Cellar> _open(
  _Probe probe,
  Lifecycle lifecycle, {
  CellarEncryption? encryption,
}) async {
  final cellar = Cellar.withBackends(
    {'cache': probe},
    defaultBucket: 'cache',
    lifecycles: {'cache': lifecycle},
    encryption: encryption,
  );
  await cellar.open();
  addTearDown(() async {
    final waiting = probe.hold;
    if (waiting != null && !waiting.isCompleted) waiting.complete();
    await cellar.close();
  });
  return cellar;
}

/// Writes [count] objects named `k000`, `k001`, … of [size] bytes each, the
/// number in the name being the order of age: `k000` is the oldest.
Future<void> _fill(
  Cellar cellar,
  _Probe probe,
  int count,
  int size, {
  String prefix = '',
}) async {
  for (var i = 0; i < count; i++) {
    await cellar.write(_key(i), _bytes(size));
    probe.memory.setLastModified(
      '$prefix${_key(i)}',
      DateTime.utc(2020).add(Duration(days: i)),
    );
  }
}

/// Puts [count] objects of [size] bytes straight into the probe's store, for
/// a runner that is not behind a cellar. With [sameTime] they were all
/// written at one instant, so only their keys tell the order.
Future<void> _plant(
  _Probe probe,
  int count,
  int size, {
  bool sameTime = false,
}) async {
  for (var i = 0; i < count; i++) {
    await probe.memory.write(_key(i), _bytes(size));
    probe.memory.setLastModified(
      _key(i),
      DateTime.utc(2020).add(Duration(days: sameTime ? 0 : i)),
    );
  }
}

String _key(int i) => 'k${i.toString().padLeft(3, '0')}';

void _walk() {
  group('Lifecycle pass: the walk', () {
    test('lists in pages, never with list, and evicts the oldest', () async {
      final probe = _Probe();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 580));
      await _fill(cellar, probe, 600, 1);

      await cellar.runLifecycle();

      expect(probe.calls.where((c) => c == 'list'), isEmpty);
      // 600 objects at 256 a page: three pages, one walk.
      expect(probe.calls.where((c) => c == 'listPage'), hasLength(3));
      expect(probe.calls.where((c) => c.startsWith('head:')), hasLength(20));
      expect(probe.calls.where((c) => c.startsWith('delete:')), hasLength(20));
      expect(probe.memory.objectCount, 580);
      for (var i = 0; i < 20; i++) {
        expect(await cellar.exists(_key(i)), isFalse, reason: _key(i));
      }
      expect(await cellar.exists(_key(20)), isTrue);
    });

    test('an object rewritten after the walk is not deleted', () async {
      final probe = _Probe();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 15));
      await _fill(cellar, probe, 3, 10);
      probe.afterListing = () => probe.memory.write(_key(0), _bytes(10, 9));

      await cellar.runLifecycle();

      expect(probe.calls, isNot(contains('delete:${_key(0)}')));
      expect(await cellar.read(_key(0)), _bytes(10, 9));
      expect(await cellar.exists(_key(1)), isFalse);
      expect(await cellar.exists(_key(2)), isFalse);
    });

    test('an object someone else deleted is not announced, and the total '
        'still converges', () async {
      final probe = _Probe();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 15));
      await _fill(cellar, probe, 3, 10);
      probe.afterListing = () => probe.memory.delete(_key(0));
      final announced = <String>[];
      final sub = cellar.changes.listen((change) {
        if (change is KeyChanged) announced.add(change.key);
      });

      await cellar.runLifecycle();
      await pumpEventQueue();
      await sub.cancel();

      expect(announced, [_key(1)]);
      expect(await cellar.exists(_key(2)), isTrue);
      expect(await cellar.exists(_key(1)), isFalse);
    });
  });
}

void _interruption() {
  group('Lifecycle pass: one at a time, and close', () {
    test('passes asked for together do not interleave: one runs, one more '
        'follows', () async {
      final probe = _Probe()..hold = Completer<void>();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 1000));
      await _fill(cellar, probe, 3, 10);

      final passes = [
        cellar.runLifecycle(),
        cellar.runLifecycle(),
        cellar.runLifecycle(),
        cellar.runLifecycle(),
      ];
      await probe.listingBegun.future;
      await pumpEventQueue();
      expect(probe.walksStarted, 1);

      probe.hold!.complete();
      await Future.wait(passes);
      expect(probe.walksStarted, 2);
    });

    test('close completes only after a running pass has stopped', () async {
      final probe = _Probe()..hold = Completer<void>();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 15));
      await _fill(cellar, probe, 3, 10);

      var passDone = false;
      final pass = cellar.runLifecycle().then((_) => passDone = true);
      await probe.listingBegun.future;
      var closeDone = false;
      final closing = cellar.close().then((_) => closeDone = true);
      await pumpEventQueue();
      expect(closeDone, isFalse);

      probe.hold!.complete();
      await closing;
      expect(passDone, isTrue);
      await pass;
    });

    test('no call reaches the backend after close has returned', () async {
      final probe = _Probe()..hold = Completer<void>();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 15));
      await _fill(cellar, probe, 3, 10);

      final pass = cellar.runLifecycle();
      await probe.listingBegun.future;
      final closing = cellar.close();
      probe.hold!.complete();
      await closing;
      probe.closed = true;
      await pass;
      await pumpEventQueue(times: 50);

      expect(probe.callsAfterClose, isEmpty);
      expect(probe.calls.where((c) => c.startsWith('delete:')), isEmpty);
      expect(probe.memory.objectCount, 3);
    });
  });
}

void _storedBytes() {
  group('Lifecycle pass: maxBytes counts stored bytes', () {
    test('an encrypted object counts what the bucket holds, not what a read '
        'returns', () async {
      final probe = _Probe();
      final cellar = await _open(
        probe,
        const Lifecycle(maxBytes: 100),
        encryption: CellarEncryption(
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('key'),
        ),
      );
      // Ten plaintext bytes are 46 stored: 32 of header and 4 of check.
      await _fill(cellar, probe, 3, 10);
      expect(probe.memory.totalBytes, 138);

      await cellar.runLifecycle();

      expect(await cellar.exists(_key(0)), isFalse);
      expect(await cellar.exists(_key(1)), isTrue);
      expect(await cellar.exists(_key(2)), isTrue);
      expect(probe.memory.totalBytes, 92);
    });
  });
}

/// A runner with small constants (three objects a page, four candidates)
/// over [probe], so a pass of a few dozen objects takes several walks.
class _Rig {
  _Rig(this.probe, Lifecycle lifecycle) {
    runner = LifecycleRunner(
      pageSize: 3,
      maxCandidates: 4,
      onEvictionError: (bucket, key, error) => errors.add(key),
      onEvicted: (bucket, entry, reason) => announced.add(entry.key),
    );
    runner.register('cache', StorageScope(probe), lifecycle);
    addTearDown(runner.close);
  }

  final _Probe probe;
  late final LifecycleRunner runner;

  /// The key of each reported failure; null for a pass that failed whole.
  final List<String?> errors = [];

  /// The key of each object the runner reported deleted.
  final List<String> announced = [];

  Future<void> pass() => runner.evaluate('cache');
}

void _bounds() {
  group('Lifecycle pass: bounded memory and order', () {
    // 40 objects of 10 bytes against a limit of 150: the 25 oldest go.
    const limit = Lifecycle(maxBytes: 150);
    final oldest25 = [for (var i = 0; i < 25; i++) _key(i)];

    test('evicts exactly the oldest, in order, over several walks', () async {
      final rig = _Rig(_Probe(), limit);
      await _plant(rig.probe, 40, 10);

      await rig.pass();

      expect(rig.probe.deleted, oldest25);
      expect(rig.announced, oldest25);
      expect(rig.probe.memory.totalBytes, 150);
      // Four candidates a walk: six walks of four, one of one.
      expect(rig.probe.walksStarted, 7);
      // Walks of 40, 36, 32, 28, 24, 20 and 16 objects, three to a page.
      expect(rig.probe.pageLimits, hasLength(68));
      expect(rig.probe.pageLimits.every((limit) => limit == 3), isTrue);
    });

    test('objects written at one instant go by key', () async {
      final rig = _Rig(_Probe(), limit);
      await _plant(rig.probe, 40, 10, sameTime: true);

      await rig.pass();

      expect(rig.probe.deleted, oldest25);
      expect(rig.probe.walksStarted, 7);
    });

    test('a victim whose delete fails is reported once, skipped, still '
        'counted, and newer objects go in its place', () async {
      final rig = _Rig(_Probe(), limit);
      await _plant(rig.probe, 40, 10);
      rig.probe.failingDeletes.add(_key(0));

      await rig.pass();

      expect(rig.errors, [_key(0)]);
      expect(rig.probe.deleted, [for (var i = 1; i <= 25; i++) _key(i)]);
      expect(await rig.probe.memory.exists(_key(0)), isTrue);
      expect(rig.probe.memory.totalBytes, 150);
      expect(rig.probe.walksStarted, 7);
    });

    test('a pass in which every candidate fails ends', () async {
      final rig = _Rig(_Probe(), limit);
      await _plant(rig.probe, 40, 10);
      rig.probe.failingDeletes.addAll([for (var i = 0; i < 40; i++) _key(i)]);

      await rig.pass();

      // The four oldest failed; a walk that removed nothing ends the pass.
      expect(rig.errors, [for (var i = 0; i < 4; i++) _key(i)]);
      expect(rig.probe.walksStarted, 1);
      expect(rig.probe.memory.totalBytes, 400);
    });

    test('the m oldest kept by canEvict: newer objects go instead', () async {
      final rig = _Rig(
        _Probe(),
        Lifecycle(
          maxBytes: 150,
          canEvict: (entry) async => entry.key.compareTo(_key(4)) >= 0,
        ),
      );
      await _plant(rig.probe, 40, 10);

      await rig.pass();

      expect(rig.probe.deleted, [for (var i = 4; i < 29; i++) _key(i)]);
      expect(rig.probe.memory.totalBytes, 150);
      expect(rig.errors, isEmpty);
    });

    test('a bucket whose objects may all stay ends over the limit, '
        'without an error', () async {
      final rig = _Rig(
        _Probe(),
        Lifecycle(maxBytes: 150, canEvict: (_) => false),
      );
      await _plant(rig.probe, 40, 10);

      await rig.pass();

      expect(rig.probe.deleted, isEmpty);
      expect(rig.errors, isEmpty);
      expect(rig.probe.walksStarted, 1);
      expect(rig.probe.memory.totalBytes, 400);
    });

    test('a canEvict that throws fails the pass', () async {
      final rig = _Rig(
        _Probe(),
        Lifecycle(maxBytes: 150, canEvict: (_) => throw StateError('no')),
      );
      await _plant(rig.probe, 5, 10);

      await expectLater(rig.pass(), throwsStateError);
    });
  });
}

void _steering() {
  group('Lifecycle callbacks', () {
    test('onEvicted gets the key, the entry and the reason of each of the '
        'three reasons, and changes carries the same keys', () async {
      final events = <String>[];
      final probe = _Probe();
      final cellar = await _open(
        probe,
        Lifecycle(
          maxAge: const Duration(days: 7),
          maxBytes: 15,
          runInterval: const Duration(days: 1),
          onEvicted: (bucket, entry, reason) =>
              events.add('$bucket ${entry.key} ${entry.storedBytes} $reason'),
        ),
      );
      for (final key in ['a', 'b', 'c', 'd']) {
        await cellar.write(key, _bytes(10));
      }
      final now = DateTime.now().toUtc();
      probe.memory.setLastModified('a', now.subtract(const Duration(days: 30)));
      probe.memory.setLastModified('b', now.subtract(const Duration(hours: 3)));
      probe.memory.setLastModified('c', now.subtract(const Duration(hours: 2)));
      probe.memory.setLastModified('d', now.subtract(const Duration(hours: 1)));
      final changed = <String>[];
      final sub = cellar.changes.listen((change) {
        if (change is KeyChanged) changed.add(change.key);
      });

      await cellar.runLifecycle();
      expect(await cellar.shrinkTo(0), 0);
      await pumpEventQueue();
      await sub.cancel();

      expect(events, [
        'cache a 10 EvictionReason.maxAge',
        'cache b 10 EvictionReason.maxBytes',
        'cache c 10 EvictionReason.maxBytes',
        'cache d 10 EvictionReason.shrinkTo',
      ]);
      expect(changed, ['a', 'b', 'c', 'd']);
    });

    test('an onEvicted that throws is reported with the key, and the pass '
        'goes on', () async {
      final errors = <(String, String?)>[];
      final probe = _Probe();
      final cellar = Cellar.withBackends(
        {'cache': probe},
        defaultBucket: 'cache',
        lifecycles: {
          'cache': Lifecycle(
            maxBytes: 15,
            onEvicted: (bucket, entry, reason) => throw StateError('no'),
          ),
        },
        onEvictionError: (bucket, key, error) => errors.add((bucket, key)),
      );
      await cellar.open();
      addTearDown(cellar.close);
      await _fill(cellar, probe, 3, 10);
      final changed = <String>[];
      final sub = cellar.changes.listen((change) {
        if (change is KeyChanged) changed.add(change.key);
      });

      await cellar.runLifecycle();
      await pumpEventQueue();
      await sub.cancel();

      expect(errors, [('cache', _key(0)), ('cache', _key(1))]);
      expect(probe.deleted, [_key(0), _key(1)]);
      expect(changed, [_key(0), _key(1)]);
    });

    test(
      'a key prefix does not reach canEvict, onEvicted or changes',
      () async {
        final asked = <String>{};
        final evicted = <String>[];
        final probe = _Probe();
        final cellar = Cellar.withBackends(
          {'cache': probe},
          defaultBucket: 'cache',
          keyPrefix: 'user/u1',
          lifecycles: {
            'cache': Lifecycle(
              maxBytes: 15,
              canEvict: (entry) {
                asked.add(entry.key);
                return true;
              },
              onEvicted: (bucket, entry, reason) => evicted.add(entry.key),
            ),
          },
        );
        await cellar.open();
        addTearDown(cellar.close);
        await _fill(cellar, probe, 3, 10, prefix: 'user/u1/');
        final changed = <String>[];
        final sub = cellar.changes.listen((change) {
          if (change is KeyChanged) changed.add(change.key);
        });

        await cellar.runLifecycle();
        await pumpEventQueue();
        await sub.cancel();

        expect(asked, {_key(0), _key(1), _key(2)});
        expect(evicted, [_key(0), _key(1)]);
        expect(changed, [_key(0), _key(1)]);
        expect(probe.deleted, ['user/u1/${_key(0)}', 'user/u1/${_key(1)}']);
      },
    );
  });
}

void _extraPass() {
  group('Lifecycle pass: one more pass, never two', () {
    test('a pass asked for while one runs waits for one extra pass', () async {
      final probe = _Probe()..hold = Completer<void>();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 1000));
      await _fill(cellar, probe, 3, 10);

      var firstDone = false;
      final first = cellar.runLifecycle().then((_) => firstDone = true);
      await probe.listingBegun.future;
      var secondDone = false;
      final second = cellar.runLifecycle().then((_) => secondDone = true);
      await pumpEventQueue();
      expect(firstDone, isFalse);
      expect(secondDone, isFalse);

      probe.hold!.complete();
      await Future.wait([first, second]);
      // The second caller completed only after the extra pass: two walks.
      expect(probe.walksStarted, 2);
    });
  });
}

void _shrinking() {
  group('Cellar.shrinkTo and Cellar.runLifecycle', () {
    test('shrinkTo zero empties what may be evicted and answers what is '
        'left', () async {
      final probe = _Probe();
      final cellar = await _open(
        probe,
        Lifecycle(maxBytes: 1000, canEvict: (entry) => entry.key != _key(1)),
      );
      await _fill(cellar, probe, 3, 10);

      expect(await cellar.shrinkTo(0), 10);

      expect(await cellar.listKeys(''), [_key(1)]);
      expect(await cellar.shrinkTo(10), 10);
      expect(await cellar.shrinkTo(100), 10);
    });

    test('shrinkTo applies no age rule', () async {
      final probe = _Probe();
      final cellar = await _open(
        probe,
        const Lifecycle(maxAge: Duration(days: 1)),
      );
      await _fill(cellar, probe, 3, 10);
      probe.memory.setLastModified(_key(2), DateTime.now().toUtc());

      // k000 and k001 are older than a day, and k002 is not; the age rule
      // stays out of a shrink to 20 bytes: only the oldest goes.
      expect(await cellar.shrinkTo(20), 20);

      expect(await cellar.listKeys(''), [_key(1), _key(2)]);
    });

    test('shrinkTo and runLifecycle refuse what they cannot run', () async {
      final cellar = Cellar.withBackends(
        {
          'cache': InMemoryBackend(),
          'plain': InMemoryBackend(),
          'idle': InMemoryBackend(),
        },
        defaultBucket: 'cache',
        lifecycles: {
          'cache': const Lifecycle(maxBytes: 100),
          'idle': const Lifecycle(),
        },
      );
      await cellar.open();
      addTearDown(cellar.close);

      await expectLater(cellar.shrinkTo(-1), throwsArgumentError);
      await expectLater(
        cellar.shrinkTo(1, bucket: 'nope'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.toString(),
            'message',
            contains('nope'),
          ),
        ),
      );
      await expectLater(
        cellar.shrinkTo(1, bucket: 'plain'),
        throwsArgumentError,
      );
      expect(await cellar.shrinkTo(1, bucket: 'idle'), 0);

      await expectLater(
        cellar.runLifecycle(bucket: 'nope'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.toString(),
            'message',
            contains('nope'),
          ),
        ),
      );
      await expectLater(
        cellar.runLifecycle(bucket: 'plain'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.toString(),
            'message',
            contains('plain'),
          ),
        ),
      );
      await expectLater(
        cellar.runLifecycle(bucket: 'idle'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.toString(),
            'message',
            contains('idle'),
          ),
        ),
      );
      await cellar.runLifecycle(bucket: 'cache');
    });
  });
}

void _stacks() {
  final stacks = <String, StorageBackend Function()>{
    'InMemoryBackend': InMemoryBackend.new,
    'ChunkedBackend over InMemoryBackend': () =>
        ChunkedBackend(backing: InMemoryBackend(), chunkSize: 64),
    'ChunkedBackend over a chunk store': () => ChunkedBackend(
      backing: AtomicBackend(InMemoryBackend()),
      chunkSize: 64,
    ),
  };
  group('Lifecycle pass: over every stack', () {
    for (final stack in stacks.entries) {
      test('${stack.key}: a pass removes what the walk lists', () async {
        final errors = <String?>[];
        final cellar = Cellar.withBackends(
          {'cache': stack.value()},
          defaultBucket: 'cache',
          lifecycles: {'cache': const Lifecycle(maxBytes: 1 << 20)},
          onEvictionError: (bucket, key, error) => errors.add(key),
        );
        await cellar.open();
        addTearDown(cellar.close);
        for (var i = 0; i < 5; i++) {
          await cellar.write('a/b/$i', _bytes(100));
        }

        expect(await cellar.shrinkTo(0), 0);

        expect(await cellar.listKeys(''), isEmpty);
        expect(errors, isEmpty);
      });
    }

    test('EncryptedBackend: a pass removes what the walk lists', () async {
      final errors = <String?>[];
      final cellar = Cellar.withBackends(
        {'cache': InMemoryBackend()},
        defaultBucket: 'cache',
        lifecycles: {'cache': const Lifecycle(maxBytes: 1 << 20)},
        encryption: CellarEncryption(
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('key'),
        ),
        onEvictionError: (bucket, key, error) => errors.add(key),
      );
      await cellar.open();
      addTearDown(cellar.close);
      for (var i = 0; i < 5; i++) {
        await cellar.write('a/b/$i', _bytes(100));
      }

      expect(await cellar.shrinkTo(0), 0);

      expect(await cellar.listKeys(''), isEmpty);
      expect(errors, isEmpty);
    });
  });
}
