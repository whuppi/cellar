/// The lifecycle runner: how a pass walks a bucket, what it deletes, and what
/// it leaves behind when it is interrupted — pure, runs on every platform.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/cellar/lifecycle_runner.dart';
import 'package:test/test.dart';

import '../harness/atomic_backend.dart';
import '../harness/capability_wrapper.dart';
import '../harness/fake_encryptor.dart';
import '../harness/in_memory_backend.dart';
import '../harness/slow_backend.dart';

void runLifecycleBattery() {
  _walk();
  _bounds();
  _steering();
  _extraPass();
  _interruption();
  _storedBytes();
  _knownTotal();
  _slowLayer();
  _timer();
  _shrinking();
  _stacks();
  _enforcing();
  _target();
  _enforcingCellar();
  _oversized();
  _candidateSet();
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
  Future<void> delete(String key, {String? ifMatch}) async {
    _log('delete:$key');
    if (failingDeletes.contains(key)) throw StateError('object is held');
    await super.delete(key, ifMatch: ifMatch);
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
    await cellar.dispose();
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
      final closing = cellar.dispose().then((_) => closeDone = true);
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
      final closing = cellar.dispose();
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
    addTearDown(runner.dispose);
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
      addTearDown(cellar.dispose);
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
        addTearDown(cellar.dispose);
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
      addTearDown(cellar.dispose);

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
        ChunkedBackend(inner: InMemoryBackend(), chunkSize: 64),
    'ChunkedBackend over a chunk store': () =>
        ChunkedBackend(inner: AtomicBackend(InMemoryBackend()), chunkSize: 64),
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
        addTearDown(cellar.dispose);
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
      addTearDown(cellar.dispose);
      for (var i = 0; i < 5; i++) {
        await cellar.write('a/b/$i', _bytes(100));
      }

      expect(await cellar.shrinkTo(0), 0);

      expect(await cellar.listKeys(''), isEmpty);
      expect(errors, isEmpty);
    });
  });
}

/// A wrapper that offers its inner backend's stored-bytes reports through a
/// counter of the listeners now attached, counts the listings it answers, and
/// runs a callback of the test when a page of a walk has been returned by the
/// store and before the runner receives it.
final class _PageHook extends CapabilityWrapper {
  _PageHook(super.inner) : super(passesOn: true);

  /// The `listPage` calls so far.
  int listPageCalls = 0;

  /// Callbacks by the number of the page (1 is the first of a walk) after
  /// which they run once.
  final Map<int, Future<void> Function()> afterPage = {};

  int _page = 0;

  late final _CountingReporter reporter = _CountingReporter(
    inner.capabilities.storedBytes!,
  );

  @override
  BackendCapabilities get capabilities => BackendCapabilities(
    volumes: null,
    chunkStore: null,
    mover: inner.capabilities.mover,
    storedBytes: reporter,
    conditions: inner.capabilities.conditions,
    otherWriters: inner.capabilities.otherWriters,
    verifier: null,
    materializer: inner.capabilities.materializer,
    persistence: inner.capabilities.persistence,
  );

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  }) async {
    listPageCalls++;
    if (cursor == null) _page = 0;
    _page++;
    final page = await super.listPage(prefix, cursor: cursor, limit: limit);
    final act = afterPage.remove(_page);
    if (act != null) await act();
    return page;
  }
}

final class _CountingReporter implements StoredBytesReporter {
  _CountingReporter(this._inner);

  final StoredBytesReporter _inner;

  /// The listeners attached now.
  int attached = 0;

  @override
  void Function() listen(void Function(StoredBytesReport report) onReport) {
    attached++;
    final stop = _inner.listen(onReport);
    return () {
      attached--;
      stop();
    };
  }
}

/// A runner registered over a bucket of [_PageHook] and a scope with a key
/// prefix, closed after the test.
final class _KnownRig {
  /// With [slow], the bucket is a chunk layer over a [SlowBackend], whose
  /// reports come a few turns after its records are visible.
  _KnownRig({
    int pageSize = 3,
    int maxTouched = 1024,
    Lifecycle? lifecycle,
    bool slow = false,
  }) : memory = InMemoryBackend() {
    if (slow) {
      backing = SlowBackend(memory);
      hook = _PageHook(ChunkedBackend(inner: backing!, chunkSize: 64));
    } else {
      hook = _PageHook(memory);
    }
    scope = StorageScope(hook, keyPrefix: 'p');
    runner = LifecycleRunner(pageSize: pageSize, maxTouched: maxTouched);
    runner.register(
      'b',
      scope,
      lifecycle ??
          const Lifecycle(maxBytes: 1 << 30, runInterval: Duration(days: 30)),
    );
    addTearDown(runner.dispose);
  }

  final InMemoryBackend memory;
  SlowBackend? backing;
  late final _PageHook hook;
  late final StorageScope scope;
  late final LifecycleRunner runner;

  int? get known => runner.knownBytes('b');

  /// Writes [count] objects `k000`… of [size] bytes through the scope.
  Future<void> fill(int count, int size) async {
    for (var i = 0; i < count; i++) {
      await scope.write(_key(i), _bytes(size));
    }
  }

  /// The stored bytes a fresh walk through the scope lists.
  Future<int> walk() async {
    var total = 0;
    String? cursor;
    for (var i = 0; i < 10000; i++) {
      final page = await scope.listPage('', cursor: cursor, limit: 4);
      for (final entry in page.entries) {
        total += entry.storedBytes;
      }
      cursor = page.cursor;
      if (cursor == null) return total;
    }
    fail('a walk did not end');
  }

  Future<void> pass() =>
      runner.evaluate('b').timeout(const Duration(seconds: 10));
}

void _knownTotal() {
  group('Lifecycle runner: the stored bytes it knows', () {
    test('null before a pass, a walk after it, and kept by the reports without '
        'another listing', () async {
      final rig = _KnownRig();
      await rig.fill(8, 10);
      expect(rig.known, isNull);
      await rig.pass();
      expect(rig.known, await rig.walk());
      final listed = rig.hook.listPageCalls;

      await rig.scope.write('k000', _bytes(33));
      await rig.scope.write('new', _bytes(5));
      await rig.scope.delete('k001');
      await rig.scope.copy('k002', 'copy');
      await rig.scope.move('k003', 'moved');
      await rig.scope.move('k004', 'k005');
      await rig.scope.replaceMetadata('k006', metadata: const {'a': 'b'});
      final counted = rig.hook.listPageCalls - listed;
      expect(rig.known, await rig.walk());
      expect(counted, 0, reason: 'no listing was asked for the total');

      await rig.scope.deletePrefix('k00');
      expect(rig.known, isNull);
      await rig.pass();
      expect(rig.known, await rig.walk());
    });

    test('over a stack that reports nothing it is never known', () async {
      final memory = InMemoryBackend();
      final runner = LifecycleRunner(pageSize: 2);
      addTearDown(runner.dispose);
      runner.register(
        'b',
        StorageScope(CapabilityWrapper(memory)),
        const Lifecycle(maxBytes: 1 << 30, runInterval: Duration(days: 30)),
      );
      await memory.write('a', _bytes(10));
      await memory.write('b', _bytes(10));
      expect(runner.knownBytes('b'), isNull);
      await runner.evaluate('b');
      expect(runner.knownBytes('b'), isNull);
      expect(await runner.shrinkTo('b', 1 << 30), 20);
      expect(runner.knownBytes('b'), isNull);
    });

    test('a pass that evicts by age leaves the total known', () async {
      final rig = _KnownRig(
        lifecycle: const Lifecycle(
          maxAge: Duration(days: 1),
          runInterval: Duration(days: 30),
        ),
      );
      await rig.fill(6, 10);
      for (var i = 0; i < 4; i++) {
        rig.memory.setLastModified('p/${_key(i)}', DateTime.utc(2020));
      }
      await rig.pass();
      expect(await rig.scope.listKeys(''), ['k004', 'k005']);
      expect(rig.known, 20);
      expect(rig.known, await rig.walk());
    });

    test(
      'ten aged objects in one walk stay known with two touched keys',
      () async {
        final rig = _KnownRig(
          maxTouched: 2,
          lifecycle: const Lifecycle(
            maxAge: Duration(days: 1),
            runInterval: Duration(days: 30),
          ),
        );
        await rig.fill(12, 10);
        for (var i = 0; i < 10; i++) {
          rig.memory.setLastModified('p/${_key(i)}', DateTime.utc(2020));
        }
        await rig.pass();
        expect(rig.known, 20);
        expect(rig.known, await rig.walk());
      },
    );

    test('a pass that evicts by size, and shrinkTo, leave it known', () async {
      final rig = _KnownRig(
        lifecycle: const Lifecycle(
          maxBytes: 55,
          runInterval: Duration(days: 30),
        ),
      );
      await rig.fill(10, 10);
      for (var i = 0; i < 10; i++) {
        rig.memory.setLastModified(
          'p/${_key(i)}',
          DateTime.utc(2020).add(Duration(days: i)),
        );
      }
      await rig.pass();
      expect(rig.known, 50);
      expect(rig.known, await rig.walk());
      expect(await rig.runner.shrinkTo('b', 20), 20);
      expect(rig.known, 20);
      expect(rig.known, await rig.walk());
    });

    group('writes during a walk', () {
      /// Seeds ten objects, makes a first pass so a total is known (unless
      /// [first] is false), runs [during] after the walk's pages, and returns
      /// the rig after a second pass.
      Future<_KnownRig> run(
        Map<int, Future<void> Function(_KnownRig)> during, {
        bool first = true,
        int maxTouched = 1024,
      }) async {
        final rig = _KnownRig(maxTouched: maxTouched);
        await rig.fill(10, 10);
        if (first) await rig.pass();
        for (final MapEntry(:key, :value) in during.entries) {
          rig.hook.afterPage[key] = () => value(rig);
        }
        await rig.pass();
        return rig;
      }

      final exact = <String, Map<int, Future<void> Function(_KnownRig)>>{
        'an overwrite of a key already returned': {
          2: (r) => r.scope.write('k001', _bytes(25)),
        },
        'an overwrite of a key not yet reached': {
          1: (r) => r.scope.write('k008', _bytes(25)),
        },
        'a new key in a place already passed': {
          2: (r) => r.scope.write('a-new', _bytes(7)),
        },
        'a new key in a place not yet reached': {
          1: (r) => r.scope.write('z-new', _bytes(7)),
        },
        'a key created and deleted': {
          1: (r) => r.scope.write('k004x', _bytes(9)),
          2: (r) => r.scope.delete('k004x'),
        },
      };

      for (final MapEntry(:key, :value) in exact.entries) {
        test('$key: known and equal to a walk', () async {
          final rig = await run(value, first: false);
          expect(rig.known, isNotNull);
          expect(rig.known, await rig.walk());
        });
      }

      test('all the exact ones together: known and equal to a walk', () async {
        final rig = await run({
          1: (r) async {
            await r.scope.write('k008', _bytes(25));
            await r.scope.write('z-new', _bytes(7));
            await r.scope.write('k004x', _bytes(9));
          },
          2: (r) async {
            await r.scope.write('k001', _bytes(25));
            await r.scope.write('a-new', _bytes(7));
            await r.scope.delete('k004x');
          },
        }, first: false);
        expect(rig.known, isNotNull);
        expect(rig.known, await rig.walk());
      });

      for (final (label, key, page) in [
        ('a key already passed', 'k000', 2),
        ('a key not yet reached', 'k009', 1),
      ]) {
        test('a delete of $label: not known without an earlier total, known '
            'with one', () async {
          final without = await run({
            page: (r) => r.scope.delete(key),
          }, first: false);
          expect(without.known, isNull);

          final with_ = await run({page: (r) => r.scope.delete(key)});
          expect(with_.known, isNotNull);
          expect(with_.known, await with_.walk());
        });

        test('a delete of $label: the estimate is within the object', () async {
          for (final first in [false, true]) {
            final rig = _KnownRig();
            await rig.fill(10, 10);
            if (first) await rig.pass();
            rig.hook.afterPage[page] = () => rig.scope.delete(key);
            final estimate = await rig.runner.shrinkTo('b', 1 << 30);
            expect((estimate - await rig.walk()).abs(), lessThanOrEqualTo(10));
          }
        });
      }

      test('more touched keys than maxTouched: not exact', () async {
        Future<void> overwrite(_KnownRig r) async {
          for (final key in ['k001', 'k002', 'k008', 'k009']) {
            await r.scope.write(key, _bytes(30));
          }
        }

        final without = await run({1: overwrite}, maxTouched: 2, first: false);
        expect(without.known, isNull);
        final with_ = await run({1: overwrite}, maxTouched: 2);
        expect(with_.known, await with_.walk());
      });

      test('a deletePrefix: not exact', () async {
        Future<void> wipe(_KnownRig r) => r.scope.deletePrefix('k00');
        final without = await run({1: wipe}, first: false);
        expect(without.known, isNull);
        final with_ = await run({1: wipe});
        expect(with_.known, isNull);
      });
    });

    test('close during a walk leaves no listener behind', () async {
      final rig = _KnownRig();
      await rig.fill(8, 10);
      final release = Completer<void>();
      final reached = Completer<void>();
      rig.hook.afterPage[1] = () async {
        reached.complete();
        await release.future;
      };
      expect(rig.hook.reporter.attached, 1);
      final pass = rig.runner.evaluate('b');
      await reached.future.timeout(const Duration(seconds: 10));
      final closing = rig.runner.dispose();
      release.complete();
      await closing.timeout(const Duration(seconds: 10));
      await pass.timeout(const Duration(seconds: 10));
      expect(rig.hook.reporter.attached, 0);
      await rig.scope.write('late', _bytes(5));
      expect(rig.known, isNull);
    });
  });
}

void _timer() {
  group('Lifecycle runner: the timer', () {
    test('a tick whose listing fails reports the bucket with no key, and a '
        'later tick completes a pass', () async {
      final memory = InMemoryBackend();
      await memory.write('a', _bytes(10));
      await memory.write('b', _bytes(10));
      final backend = _FirstListingFails(memory);
      final errors = <(String, String?)>[];
      final evicted = Completer<void>();
      final runner = LifecycleRunner(
        onEvictionError: (bucket, key, error) => errors.add((bucket, key)),
        onEvicted: (bucket, entry, reason) {
          if (!evicted.isCompleted) evicted.complete();
        },
      );
      addTearDown(runner.dispose);

      runner.register(
        'cache',
        StorageScope(backend),
        const Lifecycle(maxBytes: 10, runInterval: Duration(milliseconds: 20)),
      );

      await evicted.future.timeout(const Duration(seconds: 2));
      expect(errors, [('cache', null)]);
      expect(await memory.list(''), hasLength(1));
    });

    test('a 30-day interval runs no pass within 300 ms', () async {
      final memory = InMemoryBackend();
      await memory.write('a', _bytes(10));
      await memory.write('b', _bytes(10));
      var evictions = 0;
      final runner = LifecycleRunner(
        onEvicted: (bucket, entry, reason) => evictions++,
      );
      addTearDown(runner.dispose);

      runner.register(
        'cache',
        StorageScope(memory),
        const Lifecycle(maxBytes: 10, runInterval: Duration(days: 30)),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(evictions, 0);
      expect(await memory.list(''), hasLength(2));
      expect(runner.currentInterval, const Duration(days: 30));
    });

    test('a pass runs when the whole interval has passed, in steps', () async {
      final memory = InMemoryBackend();
      await memory.write('a', _bytes(10));
      await memory.write('b', _bytes(10));
      final evicted = Completer<void>();
      final runner = LifecycleRunner(
        timerStep: const Duration(milliseconds: 20),
        onEvicted: (bucket, entry, reason) {
          if (!evicted.isCompleted) evicted.complete();
        },
      );
      addTearDown(runner.dispose);
      final clock = Stopwatch()..start();

      runner.register(
        'cache',
        StorageScope(memory),
        const Lifecycle(maxBytes: 10, runInterval: Duration(milliseconds: 70)),
      );
      await evicted.future.timeout(const Duration(seconds: 2));

      expect(
        clock.elapsedMilliseconds,
        greaterThanOrEqualTo(60),
        reason: 'not before three steps',
      );
      expect(runner.currentInterval, const Duration(milliseconds: 70));
    });
  });
}

/// A backend whose first listing fails.
final class _FirstListingFails extends ForwardingBackend {
  _FirstListingFails(super.inner);

  bool _failed = false;

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  }) {
    if (!_failed) {
      _failed = true;
      throw StateError('listing is down');
    }
    return super.listPage(prefix, cursor: cursor, limit: limit);
  }
}

/// Arms the walk of the next pass of [rig], whose bucket is a slow layer: after
/// the walk's first page [change] starts and is held in the gap between its
/// record becoming visible and its report. With [releaseInWalk] it goes on
/// once the runner has taken the page that holds the changed key, so a
/// listing showed the change before the report was made; without it, the
/// caller releases it. Answers the function that releases it and waits for it.
Future<void> Function() _holdChange(
  _KnownRig rig,
  Future<void> Function() change, {
  bool releaseInWalk = true,
}) {
  final visible = Completer<void>();
  final release = Completer<void>();
  late Future<void> running;
  rig.hook.afterPage[1] = () async {
    rig.backing!.inGap = () async {
      visible.complete();
      await release.future;
    };
    running = change();
    await visible.future.timeout(const Duration(seconds: 10));
  };
  if (releaseInWalk) {
    // A chunk layer pages by records, an object of 10 bytes being two of
    // them: the walk has seven pages, and the key under change is met by the
    // fifth at the latest.
    rig.hook.afterPage[6] = () async {
      release.complete();
      await running.timeout(const Duration(seconds: 10));
    };
  }
  return () async {
    if (!release.isCompleted) release.complete();
    await running.timeout(const Duration(seconds: 10));
  };
}

void _slowLayer() {
  group(
    'Lifecycle runner: a layer that reports after its record is visible',
    () {
      Future<_KnownRig> seeded({bool known = true}) async {
        final rig = _KnownRig(slow: true);
        await rig.fill(10, 10);
        if (known) {
          await rig.pass();
          expect(rig.known, await rig.walk());
        }
        return rig;
      }

      test(
        'an overwrite of a key the walk has not met is counted once',
        () async {
          final rig = await seeded();
          _holdChange(rig, () => rig.scope.write('k004', _bytes(25)));

          await rig.pass();

          expect(rig.known, await rig.walk());
        },
      );

      test(
        'a first write of a key the walk has not met is counted once',
        () async {
          final rig = await seeded();
          _holdChange(rig, () => rig.scope.write('k0035', _bytes(25)));

          await rig.pass();

          expect(rig.known, await rig.walk());
        },
      );

      test(
        'a delete of a key the walk has not met keeps the total right',
        () async {
          final rig = await seeded();
          _holdChange(rig, () => rig.scope.delete('k004'));

          await rig.pass();

          expect(rig.known, await rig.walk());
        },
      );

      test('a walk that starts while a commit is pending does not count it '
          'twice', () async {
        final rig = await seeded();
        final visible = Completer<void>();
        final release = Completer<void>();
        rig.backing!.inGap = () async {
          visible.complete();
          await release.future;
        };
        final write = rig.scope.write('k004', _bytes(25));
        await visible.future.timeout(const Duration(seconds: 10));

        await rig.pass();
        release.complete();
        await write.timeout(const Duration(seconds: 10));

        expect(rig.known, await rig.walk());
      });

      test('a walk that ends while a commit is pending is not exact, and the '
          'next pass is', () async {
        final rig = await seeded();
        final before = rig.known;
        final release = _holdChange(
          rig,
          () => rig.scope.write('k004', _bytes(25)),
          releaseInWalk: false,
        );

        await rig.pass();
        expect(rig.known, before, reason: 'the walk did not settle the total');
        await release();
        expect(rig.known, await rig.walk());

        final fresh = await seeded(known: false);
        final releaseFresh = _holdChange(
          fresh,
          () => fresh.scope.write('k004', _bytes(25)),
          releaseInWalk: false,
        );
        await fresh.pass();
        expect(fresh.known, isNull);
        await releaseFresh();
        await fresh.pass();
        expect(fresh.known, await fresh.walk());
      });
    },
  );
}

/// The longest any wait of the enforce-on-write tests may take.
const _wait = Duration(seconds: 10);

/// A store that reports its stored bytes and records what the runner asks of
/// it: the walks it started, the keys it deleted and every call made after
/// [closed] was set. A test can hold a listing open, make the walks fail, and
/// act between the pages of a walk.
final class _Store extends CapabilityWrapper {
  _Store() : super(InMemoryBackend(), passesOn: true);

  InMemoryBackend get memory => inner as InMemoryBackend;

  /// Listings that began with no cursor: the walks started.
  int walks = 0;

  /// Every listing request.
  int listings = 0;

  /// The keys deleted, in order.
  final List<String> deleted = [];

  /// The calls made after [closed] was set.
  final List<String> callsAfterClose = [];

  /// Set by a test when the runner's `close` has returned.
  bool closed = false;

  /// The next walks that begin throw, this many times.
  int failWalks = 0;

  /// A delete of one of these keys throws.
  final Set<String> failingDeletes = {};

  /// While set, a listing waits for it; [held] completes when one waits.
  Completer<void>? hold;
  Completer<void>? held;

  /// Callbacks by the number of the page (1 is the first of a walk) after
  /// which they run once.
  final Map<int, Future<void> Function()> afterPage = {};

  int _page = 0;

  void _call(String call) {
    if (closed) callsAfterClose.add(call);
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  }) async {
    _call('listPage');
    listings++;
    if (cursor == null) {
      walks++;
      _page = 0;
      if (failWalks > 0) {
        failWalks--;
        throw StateError('listing is down');
      }
    }
    _page++;
    final waiting = hold;
    if (waiting != null) {
      final signal = held;
      if (signal != null && !signal.isCompleted) signal.complete();
      await waiting.future;
    }
    final page = await super.listPage(prefix, cursor: cursor, limit: limit);
    final act = afterPage.remove(_page);
    if (act != null) await act();
    return page;
  }

  @override
  Future<ObjectInfo?> head(String key) {
    _call('head');
    return super.head(key);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    _call('delete');
    if (failingDeletes.contains(key)) throw StateError('object is held');
    await super.delete(key, ifMatch: ifMatch);
    deleted.add(key);
  }
}

/// A runner over one bucket `cache` of a [_Store], the way `Cellar` registers
/// it. Objects planted in the store before [start] are not reported.
final class _EnforceRig {
  _EnforceRig(
    this.lifecycle, {
    int pageSize = 256,
    int maxCandidates = 8192,
    String? keyPrefix,
  }) : store = _Store() {
    scope = StorageScope(store, keyPrefix: keyPrefix);
    runner = LifecycleRunner(
      pageSize: pageSize,
      maxCandidates: maxCandidates,
      onEvictionError: (bucket, key, error) => errors.add(key),
      onEvicted: (bucket, entry, reason) => evicted.add(entry.key),
    );
    addTearDown(() async {
      final waiting = store.hold;
      if (waiting != null && !waiting.isCompleted) waiting.complete();
      await runner.dispose();
    });
  }

  final Lifecycle lifecycle;
  final _Store store;
  late final StorageScope scope;
  late final LifecycleRunner runner;

  /// The key of each reported failure; null for a pass that failed whole.
  final List<String?> errors = [];

  /// The key of each object the runner reported deleted, in order.
  final List<String> evicted = [];

  void start() => runner.register('cache', scope, lifecycle);

  /// Writes the object named `_key(i)` of [size] bytes through the scope.
  Future<void> write(int i, [int size = 10]) =>
      scope.write(_key(i), _bytes(size));

  /// Completes when no pass runs or is asked for.
  Future<void> idle() => runner.idle.timeout(_wait);

  /// The bytes the store holds, as a listing would add them up.
  int get stored => store.memory.totalBytes;
}

/// What the enforce-on-write rule gives for [count] writes of 10 bytes: the
/// walks (one counts the bucket after the first write, one follows every
/// write that takes it over [limit]) and the objects evicted down to
/// [target].
({int walks, int evicted}) _ruleGives(int count, int limit, int target) {
  var total = 0;
  var walks = 0;
  var evicted = 0;
  for (var i = 0; i < count; i++) {
    total += 10;
    if (i == 0) walks++;
    if (total > limit) {
      walks++;
      while (total > target) {
        total -= 10;
        evicted++;
      }
    }
  }
  return (walks: walks, evicted: evicted);
}

void _enforcing() {
  group('Lifecycle runner: enforceOnWrite', () {
    const interval = Duration(days: 30);

    for (final (label, evictTo, target) in [
      ('the default', null, 90),
      ('50', 50, 50),
      ('100', 100, 100),
    ]) {
      test('evictTo $label: a walk only for a write over the limit, and the '
          'oldest go', () async {
        final rig = _EnforceRig(
          Lifecycle(
            maxBytes: 100,
            enforceOnWrite: true,
            evictTo: evictTo,
            runInterval: interval,
          ),
        )..start();

        await rig.write(0);
        await rig.idle();
        // The bucket had not been counted: one pass, one listing of one page.
        expect(rig.store.walks, 1);
        expect(rig.store.listings, 1);
        for (var i = 1; i < 10; i++) {
          await rig.write(i);
          await rig.idle();
        }
        expect(rig.store.listings, 1, reason: 'ten writes, at the limit');

        for (var i = 10; i < 40; i++) {
          await rig.write(i);
          await rig.idle();
          expect(rig.stored, lessThanOrEqualTo(100), reason: 'after write $i');
        }

        final rule = _ruleGives(40, 100, target);
        expect(rig.store.walks, rule.walks);
        expect(rig.store.listings, rule.walks, reason: 'a page a walk');
        expect([for (var i = 0; i < rule.evicted; i++) _key(i)], rig.evicted);
        expect(rig.store.deleted, rig.evicted);
        expect(rig.runner.knownBytes('cache'), rig.stored);
        expect(rig.errors, isEmpty);
        if (evictTo == null) {
          // The documented case: a walk for every second write.
          expect(rule.walks, 16);
          expect(rule.evicted, 30);
        }
      });
    }

    test('a shrinking write and a metadata update ask for nothing', () async {
      final rig = _EnforceRig(
        Lifecycle(
          maxBytes: 100,
          enforceOnWrite: true,
          canEvict: (_) => false,
          runInterval: interval,
        ),
      )..start();
      for (var i = 0; i < 12; i++) {
        await rig.write(i);
        await rig.idle();
      }
      // Nothing may be evicted: the bucket stays over its limit.
      final walks = rig.store.walks;
      expect(rig.stored, 120);

      await rig.scope.delete(_key(0));
      await rig.write(1, 5);
      await rig.scope.replaceMetadata(_key(2), metadata: const {'a': 'b'});
      await rig.idle();
      expect(rig.stored, 105);
      expect(rig.store.walks, walks);

      await rig.write(12);
      await rig.idle();
      expect(rig.store.walks, walks + 1);
    });

    test('after a deletePrefix the next growing write asks for one pass, and '
        'the ones after it for none', () async {
      final rig = _EnforceRig(
        const Lifecycle(
          maxBytes: 100,
          enforceOnWrite: true,
          runInterval: interval,
        ),
      )..start();
      for (var i = 0; i < 5; i++) {
        await rig.write(i);
        await rig.idle();
      }
      expect(rig.store.walks, 1);

      await rig.scope.deletePrefix('k00');
      await rig.idle();
      expect(rig.store.walks, 1, reason: 'a delete asks for nothing');
      expect(rig.runner.estimatedBytes('cache'), isNull);

      await rig.write(5);
      await rig.idle();
      expect(rig.store.walks, 2);
      expect(rig.runner.estimatedBytes('cache'), 10);
      await rig.write(6);
      await rig.write(7);
      await rig.idle();
      expect(rig.store.walks, 2);
    });

    test('a pass that fails is reported with no key, and the next growing '
        'write asks again and completes it', () async {
      final rig = _EnforceRig(
        const Lifecycle(
          maxBytes: 100,
          enforceOnWrite: true,
          runInterval: interval,
        ),
      )..start();
      rig.store.failWalks = 1;

      await rig.write(0);
      await rig.idle();
      expect(rig.errors, [null]);
      expect(rig.runner.estimatedBytes('cache'), isNull);

      await rig.write(1);
      await rig.idle();
      expect(rig.errors, [null]);
      expect(rig.store.walks, 2);
      expect(rig.runner.estimatedBytes('cache'), 20);
    });

    /// A bucket of seven objects of 150 bytes, at its limit of 1050 and
    /// counted; the eighth write starts a pass that is held in its listing,
    /// and twenty writes of one byte start together beside it. Answers the rig
    /// with the held pass still waiting.
    Future<_EnforceRig> heldPass({bool pinned = false}) async {
      final rig = _EnforceRig(
        Lifecycle(
          maxBytes: 1050,
          evictTo: 880,
          enforceOnWrite: true,
          canEvict: pinned ? (_) => false : null,
          runInterval: interval,
        ),
      )..start();
      await rig.write(0, 150);
      await rig.idle();
      for (var i = 1; i < 7; i++) {
        await rig.write(i, 150);
      }
      await rig.idle();
      expect(rig.stored, 1050);
      expect(rig.store.walks, 1);

      rig.store.hold = Completer<void>();
      rig.store.held = Completer<void>();
      await rig.write(7, 150);
      await rig.store.held!.future.timeout(_wait);
      expect(rig.store.walks, 2);
      await Future.wait([
        for (var i = 100; i < 120; i++) rig.write(i, 1),
      ]).timeout(_wait);
      expect(rig.store.walks, 2, reason: 'the writes did not start a walk');
      return rig;
    }

    test('twenty writes while a pass runs: the one more pass lists nothing '
        'when the first brought the bucket under its limit', () async {
      final rig = await heldPass();

      rig.store.hold!.complete();
      await rig.idle();

      // The held pass evicted what the twenty writes needed too, and the
      // extra pass found the bucket within its limit by the estimate.
      expect(rig.store.walks, 2);
      expect(rig.evicted, [_key(0), _key(1), _key(2)]);
      expect(rig.stored, 770);
    });

    test('twenty writes while a pass runs: the one more pass walks when the '
        'first could not bring the bucket under its limit', () async {
      final rig = await heldPass(pinned: true);

      rig.store.hold!.complete();
      await rig.idle();

      // Nothing may be evicted: the bucket is over its limit by the estimate
      // when the held pass ends, so the one extra pass walks.
      expect(rig.store.walks, 3);
      expect(rig.evicted, isEmpty);
      expect(rig.stored, 1220);
    });

    test('a write that lands during a walk does not make the pass walk again '
        'when the bucket ends within its limit', () async {
      final rig = _EnforceRig(
        const Lifecycle(
          maxBytes: 100,
          enforceOnWrite: true,
          runInterval: interval,
        ),
        pageSize: 3,
      )..start();
      for (var i = 0; i < 10; i++) {
        await rig.write(i);
        await rig.idle();
      }
      expect(rig.store.walks, 1);
      // The pass for the write below needs 20 bytes; the write that lands
      // during its walk makes it 30, and the pass ends at the limit.
      rig.store.afterPage[1] = () => rig.write(100);

      await rig.write(10);
      await rig.idle();

      expect(rig.store.walks, 2);
      expect(rig.evicted, [_key(0), _key(1)]);
      expect(rig.stored, 100);
    });

    test(
      'a runLifecycle asked for meanwhile still gets its whole pass',
      () async {
        final rig = await heldPass();
        var called = false;
        final call = rig.runner.evaluate('cache').then((_) => called = true);
        await pumpEventQueue();
        expect(called, isFalse);

        rig.store.hold!.complete();
        await call.timeout(_wait);
        await rig.idle();

        expect(rig.store.walks, 3, reason: 'a caller is owed a whole pass');
        expect(rig.stored, 770);
      },
    );

    test('a walk that ends inexact leaves an estimate, and writes under the '
        'limit by it cause no walk', () async {
      final rig = _EnforceRig(
        const Lifecycle(
          maxBytes: 1000,
          enforceOnWrite: true,
          runInterval: interval,
        ),
        pageSize: 3,
      );
      for (var i = 0; i < 10; i++) {
        await rig.store.memory.write(_key(i), _bytes(10));
      }
      rig.start();
      // The first page is read, then a key not yet reached is deleted.
      rig.store.afterPage[1] = () => rig.store.memory.delete(_key(9));

      await rig.write(10);
      await rig.idle();

      expect(rig.runner.knownBytes('cache'), isNull);
      final truth = rig.stored;
      expect(
        (rig.runner.estimatedBytes('cache')! - truth).abs(),
        lessThanOrEqualTo(10),
      );
      final walks = rig.store.walks;
      for (var i = 11; i < 20; i++) {
        await rig.write(i);
      }
      await rig.idle();
      expect(rig.store.walks, walks);
      expect(rig.runner.knownBytes('cache'), isNull);
    });

    test('close waits for a pass a write started, and nothing reaches the '
        'store after it', () async {
      final rig = _EnforceRig(
        const Lifecycle(
          maxBytes: 100,
          enforceOnWrite: true,
          runInterval: interval,
        ),
      )..start();
      rig.store.hold = Completer<void>();
      rig.store.held = Completer<void>();
      await rig.write(0);
      await rig.store.held!.future.timeout(_wait);

      var closeDone = false;
      final closing = rig.runner.dispose().then((_) => closeDone = true);
      await pumpEventQueue();
      expect(closeDone, isFalse);

      rig.store.hold!.complete();
      await closing.timeout(_wait);
      rig.store.closed = true;
      await rig.write(1, 200);
      await pumpEventQueue(times: 50);

      expect(rig.store.callsAfterClose, isEmpty);
      expect(rig.store.deleted, isEmpty);
    });
  });
}

/// Plants [count] objects of 10 bytes in the store of [rig], `k000` the
/// oldest, one day apart; the rig is not started, so nothing is reported.
Future<void> _plantOld(_EnforceRig rig, int count) async {
  for (var i = 0; i < count; i++) {
    await rig.store.memory.write(_key(i), _bytes(10));
    rig.store.memory.setLastModified(
      _key(i),
      DateTime.utc(2020).add(Duration(days: i)),
    );
  }
}

void _target() {
  group('Lifecycle pass: the candidates a pass needs, and where it stops', () {
    const interval = Duration(days: 30);
    const lifecycle = Lifecycle(
      maxBytes: 2000,
      evictTo: 1000,
      runInterval: interval,
    );
    final oldest300 = [for (var i = 0; i < 300; i++) _key(i)];

    Future<_EnforceRig> bucket({int maxCandidates = 8192}) async {
      final rig = _EnforceRig(lifecycle, maxCandidates: maxCandidates);
      await _plantOld(rig, 400);
      rig.start();
      return rig;
    }

    test(
      'with the size known, one walk keeps only what the pass needs',
      () async {
        final rig = await bucket();
        expect(await rig.runner.countBytes('cache').timeout(_wait), 4000);
        expect(rig.store.walks, 1);

        await rig.runner.evaluate('cache').timeout(_wait);

        expect(rig.store.walks, 2, reason: 'one walk for the whole pass');
        expect(rig.store.deleted, oldest300);
        expect(rig.stored, 1000);
        expect(rig.runner.largestCandidateSet, inInclusiveRange(300, 301));
      },
    );

    test('with a small candidate count the same pass takes several walks and '
        'ends in the same state', () async {
      final rig = await bucket(maxCandidates: 50);
      await rig.runner.countBytes('cache').timeout(_wait);

      await rig.runner.evaluate('cache').timeout(_wait);

      expect(rig.store.walks, 1 + 6);
      expect(rig.store.deleted, oldest300);
      expect(rig.stored, 1000);
      expect(rig.runner.largestCandidateSet, 50);
    });

    test('the first pass after open has no size to go by: the count bound '
        'only', () async {
      final rig = await bucket();

      await rig.runner.evaluate('cache').timeout(_wait);

      expect(rig.store.walks, 1);
      expect(rig.store.deleted, oldest300);
      expect(rig.runner.largestCandidateSet, 400);
    });

    test('a candidate the pass needed that cannot be deleted does not stop '
        'the pass: the next walk skips it', () async {
      // The pass needs 10 bytes: the oldest object only, which cannot go.
      final rig = _EnforceRig(
        const Lifecycle(maxBytes: 390, runInterval: interval),
      );
      await _plantOld(rig, 40);
      rig.start();
      await rig.runner.countBytes('cache').timeout(_wait);
      rig.store.failingDeletes.add(_key(0));

      await rig.runner.evaluate('cache').timeout(_wait);

      expect(rig.errors, [_key(0)]);
      expect(rig.store.deleted, [_key(1)]);
      expect(rig.stored, 390);
      expect(rig.store.walks, 1 + 2);
    });

    test('a pass to evictTo ends at it, and a pass with no evictTo ends at '
        'maxBytes', () async {
      final to = _EnforceRig(
        const Lifecycle(maxBytes: 150, evictTo: 100, runInterval: interval),
      );
      await _plantOld(to, 40);
      to.start();
      await to.runner.evaluate('cache').timeout(_wait);
      expect(to.stored, 100);
      expect(to.store.deleted, [for (var i = 0; i < 30; i++) _key(i)]);
      expect(await to.runner.shrinkTo('cache', 60).timeout(_wait), 60);

      final plain = _EnforceRig(
        const Lifecycle(maxBytes: 150, runInterval: interval),
      );
      await _plantOld(plain, 40);
      plain.start();
      await plain.runner.evaluate('cache').timeout(_wait);
      expect(plain.stored, 150);
    });

    test('shrinkTo keeps its own target', () async {
      final rig = _EnforceRig(
        const Lifecycle(maxBytes: 150, evictTo: 100, runInterval: interval),
      );
      await _plantOld(rig, 40);
      rig.start();

      expect(await rig.runner.shrinkTo('cache', 130).timeout(_wait), 130);
      expect(rig.stored, 130);
    });

    test('a timer pass evicts down to evictTo', () async {
      final rig = _EnforceRig(
        const Lifecycle(
          maxBytes: 150,
          evictTo: 100,
          runInterval: Duration(milliseconds: 20),
        ),
      );
      await _plantOld(rig, 40);
      rig.start();

      for (var i = 0; i < 300 && rig.evicted.length < 30; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(rig.evicted, [for (var i = 0; i < 30; i++) _key(i)]);
      expect(rig.stored, 100);
    });
  });
}

/// A policy that breaks the rules a `const` [Lifecycle] asserts: only an
/// object of another class can reach `Cellar.open` with one.
final class _Loose implements Lifecycle {
  _Loose({this.maxBytes, this.enforceOnWrite = false, this.evictTo});

  @override
  final int? maxBytes;
  @override
  final bool enforceOnWrite;
  @override
  final int? evictTo;
  @override
  EvictionOrder get order => EvictionOrder.oldestFirst;
  @override
  Duration? get maxAge => null;
  @override
  bool get wipeOnOpen => false;
  @override
  Duration get runInterval => const Duration(days: 30);
  @override
  bool get inCacheRoot => false;
  @override
  FutureOr<bool> Function(ObjectEntry entry)? get canEvict => null;
  @override
  void Function(String bucket, ObjectEntry entry, EvictionReason reason)?
  get onEvicted => null;
  @override
  bool get hasRules => maxBytes != null;
}

Future<int> _sumListed(Cellar cellar) async {
  var total = 0;
  String? cursor;
  for (var i = 0; i < 10000; i++) {
    final page = await cellar.listPage('', cursor: cursor, limit: 50);
    for (final entry in page.entries) {
      total += entry.storedBytes;
    }
    cursor = page.cursor;
    if (cursor == null) return total;
  }
  fail('a listing did not end');
}

void _enforcingCellar() {
  final stacks = <String, StorageBackend Function()>{
    'InMemoryBackend': InMemoryBackend.new,
    'ChunkedBackend over InMemoryBackend': () =>
        ChunkedBackend(inner: InMemoryBackend(), chunkSize: 64),
    'ChunkedBackend over a chunk store': () =>
        ChunkedBackend(inner: AtomicBackend(InMemoryBackend()), chunkSize: 64),
  };

  group('Cellar: enforceOnWrite over every stack', () {
    for (final stack in stacks.entries) {
      test('${stack.key}: 60 writes keep the bucket within its limit, and '
          'each eviction is announced', () async {
        final evicted = <String>[];
        final reasons = <EvictionReason>[];
        final errors = <String?>[];
        final cellar = Cellar.withBackends(
          {'cache': stack.value()},
          defaultBucket: 'cache',
          lifecycles: {
            'cache': Lifecycle(
              maxBytes: 600,
              enforceOnWrite: true,
              onEvicted: (bucket, entry, reason) {
                evicted.add(entry.key);
                reasons.add(reason);
              },
            ),
          },
          onEvictionError: (bucket, key, error) => errors.add(key),
        );
        await cellar.open();
        addTearDown(cellar.dispose);
        final announced = <String>[];
        final sub = cellar.changes.listen((change) {
          if (change is KeyChanged) announced.add(change.key);
        });

        for (var i = 0; i < 60; i++) {
          await cellar.write('a/b/${_key(i)}', _bytes(20));
          expect(await cellar.storedBytes(), lessThanOrEqualTo(600));
        }
        await pumpEventQueue();
        await sub.cancel();

        expect(await _sumListed(cellar), lessThanOrEqualTo(600));
        expect(await cellar.storedBytes(), await _sumListed(cellar));
        expect(evicted, isNotEmpty);
        expect(reasons.every((r) => r == EvictionReason.maxBytes), isTrue);
        expect(errors, isEmpty);
        for (final key in evicted) {
          expect(announced.where((k) => k == key), hasLength(2), reason: key);
        }
        expect(evicted, [
          for (var i = 0; i < evicted.length; i++) 'a/b/${_key(i)}',
        ]);
      });
    }
  });

  group('Cellar.open: enforceOnWrite and evictTo', () {
    Future<Object?> openError(
      Map<String, StorageBackend> backends,
      Lifecycle l,
    ) {
      final cellar = Cellar.withBackends(
        backends,
        defaultBucket: backends.keys.first,
        lifecycles: {backends.keys.first: l},
      );
      return cellar.open().then<Object?>((_) => null, onError: (Object e) => e);
    }

    test('a backend that reports nothing: CapabilityMissingError for '
        'storedBytes naming the bucket, '
        'before any wipe', () async {
      final scratch = InMemoryBackend();
      await scratch.write('x', _bytes(5));
      final cellar = Cellar.withBackends(
        {'scratch': scratch, 'cache': ForwardingBackend(InMemoryBackend())},
        defaultBucket: 'scratch',
        lifecycles: {
          'scratch': const Lifecycle.scratch(),
          'cache': const Lifecycle(maxBytes: 100, enforceOnWrite: true),
        },
      );

      for (var attempt = 0; attempt < 2; attempt++) {
        await expectLater(
          cellar.open(),
          throwsA(
            isA<CapabilityMissingError>()
                .having((e) => e.capability, 'capability', 'storedBytes')
                .having((e) => e.needed, 'needed', contains('"cache"')),
          ),
        );
      }

      expect(cellar.isOpen, isFalse);
      expect(await scratch.exists('x'), isTrue, reason: 'no wipe ran');
    });

    test('enforceOnWrite or evictTo without maxBytes, or an evictTo outside '
        '0 to maxBytes: ArgumentError naming the bucket', () async {
      for (final lifecycle in [
        _Loose(enforceOnWrite: true),
        _Loose(evictTo: 10),
        _Loose(maxBytes: 100, evictTo: 101),
        _Loose(maxBytes: 100, evictTo: -1),
      ]) {
        final error = await openError({'cache': InMemoryBackend()}, lifecycle);
        expect(error, isA<ArgumentError>());
        expect(error.toString(), contains('cache'));
      }
      final fine = await openError({
        'cache': InMemoryBackend(),
      }, _Loose(maxBytes: 100, evictTo: 100, enforceOnWrite: true));
      expect(fine, isNull);
    });

    test('a const policy that breaks the rules fails an assert', () {
      var asserts = false;
      assert(asserts = true);
      if (!asserts) return;
      expect(
        () => Lifecycle(enforceOnWrite: true),
        throwsA(isA<AssertionError>()),
      );
      expect(() => Lifecycle(evictTo: 1), throwsA(isA<AssertionError>()));
      expect(
        () => Lifecycle.cache(maxBytes: 10, evictTo: 11),
        throwsA(isA<AssertionError>()),
      );
    });
  });

  group('Cellar.storedBytes', () {
    Future<(Cellar, _Store)> open({
      String? keyPrefix,
      CellarEncryption? encryption,
    }) async {
      final store = _Store();
      final cellar = Cellar.withBackends(
        {'cache': store, 'plain': _Store()},
        defaultBucket: 'cache',
        keyPrefix: keyPrefix,
        encryption: encryption,
        lifecycles: {
          'cache': const Lifecycle(
            maxBytes: 1 << 20,
            runInterval: Duration(days: 30),
          ),
        },
      );
      await cellar.open();
      addTearDown(() async {
        final waiting = store.hold;
        if (waiting != null && !waiting.isCompleted) waiting.complete();
        await cellar.dispose();
      });
      return (cellar, store);
    }

    test('equals a walk, then needs no listing, also after writes', () async {
      final (cellar, store) = await open();
      for (var i = 0; i < 5; i++) {
        await cellar.write(_key(i), _bytes(10));
      }

      expect(await cellar.storedBytes(), 50);
      expect(await _sumListed(cellar), 50);
      final listed = store.listings;
      expect(store.walks, 2, reason: 'the count, and the line above');

      expect(await cellar.storedBytes(), 50);
      await cellar.write('more', _bytes(7));
      await cellar.delete(_key(0));
      expect(await cellar.storedBytes(), 47);
      expect(store.listings, listed);

      await cellar.deletePrefix('k00');
      expect(await cellar.storedBytes(), 7);
      expect(store.listings, greaterThan(listed), reason: 'counted again');
    });

    test('a bucket with no Lifecycle is counted too', () async {
      final (cellar, _) = await open();
      await cellar.write('a', _bytes(3), bucket: 'plain');
      expect(await cellar.storedBytes(bucket: 'plain'), 3);
      await cellar.write('b', _bytes(4), bucket: 'plain');
      expect(await cellar.storedBytes(bucket: 'plain'), 7);
      expect(await cellar.storedBytes(), 0);
    });

    test('with a key prefix it counts the cellar\'s keys only', () async {
      final (cellar, store) = await open(keyPrefix: 'user/u1');
      await store.memory.write('other/zzz', _bytes(100));
      await cellar.write('a', _bytes(10));

      expect(await cellar.storedBytes(), 10);
    });

    test('an encrypted object counts what the bucket holds', () async {
      final (cellar, _) = await open(
        encryption: CellarEncryption(
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('key'),
        ),
      );
      await cellar.write('a', _bytes(10));

      expect(await cellar.storedBytes(), 46);
    });

    test('an unknown bucket, before open and after close', () async {
      final unopened = Cellar.withBackends({
        'cache': InMemoryBackend(),
      }, defaultBucket: 'cache');
      await expectLater(unopened.storedBytes(), throwsStateError);

      final (cellar, _) = await open();
      await expectLater(
        cellar.storedBytes(bucket: 'nope'),
        throwsArgumentError,
      );
      await cellar.dispose();
      await expectLater(cellar.storedBytes(), throwsStateError);
    });

    test('while a pass runs it waits its turn and answers', () async {
      final (cellar, store) = await open();
      await cellar.write('a', _bytes(10));
      await cellar.runLifecycle(bucket: 'cache');
      store.hold = Completer<void>();
      store.held = Completer<void>();
      final pass = cellar.runLifecycle(bucket: 'cache');
      await store.held!.future.timeout(_wait);

      int? answer;
      final asked = cellar.storedBytes().then((bytes) => answer = bytes);
      await pumpEventQueue();
      expect(answer, isNull);

      store.hold!.complete();
      await Future.wait([pass, asked]).timeout(_wait);
      expect(answer, 10);
    });
  });
}

void _oversized() {
  group('Lifecycle: an object larger than the limit', () {
    const interval = Duration(days: 30);
    const limit = 100;

    test('runner: it takes every older object with it, goes last, and starts '
        'no pass after that', () async {
      final rig = _EnforceRig(
        const Lifecycle(
          maxBytes: limit,
          enforceOnWrite: true,
          runInterval: interval,
        ),
      )..start();
      for (var i = 0; i < 5; i++) {
        await rig.write(i);
        await rig.idle();
      }
      expect(rig.store.walks, 1);

      await rig.write(100, 150);
      await rig.idle();

      expect(rig.evicted, [for (var i = 0; i < 5; i++) _key(i), _key(100)]);
      expect(rig.stored, 0);
      expect(rig.store.walks, 2, reason: 'the count, and one pass in one walk');
      await rig.write(5);
      await rig.idle();
      expect(rig.store.walks, 2, reason: 'a small write under the limit');
    });

    test('Cellar: the same, announced with its reason', () async {
      final store = _Store();
      final evicted = <String>[];
      final reasons = <EvictionReason>[];
      final cellar = Cellar.withBackends(
        {'cache': store},
        defaultBucket: 'cache',
        lifecycles: {
          'cache': Lifecycle(
            maxBytes: limit,
            enforceOnWrite: true,
            runInterval: interval,
            onEvicted: (bucket, entry, reason) {
              evicted.add(entry.key);
              reasons.add(reason);
            },
          ),
        },
      );
      await cellar.open();
      addTearDown(cellar.dispose);
      for (var i = 0; i < 5; i++) {
        await cellar.write(_key(i), _bytes(10));
        await cellar.storedBytes();
      }

      await cellar.write(_key(100), _bytes(150));
      expect(await cellar.storedBytes(), 0);

      expect(evicted, [for (var i = 0; i < 5; i++) _key(i), _key(100)]);
      expect(reasons.every((r) => r == EvictionReason.maxBytes), isTrue);
      expect(await cellar.listKeys(''), isEmpty);
      expect(store.walks, 2);
    });

    test('runner: a pinned one ends the pass over the limit with no error, '
        'and the small objects written after it go at once', () async {
      final rig = _EnforceRig(
        Lifecycle(
          maxBytes: limit,
          enforceOnWrite: true,
          canEvict: (entry) => entry.key != _key(100),
          runInterval: interval,
        ),
      )..start();
      for (var i = 0; i < 5; i++) {
        await rig.write(i);
        await rig.idle();
      }

      await rig.write(100, 150);
      await rig.idle();

      expect(rig.errors, isEmpty);
      expect(rig.evicted, [for (var i = 0; i < 5; i++) _key(i)]);
      expect(rig.stored, 150);
      expect(
        rig.store.walks,
        2,
        reason:
            'the count, then one walk: every object that may go was a '
            'candidate, so another walk finds nothing',
      );

      final before = rig.store.walks;
      for (var i = 5; i < 10; i++) {
        await rig.write(i);
        await rig.idle();
      }
      // Each small write takes the bucket over its limit by the estimate and
      // asks for a pass; the pass evicts that write, in one walk.
      expect(rig.store.walks - before, 5, reason: 'one walk a write');
      expect(rig.evicted.length, 10);
      expect(rig.stored, 150);
      expect(rig.errors, isEmpty);
    });
  });
}

/// A plain statement of what a walk's candidates are: of everything offered,
/// the [capacity] oldest by `(lastModified, key)`, then the newest of them
/// dropped while the others still sum to [need] or more.
List<String> _plainCandidates(
  List<ObjectEntry> offered,
  int capacity,
  int? need,
) {
  final sorted = [...offered]
    ..sort((a, b) {
      final byTime = a.lastModified.compareTo(b.lastModified);
      return byTime != 0 ? byTime : a.key.compareTo(b.key);
    });
  final kept = sorted.take(capacity).toList();
  if (need != null) {
    var bytes = kept.fold<int>(0, (sum, e) => sum + e.storedBytes);
    while (kept.length > 1 && bytes - kept.last.storedBytes >= need) {
      bytes -= kept.removeLast().storedBytes;
    }
  }
  return [for (final entry in kept) entry.key];
}

void _candidateSet() {
  group('Lifecycle pass: the candidate set', () {
    test('200 seeded random offers give what the plain definition gives', () {
      for (var seed = 1; seed <= 200; seed++) {
        final random = Random(seed);
        final capacity = 1 + random.nextInt(50);
        final need = random.nextBool() ? null : 1 + random.nextInt(400);
        final count = random.nextInt(130);
        final offered = [
          for (var i = 0; i < count; i++)
            ObjectEntry(
              key: 'k${i.toString().padLeft(3, '0')}',
              storedBytes: random.nextInt(41),
              // Few distinct times, so most entries tie on time.
              lastModified: DateTime.utc(2020, 1, 1 + random.nextInt(12)),
            ),
        ];
        final set = EvictionCandidates(capacity, need: need);

        for (final entry in offered) {
          if (set.wouldTake(entry)) set.add(entry);
        }
        set.finish();
        final taken = <String>[];
        while (set.isNotEmpty) {
          taken.add(set.takeOldest().key);
        }

        expect(
          taken,
          _plainCandidates(offered, capacity, need),
          reason: 'seed $seed, capacity $capacity, need $need',
        );
      }
    });

    test('200,000 entries newest first: a capacity of 8192 costs at most a few '
        'times a capacity of 64', () {
      final entries = [
        for (var i = 199999; i >= 0; i--)
          ObjectEntry(
            key: 'k$i',
            storedBytes: 10,
            lastModified: DateTime.utc(2020).add(Duration(seconds: i)),
          ),
      ];

      // The fastest of five runs: noise only adds time to fixed work.
      int fastest(int capacity) {
        int? best;
        for (var sample = 0; sample < 5; sample++) {
          final clock = Stopwatch()..start();
          final set = EvictionCandidates(capacity);
          for (final entry in entries) {
            if (set.wouldTake(entry)) set.add(entry);
          }
          set.finish();
          var taken = 0;
          while (set.isNotEmpty) {
            set.takeOldest();
            taken++;
          }
          clock.stop();
          expect(taken, capacity);
          expect(set.largestHeld, capacity);
          final took = clock.elapsedMicroseconds;
          if (best == null || took < best) best = took;
        }
        return best!;
      }

      // The two are compared on the same machine, so no time of day is
      // promised. Work that grows with the logarithm of the capacity makes
      // the larger one cost about twice the smaller (measured: 1.8 times);
      // work that grows with the capacity itself would make it cost over a
      // hundred times.
      final small = fastest(64);
      final large = fastest(8192);
      expect(
        large,
        lessThan(small * 16),
        reason: 'capacity 64 took $small us and capacity 8192 took $large us',
      );
    });
  });
}
