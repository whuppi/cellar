/// The lifecycle runner: how a pass walks a bucket, what it deletes, and what
/// it leaves behind when it is interrupted — pure, runs on every platform.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/cellar/lifecycle/believed_time.dart';
import 'package:cellar/src/cellar/lifecycle/bucket_ledger.dart';
import 'package:cellar/src/cellar/lifecycle/eviction_candidates.dart'
    show EvictionCandidates;
import 'package:cellar/src/cellar/lifecycle/bucket_state.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/cellar/lifecycle/refusal_run.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/rules/key_validation.dart'
    show stateKey, encryptedStateKey;
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../harness/capability_wrapper.dart';
import '../harness/fake_time.dart';
import '../harness/in_memory_backend.dart';
import '../harness/part_stacks.dart';
import '../harness/step_log.dart';
import '../harness/test_encryption.dart';
import '../harness/timeouts.dart';
import '../harness/forwarding_part_store.dart';

void runLifecycleBattery() {
  _stuckObjects();
  _silentCanEvict();
  _walk();
  _bounds();
  _steering();
  _extraPass();
  _interruption();
  _stopping();
  _clockMoves();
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
  _recordLoad();
  _tie();
  _outcomes();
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

  /// A head of one of these keys throws what it maps to, as an object whose
  /// record cannot be read does.
  final Map<String, Object> failingHeads = {};

  /// Set by a test when `Cellar.close` has returned.
  bool closed = false;

  /// The reads of the saved record that fail next, one each.
  int stateReadsToFail = 0;

  /// Whether every read of the saved record finds it damaged.
  bool stateDamaged = false;

  @override
  Future<Uint8List> read(String key) async {
    if (key == stateKey && stateDamaged) {
      throw CorruptedObjectError(key, cause: 'the record is damaged');
    }
    if (key == stateKey && stateReadsToFail > 0) {
      stateReadsToFail--;
      throw ReadError(key, cause: 'the record read failed');
    }
    return super.read(key);
  }

  /// Listings that began with no cursor: the walks started.
  int walksStarted = 0;

  /// While set, a listing waits for it before it answers.
  Completer<void>? hold;

  /// Each listing starts and each walk entry waits one event-loop turn.
  bool slow = false;

  /// While set, a delete waits for it, and a completer never completed holds
  /// the delete for good.
  Completer<void>? stuckDelete;

  /// Completes when the first listing has begun.
  final Completer<void> listingBegun = Completer<void>();

  /// Completes when the first delete has begun.
  final Completer<void> deleteStarted = Completer<void>();

  /// Completes when a listing or walk has ended.
  final Completer<void> passDone = Completer<void>();

  /// Runs once, after the next listing has its answer and before the caller
  /// sees it: an object can change between what a walk saw and what follows.
  Future<void> Function()? afterListing;

  /// Runs once, before the next head of the bucket answers.
  Future<void> Function()? beforeHead;

  /// Runs once, before the next delete of the bucket reaches the store.
  Future<void> Function()? beforeDelete;

  Completer<void>? _yieldWaiter;
  int _yieldTarget = 0;

  /// Completes when the walks have yielded at least [count] entries.
  Future<void> yielded(int count) {
    if (entriesYielded >= count) return Future<void>.value();
    _yieldTarget = count;
    return (_yieldWaiter ??= Completer<void>()).future;
  }

  void _log(String call) {
    calls.add(call);
    if (closed) callsAfterClose.add(call);
  }

  Future<void> _gap() async {
    if (!listingBegun.isCompleted) listingBegun.complete();
    final waiting = hold;
    if (waiting != null) await waiting.future;
    if (slow) await eventLoopTurn();
  }

  Future<void> _after() async {
    final act = afterListing;
    afterListing = null;
    await act?.call();
    if (!passDone.isCompleted) passDone.complete();
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    _log('listPage');
    pageLimits.add(limit);
    if (cursor == null) walksStarted++;
    await _gap();
    final result = await super.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
    await _after();
    return result;
  }

  /// Entries the walks have yielded.
  int entriesYielded = 0;

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    _log('walk');
    walksStarted++;
    await _gap();
    await for (final entry in super.walk(prefix, withInfo: withInfo)) {
      entriesYielded++;
      final waiter = _yieldWaiter;
      if (waiter != null && entriesYielded >= _yieldTarget) {
        _yieldWaiter = null;
        if (!waiter.isCompleted) waiter.complete();
      }
      yield entry;
      if (slow) await eventLoopTurn();
    }
    await _after();
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    _log('head:$key');
    final act = beforeHead;
    beforeHead = null;
    await act?.call();
    if (failingHeads[key] case final error?) throw error;
    return super.head(key);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    _log('delete:$key');
    if (!deleteStarted.isCompleted) deleteStarted.complete();
    if (failingDeletes.contains(key)) throw StateError('object is held');
    await stuckDelete?.future;
    final act = beforeDelete;
    beforeDelete = null;
    await act?.call();
    await super.delete(key, ifMatch: ifMatch);
    deleted.add(key);
  }
}

/// A `canEvict` that does not answer never holds a pass for long.
void _silentCanEvict() {
  group('Lifecycle pass: a canEvict that does not answer', () {
    /// Runs [passes] passes on a fake clock over [objects] objects of 10 bytes,
    /// `k0000` the oldest, with a limit of 15 bytes. Answers for each pass the
    /// time it took, and in all the keys asked about, evicted and reported.
    Future<
      ({
        List<Duration> took,
        List<String> asked,
        List<String> evicted,
        List<(String?, Object)> reported,
      })
    >
    run(
      int objects,
      FutureOr<bool> Function(String key) canEvict, {
      int passes = 1,
    }) async {
      final memory = InMemoryBackend();
      final start = DateTime.utc(2026);
      for (var i = 0; i < objects; i++) {
        final key = 'k${'$i'.padLeft(4, '0')}';
        await memory.write(key, _bytes(10));
        final at = start.add(Duration(minutes: i));
        memory
          ..setLastModified(key, at)
          ..setAgedFrom(key, at);
      }
      final took = <Duration>[];
      final asked = <String>[];
      final evicted = <String>[];
      final reported = <(String?, Object)>[];
      await runFakeTime((time) async {
        final clock = time.clock(start.add(const Duration(days: 30)));
        final runner = LifecycleRunner(
          clock: clock,
          now: clock.now,
          onEvicted: (eviction) => evicted.add(eviction.entry.key),
          onLifecycleError: (failure) =>
              reported.add((failure.key, failure.error)),
        );
        runner.register(
          'b',
          StorageScope(memory),
          Lifecycle(
            maxBytes: 15,
            runInterval: const Duration(days: 365),
            canEvict: (eviction) {
              asked.add(eviction.entry.key);
              return canEvict(eviction.entry.key);
            },
          ),
        );
        for (var pass = 0; pass < passes; pass++) {
          final began = time.elapsed;
          var done = false;
          unawaited(runner.evaluate('b').whenComplete(() => done = true));
          await time.elapse(Duration.zero);
          while (!done && time.elapsed - began < const Duration(hours: 5)) {
            await time.elapse(const Duration(seconds: 1));
          }
          took.add(time.elapsed - began);
        }
        await runner.dispose();
      });
      return (took: took, asked: asked, evicted: evicted, reported: reported);
    }

    Future<bool> never() => Completer<bool>().future;

    for (final objects in [100, 1000]) {
      test('$objects objects and no answer at all: the pass stops asking after '
          'eight and takes at most 24 seconds', () async {
        final pass = await run(objects, (key) => never());
        expect(
          pass.took.single,
          lessThanOrEqualTo(const Duration(seconds: 24)),
        );
        expect(pass.asked, hasLength(8));
        expect(pass.reported, hasLength(8));
        expect([
          for (final (_, error) in pass.reported) error,
        ], everyElement(isA<TimeoutException>()));
        expect(pass.evicted, isEmpty, reason: 'what is not asked about stays');
      }, timeout: t(20));
    }

    test('when only the oldest objects get no answer, the pass after goes on '
        'behind them, and the newer ones are evicted', () async {
      for (final silent in [7, 8, 9, 20]) {
        final passes = silent ~/ 8 + 1;
        final all = await run(
          silent + 4,
          (key) => int.parse(key.substring(1)) < silent ? never() : true,
          passes: passes,
        );
        expect(all.evicted, [
          for (var i = silent; i < silent + 4; i++) 'k${'$i'.padLeft(4, '0')}',
        ], reason: '$silent without an answer, $passes passes');
        expect(
          all.took,
          everyElement(lessThanOrEqualTo(const Duration(seconds: 24))),
        );
      }
    }, timeout: t(20));

    test(
      'an answer in between starts the count again, a no as well as a yes',
      () async {
        // Seven without an answer, one no, and so on.
        final no = await run(40, (key) {
          final i = int.parse(key.substring(1));
          return i % 8 == 7 ? false : never();
        });
        expect(no.asked, hasLength(40));
        expect(no.took.single, const Duration(seconds: 35 * 3));
      },
      timeout: t(20),
    );

    test('a canEvict that throws, a TimeoutException of its own too, costs no '
        'wait and does not count', () async {
      final pass = await run(
        40,
        (key) => throw TimeoutException('the database of the app'),
      );
      expect(pass.asked, hasLength(40));
      expect(pass.reported, hasLength(40));
      expect(pass.took.single, lessThan(const Duration(seconds: 3)));
    }, timeout: t(20));
  });
}

/// How the objects named `stuck…` of a [_StuckBackend] refuse to go.
enum _Refusal { delete, head, canEvictSaysNo, canEvictThrows }

/// A bucket whose objects named `stuck…` cannot be evicted, in one way.
final class _StuckBackend extends ForwardingBackend {
  _StuckBackend(this.memory, this.refusal) : super(memory);

  final InMemoryBackend memory;
  _Refusal? refusal;

  bool stuck(String key) => key.startsWith('stuck');

  @override
  BackendCapabilities get capabilities => memory.capabilities;

  @override
  Future<ObjectInfo?> head(String key) async {
    if (refusal == _Refusal.head && stuck(key)) {
      throw ReadError(key, cause: 'its record is damaged');
    }
    return super.head(key);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    if (refusal == _Refusal.delete && stuck(key)) {
      throw WriteError(key, cause: 'another program holds it');
    }
    return super.delete(key, ifMatch: ifMatch);
  }
}

/// Objects a pass cannot delete never shield the newer ones for good.
void _stuckObjects() {
  group('Lifecycle pass: objects that cannot be deleted', () {
    /// A bucket of [stuck] stuck objects, the oldest, and [newer] newer ones, 10
    /// bytes each, with a limit of 15.
    Future<
      ({
        _StuckBackend backend,
        LifecycleRunner runner,
        List<String> evicted,
        List<String?> failed,
      })
    >
    bucket(_Refusal refusal, {required int stuck, int newer = 3}) async {
      final memory = InMemoryBackend();
      final backend = _StuckBackend(memory, refusal);
      final evicted = <String>[];
      final failed = <String?>[];
      final runner = LifecycleRunner(
        onEvicted: (eviction) => evicted.add(eviction.entry.key),
        onLifecycleError: (failure) => failed.add(failure.key),
      );
      addTearDown(runner.dispose);
      runner.register(
        'b',
        StorageScope(backend),
        Lifecycle(
          maxBytes: 15,
          runInterval: const Duration(days: 1),
          canEvict: switch (refusal) {
            _Refusal.canEvictSaysNo => (eviction) => !backend.stuck(
              eviction.entry.key,
            ),
            _Refusal.canEvictThrows =>
              (eviction) => backend.stuck(eviction.entry.key)
                  ? throw StateError('no answer')
                  : true,
            _ => null,
          },
        ),
      );
      final start = DateTime.utc(2026);
      for (var i = 0; i < stuck + newer; i++) {
        final key = i < stuck
            ? 'stuck${'$i'.padLeft(5, '0')}'
            : 'newer${i - stuck}';
        await memory.write(key, _bytes(10));
        final at = start.add(Duration(minutes: i));
        memory
          ..setLastModified(key, at)
          ..setAgedFrom(key, at);
      }
      return (
        backend: backend,
        runner: runner,
        evicted: evicted,
        failed: failed,
      );
    }

    const newer = ['newer0', 'newer1', 'newer2'];

    for (final refusal in _Refusal.values) {
      test('7, 8, 9 and 20 of them, by ${refusal.name}: the newer ones are '
          'evicted all the same', () async {
        for (final stuck in [7, 8, 9, 20]) {
          final b = await bucket(refusal, stuck: stuck);
          // A pass tries eight, and the next one goes on after them.
          for (var pass = 0; pass <= stuck ~/ 8; pass++) {
            b.failed.clear();
            await b.runner.evaluate('b');
            final store =
                refusal == _Refusal.delete || refusal == _Refusal.head;
            if (store) expect(b.failed.length, lessThanOrEqualTo(8));
          }
          expect(b.evicted, newer, reason: '$stuck stuck');
        }
      });
    }

    test('a pass that runs to its end forgets them, so one that can be deleted '
        'again goes first', () async {
      final b = await bucket(_Refusal.delete, stuck: 8);
      await b.runner.evaluate('b');
      expect(b.evicted, isEmpty);
      await b.runner.evaluate('b');
      expect(b.evicted, newer);

      b.backend.refusal = null;
      b.evicted.clear();
      await b.runner.evaluate('b');
      expect(b.evicted, [
        for (var i = 0; i < 7; i++) 'stuck0000$i',
      ], reason: 'one object of 10 bytes fits in 15');
    });

    test('a count of the bucket between two passes forgets nothing', () async {
      final b = await bucket(_Refusal.delete, stuck: 9);
      await b.runner.evaluate('b');
      expect(b.evicted, isEmpty);
      expect(await b.runner.countBytes('b'), 120);
      await b.runner.evaluate('b');
      expect(b.evicted, newer);
    });

    test('a store that refuses everything is asked eight times a pass, and what '
        'is remembered of it is bounded', () async {
      const total = RefusalRun.remembers + 80;
      final b = await bucket(_Refusal.delete, stuck: total, newer: 0);
      final tried = <String?>{};
      const passes = RefusalRun.remembers ~/ RefusalRun.stopsAt;
      for (var pass = 0; pass < passes; pass++) {
        b.failed.clear();
        await b.runner.evaluate('b');
        expect(b.failed, hasLength(RefusalRun.stopsAt), reason: 'pass $pass');
        tried.addAll(b.failed);
      }
      expect(tried, hasLength(RefusalRun.remembers), reason: 'none twice');

      // One pass more is past the bound: the list starts again from the oldest.
      b.failed.clear();
      await b.runner.evaluate('b');
      expect(tried, isNot(contains(b.failed.first)));
      b.failed.clear();
      await b.runner.evaluate('b');
      expect(b.failed.first, 'stuck00000');
    }, timeout: t(30));
  });
}

/// A backend whose stored-bytes reports are the ones a test makes.
final class _OwnReports extends ForwardingBackend {
  _OwnReports(super.inner, this._reports);

  final StoredBytesEmitter _reports;

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: _reports,
    conditions: inner.capabilities.conditions,
    encryption: inner.capabilities.encryption,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: null,
    leftovers: null,
    ageStamps: inner.capabilities.ageStamps,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );
}

/// A saved record that could not be read is never written over, and it is
/// read again at the next pass: the store, not the runner, is the failure.
void _recordLoad() {
  group('Lifecycle record: a record that did not load is never saved over', () {
    Lifecycle lifecycle() =>
        Lifecycle.cache(maxBytes: 1 << 20, order: EvictionOrder.unreadFirst);

    Future<Cellar> openOver(_Probe probe, List<Object> errors) async {
      final cellar = Cellar.withBackends(
        {'cache': probe},
        defaultBucket: 'cache',
        lifecycles: {'cache': lifecycle()},
        onLifecycleError: (failure) => errors.add(failure.error),
      );
      await cellar.open();
      return cellar;
    }

    test('a save after a failed read of the record leaves the stored record '
        'as it was', () async {
      final probe = _Probe();
      final first = await _open(probe, lifecycle());
      await first.write('k', _bytes(100));
      await first.read('k');
      await first.dispose();
      final saved = await probe.memory.read(stateKey);

      probe.stateReadsToFail = 1 << 20;
      final errors = <Object>[];
      final cellar = await openOver(probe, errors);
      await cellar.write('k2', _bytes(100));
      await cellar.read('k2');
      await cellar.dispose();

      expect(await probe.memory.read(stateKey), saved);
      expect(errors, isNotEmpty);
    });

    for (final damaged in [true, false]) {
      test('a ${damaged ? 'damaged record' : 'record that does not parse'} is '
          'replaced by the next save', () async {
        final probe = _Probe();
        await probe.memory.write(stateKey, _bytes(3));
        probe.stateDamaged = damaged;
        final errors = <Object>[];
        final cellar = await openOver(probe, errors);
        await cellar.write('k', _bytes(100));
        await cellar.read('k');
        await cellar.dispose();
        expect(await probe.memory.read(stateKey), isNot(_bytes(3)));
        expect(errors, hasLength(damaged ? 1 : 0));
      });
    }

    test('the next pass reads the record again, and a save after it that '
        'worked writes the record', () async {
      final probe = _Probe();
      final first = await _open(probe, lifecycle());
      await first.write('k', _bytes(100));
      await first.read('k');
      await first.dispose();
      final saved = await probe.memory.read(stateKey);

      probe.stateReadsToFail = 1;
      final errors = <Object>[];
      final cellar = await openOver(probe, errors);
      await cellar.write('k2', _bytes(100));
      await cellar.read('k2');
      await cellar.runLifecycle();
      await cellar.dispose();

      expect(errors, hasLength(1));
      expect(await probe.memory.read(stateKey), isNot(saved));
    });
  });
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
  // The open pass runs without holding open; a test counts it, so its walk is
  // finished before the test starts, unless the test holds it open on
  // purpose.
  if (probe.hold != null) {
    await probe.listingBegun.future.boundedStep(
      _wait,
      'the open pass begins its walk',
    );
  } else {
    await probe.passDone.future.boundedStep(_wait, 'the open pass finishes');
  }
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
    test('walks once, never with list or a listing page, and evicts the '
        'oldest', () async {
      final probe = _Probe();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 580));
      await _fill(cellar, probe, 600, 1);

      await cellar.runLifecycle();

      expect(probe.calls.where((c) => c == 'list'), isEmpty);
      expect(probe.calls.where((c) => c == 'listPage'), isEmpty);
      // The open pass (P1) walks the empty bucket once; this run walks once.
      expect(probe.calls.where((c) => c == 'walk'), hasLength(2));
      // The heads of objects: the open also looks for the encryption mark.
      expect(probe.calls.where((c) => c.startsWith('head:k')), hasLength(20));
      expect(probe.calls.where((c) => c.startsWith('delete:')), hasLength(20));
      var present = 0;
      for (var i = 0; i < 600; i++) {
        if (probe.memory.sizeOf(_key(i)) != null) present++;
      }
      expect(present, 580);
      for (var i = 0; i < 20; i++) {
        expect(await cellar.exists(_key(i)), isFalse, reason: _key(i));
      }
      expect(await cellar.exists(_key(20)), isTrue);
    });

    test('an object rewritten after the listing with a later time is not '
        'evicted on its old facts', () async {
      final probe = _Probe();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 15));
      await _fill(cellar, probe, 3, 10);
      // The rewrite gets a later time written into the store: a fact the rule
      // decided on has changed.
      probe.afterListing = () async {
        await probe.memory.write(_key(0), _bytes(10, 9));
        final written = (await probe.memory.head(_key(0)))!.lastModified;
        probe.memory.setLastModified(
          _key(0),
          written.add(const Duration(seconds: 1)),
        );
      };

      await cellar.runLifecycle();

      expect(probe.calls, isNot(contains('delete:${_key(0)}')));
      expect(await cellar.read(_key(0)), _bytes(10, 9));
    });

    test('with canEvict, an object rewritten after the question is never '
        'evicted', () async {
      final probe = _Probe();
      var asked = false;
      final cellar = await _open(
        probe,
        Lifecycle(
          maxBytes: 15,
          canEvict: (eviction) async {
            if (eviction.entry.key == _key(0) && !asked) {
              asked = true;
              await probe.memory.write(_key(0), _bytes(10, 9));
            }
            return true;
          },
        ),
      );
      await _fill(cellar, probe, 3, 10);

      await cellar.runLifecycle();

      // The probe logs an attempt before it forwards it, so the outcome is what
      // is checked: the delete on the question's etag was refused.
      expect(await cellar.read(_key(0)), _bytes(10, 9));
    });

    test('an object someone else deleted is not announced, and the total '
        'still converges', () async {
      final probe = _Probe();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 15));
      await _fill(cellar, probe, 3, 10);
      probe.afterListing = () => probe.memory.delete(_key(0));
      final announced = <String>[];
      final marker = Completer<void>();
      final sub = cellar.changes.listen((change) {
        if (change is KeyChanged) {
          if (change.key == 'barrier') {
            if (!marker.isCompleted) marker.complete();
          } else {
            announced.add(change.key);
          }
        }
      });

      await cellar.runLifecycle();
      await cellar.write('barrier', Uint8List(0));
      await marker.future.boundedStep(_wait, 'the announced changes arrive');
      await sub.cancel();

      expect(announced, [_key(1)]);
      expect(await cellar.exists(_key(2)), isTrue);
      expect(await cellar.exists(_key(1)), isFalse);
    });

    test('a listed object replaced with the same time and another size: the '
        'stored bytes the bucket knows are a fresh count', () async {
      final probe = _Probe();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 15));
      await _fill(cellar, probe, 3, 10);
      probe.afterListing = () async {
        await probe.memory.write(_key(0), _bytes(4, 9));
        probe.memory.setLastModified(_key(0), DateTime.utc(2020));
      };

      await cellar.runLifecycle();

      var fresh = 0;
      for (final key in await cellar.listKeys('')) {
        fresh += (await cellar.read(key)).length;
      }
      expect(await cellar.storedBytes(), fresh);
    });

    test('a listed object replaced with a later time before its head: not '
        'evicted, and canEvict is not asked of it', () async {
      final probe = _Probe();
      final asked = <String>[];
      final cellar = await _open(
        probe,
        Lifecycle(
          maxBytes: 15,
          canEvict: (eviction) {
            asked.add(eviction.entry.key);
            return true;
          },
        ),
      );
      await _fill(cellar, probe, 3, 10);
      probe.beforeHead = () async {
        await probe.memory.write(_key(0), _bytes(10, 9));
        probe.memory.setLastModified(_key(0), DateTime.utc(2030));
      };

      await cellar.runLifecycle();

      expect(asked, isNot(contains(_key(0))));
      expect(probe.deleted, isNot(contains(_key(0))));
      expect(await cellar.read(_key(0)), _bytes(10, 9));
    });

    test('a listed object replaced between its head and its delete: the '
        'delete is refused and the new object stays', () async {
      final probe = _Probe();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 15));
      await _fill(cellar, probe, 3, 10);
      probe.beforeDelete = () async {
        await probe.memory.write(_key(0), _bytes(10, 9));
        probe.memory.setLastModified(_key(0), DateTime.utc(2030));
      };

      await cellar.runLifecycle();

      expect(probe.deleted, isNot(contains(_key(0))));
      expect(await cellar.read(_key(0)), _bytes(10, 9));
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
      await eventLoopTurn();
      // The open pass (P1) is the only walk so far; the four calls wait behind
      // it.
      expect(probe.walksStarted, 1);

      probe.hold!.complete();
      await Future.wait(passes);
      // The open pass, then one extra pass shared by all four calls.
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
      await eventLoopTurn();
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
      await eventLoopTurn();

      expect(probe.callsAfterClose, isEmpty);
      expect(probe.calls.where((c) => c.startsWith('delete:')), isEmpty);
      var present = 0;
      for (var i = 0; i < 3; i++) {
        if (probe.memory.sizeOf(_key(i)) != null) present++;
      }
      expect(present, 3);
    });
  });
}

/// The stored bytes of the objects of [probe]: its total without the bucket's
/// state record and the encryption layer's mark, which an encrypted bucket
/// writes at its first open.
int _objectBytes(_Probe probe) =>
    probe.memory.totalBytes -
    (probe.memory.sizeOf(stateKey) ?? 0) -
    (probe.memory.sizeOf(encryptedStateKey) ?? 0);

void _storedBytes() {
  group('Lifecycle pass: maxBytes counts stored bytes', () {
    test('an encrypted object counts what the bucket holds, not what a read '
        'returns', () async {
      final probe = _Probe();
      final cellar = await _open(
        probe,
        const Lifecycle(maxBytes: 100),
        encryption: testEncryption(),
      );
      // Ten plaintext bytes are 42 stored: a tag of 16 on the one chunk and on
      // the end. The bucket's state record is not an object: it is left out of the totals.
      await _fill(cellar, probe, 3, 10);
      expect(_objectBytes(probe), 126);

      await cellar.runLifecycle();

      expect(await cellar.exists(_key(0)), isFalse);
      expect(await cellar.exists(_key(1)), isTrue);
      expect(await cellar.exists(_key(2)), isTrue);
      expect(_objectBytes(probe), 84);
    });
  });
}

/// A runner with small constants (three objects a page, four candidates)
/// over [probe], so a pass of a few dozen objects takes several walks.
int _deleteStarts(_Probe probe) =>
    probe.calls.where((call) => call.startsWith('delete:')).length;

/// Dispose stops a pass that runs: a pass is asked to stop, and the stop lands
/// within the bound.
void _stopping() {
  group('Lifecycle runner: dispose stops a running pass', () {
    test('a dispose during a long pass returns within the stop bound, and the '
        'pass starts no delete after it', () async {
      final probe = _Probe();
      for (var i = 0; i < 300; i++) {
        await probe.write('k$i', _bytes(10));
      }
      probe.slow = true;
      await runFakeTime((time) async {
        final runner = LifecycleRunner(clock: time.clock(DateTime.utc(2026)));
        runner.register(
          'cache',
          StorageScope(probe),
          Lifecycle(maxBytes: 10, runInterval: const Duration(days: 30)),
        );
        var passDone = false;
        unawaited(
          runner
              .evaluate('cache')
              .then<void>(
                (_) => passDone = true,
                onError: (Object _) => passDone = true,
              ),
        );
        await probe.yielded(15);
        expect(probe.entriesYielded, 15);
        final startsAtCall = _deleteStarts(probe);
        final startedAt = time.elapsed;
        Object? failure;
        try {
          await runner.dispose();
        } on Object catch (error) {
          failure = error;
        }
        expect(failure, isNull);
        expect(time.elapsed - startedAt, lessThan(runner.stopBound));
        expect(
          _deleteStarts(probe),
          startsAtCall,
          reason: 'a delete began after dispose was called',
        );
        expect(passDone, isTrue);
      });
    }, timeout: t(30));

    test('a pass stuck in a backend call makes dispose throw an error naming '
        'the bucket and the step, not hang', () async {
      final probe = _Probe();
      for (var i = 0; i < 3; i++) {
        await probe.write('k$i', _bytes(10));
      }
      await runFakeTime((time) async {
        probe.stuckDelete = Completer<void>();
        final runner = LifecycleRunner(clock: time.clock(DateTime.utc(2026)));
        runner.register(
          'cache',
          StorageScope(probe),
          Lifecycle(maxBytes: 10, runInterval: const Duration(days: 30)),
        );
        unawaited(
          runner.evaluate('cache').then<void>((_) {}, onError: (Object _) {}),
        );
        await probe.deleteStarted.future;
        expect(probe.deleteStarted.isCompleted, isTrue);
        Object? failure;
        unawaited(
          runner.dispose().then<void>(
            (_) {},
            onError: (Object error) => failure = error,
          ),
        );
        await time.elapse(const Duration(milliseconds: 4999));
        expect(failure, isNull);
        await time.elapse(const Duration(milliseconds: 1));
        expect(
          failure,
          isA<LifecycleStopTimeoutError>()
              .having((error) => error.bucket, 'bucket', 'cache')
              .having((error) => error.step, 'step', contains('evicting'))
              .having(
                (error) => error.bound,
                'bound',
                const Duration(seconds: 5),
              ),
        );
      });
    }, timeout: t(30));

    test(
      'the stop bound is the runner\'s argument: a runner given a short bound '
      'stops waiting for a stuck pass at that bound',
      () async {
        final probe = _Probe();
        for (var i = 0; i < 3; i++) {
          await probe.write('k$i', _bytes(10));
        }
        await runFakeTime((time) async {
          probe.stuckDelete = Completer<void>();
          final runner = LifecycleRunner(
            clock: time.clock(DateTime.utc(2026)),
            stopBound: const Duration(milliseconds: 200),
          );
          runner.register(
            'cache',
            StorageScope(probe),
            Lifecycle(maxBytes: 10, runInterval: const Duration(days: 30)),
          );
          unawaited(
            runner.evaluate('cache').then<void>((_) {}, onError: (Object _) {}),
          );
          await probe.deleteStarted.future;
          expect(probe.deleteStarted.isCompleted, isTrue);
          final startedAt = time.elapsed;
          Object? failure;
          unawaited(
            runner.dispose().then<void>(
              (_) {},
              onError: (Object error) => failure = error,
            ),
          );
          await time.elapse(const Duration(milliseconds: 199));
          expect(failure, isNull);
          await time.elapse(const Duration(milliseconds: 1));
          expect(
            failure,
            isA<LifecycleStopTimeoutError>().having(
              (error) => error.bound,
              'bound',
              const Duration(milliseconds: 200),
            ),
          );
          expect(
            time.elapsed - startedAt,
            lessThan(const Duration(seconds: 3)),
          );
        });
      },
      timeout: t(30),
    );
  });
}

void _clockMoves() {
  group('Lifecycle age and a clock that moves', () {
    test('a clock set ten years forward, three passes that are not the timer '
        'pass within a second, then the clock back: nothing under maxAge is '
        'gone', () async {
      final probe = _Probe();
      final real = DateTime.now().toUtc();
      var clock = real;
      final runner = LifecycleRunner(now: () => clock);
      addTearDown(runner.dispose);
      runner.register(
        'cache',
        StorageScope(probe),
        Lifecycle(
          maxAge: const Duration(days: 7),
          runInterval: const Duration(days: 1),
        ),
      );
      await probe.write('old', _bytes(10));
      await probe.write('fresh', _bytes(10));
      probe.memory.setLastModified(
        'old',
        real.subtract(const Duration(days: 1)),
      );
      probe.memory.setLastModified('fresh', real);
      // The bucket's first pass saves the stamp at the real time.
      await runner.evaluate('cache');

      clock = real.add(const Duration(days: 3650));
      await runner.evaluate('cache');
      await runner.evaluate('cache');
      await runner.evaluate('cache');
      clock = real;

      expect(
        await StorageScope(probe).listKeys(''),
        ['fresh', 'old'],
        reason:
            'the stamp moved with the clock: every object aged by ten years',
      );
    });

    test('an age rule evicts a replaced object still dated before the cutoff '
        '(clock set back, pinned)', () async {
      final probe = _Probe();
      final real = DateTime.now().toUtc();
      final lifecycle = Lifecycle(
        maxAge: const Duration(days: 7),
        runInterval: const Duration(days: 1),
      );
      final first = LifecycleRunner(now: () => real);
      first.register('cache', StorageScope(probe), lifecycle);
      await probe.write('a', _bytes(10));
      await probe.write('b', _bytes(10));
      // Dated 2020 by a clock that was wrong: the store's own dates say so.
      probe.memory.setLastModified('a', DateTime.utc(2020));
      probe.memory.setLastModified('b', DateTime.utc(2020));
      // The first run only saves the clock (P2), and its record keeps it.
      await first.evaluate('cache');
      await first.dispose();

      final second = LifecycleRunner(now: () => real);
      addTearDown(second.dispose);
      second.register('cache', StorageScope(probe), lifecycle);
      // The replacement lands after the walk listed 'a' and before its head is
      // read, and is dated before the cutoff too.
      probe.beforeHead = () async {
        await probe.memory.write('a', _bytes(10, 9));
        probe.memory.setLastModified('a', DateTime.utc(2020));
      };
      await second.loadStates();
      await second.passesIdle;

      expect(probe.deleted, contains('a'));
      expect(
        await probe.exists('a'),
        isFalse,
        reason: 'the replacement dated before the cutoff goes on its own etag',
      );
    });
  });
}

class _Rig {
  _Rig(this.probe, Lifecycle lifecycle) {
    runner = LifecycleRunner(
      maxCandidates: 4,
      onLifecycleError: (failure) => errors.add(failure.key),
      onEvicted: (eviction) => announced.add(eviction.entry.key),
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
      // One call a walk, and no listing page at all.
      expect(rig.probe.calls.where((c) => c == 'walk'), hasLength(7));
      expect(rig.probe.calls.where((c) => c == 'listPage'), isEmpty);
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
          canEvict: (eviction) async =>
              eviction.entry.key.compareTo(_key(4)) >= 0,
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
  });
}

void _steering() {
  group('Lifecycle callbacks', () {
    test(
      'an object whose head fails before canEvict is asked costs itself: it '
      'is reported once with its key and skipped, and the rest are evicted',
      () async {
        final errors = <(String, String?, Object)>[];
        final asked = <String>[];
        final probe = _Probe();
        final cellar = Cellar.withBackends(
          {'cache': probe},
          defaultBucket: 'cache',
          lifecycles: {
            'cache': Lifecycle(
              maxBytes: 15,
              runInterval: const Duration(days: 1),
              canEvict: (eviction) {
                asked.add(eviction.entry.key);
                return true;
              },
            ),
          },
          onLifecycleError: (failure) =>
              errors.add((failure.bucket, failure.key, failure.error)),
        );
        addTearDown(cellar.dispose);
        await cellar.open();
        await probe.passDone.future.boundedStep(
          _wait,
          'the open pass finishes',
        );
        final now = DateTime.now().toUtc();
        for (final (i, key) in ['a', 'b', 'c', 'd'].indexed) {
          await cellar.write(key, _bytes(10));
          probe.memory.setLastModified(
            key,
            now.subtract(Duration(hours: 9 - i)),
          );
        }
        probe.failingHeads['a'] = ReadError(
          'a',
          cause: 'its record is damaged',
        );

        await cellar.runLifecycle();

        expect(errors, hasLength(1));
        expect(errors.single.$1, 'cache');
        expect(errors.single.$2, 'a');
        expect(errors.single.$3, isA<ReadError>());
        expect(asked, isNot(contains('a')));
        // 40 bytes, 10 of them stuck: the oldest others go until 15 fit.
        expect(probe.deleted, ['b', 'c', 'd']);

        // A store this build may not use still ends the pass.
        probe.failingHeads['a'] = IncompatibleStoreError(
          key: 'a',
          found: 3,
          opensOldest: 1,
          opensNewest: 2,
        );
        await expectLater(
          cellar.runLifecycle(),
          throwsA(isA<IncompatibleStoreError>()),
        );
      },
    );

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
          onEvicted: (eviction) => events.add(
            '${eviction.bucket} ${eviction.entry.key} ${eviction.entry.storedBytes} ${eviction.reason}',
          ),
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
      final marker = Completer<void>();
      final sub = cellar.changes.listen((change) {
        if (change is KeyChanged) {
          if (change.key == 'barrier') {
            if (!marker.isCompleted) marker.complete();
          } else {
            changed.add(change.key);
          }
        }
      });

      await cellar.runLifecycle();
      expect(await cellar.shrinkTo(0), 0);
      await cellar.write('barrier', Uint8List(0));
      await marker.future.boundedStep(_wait, 'the announced changes arrive');
      await sub.cancel();

      // `a` is old, but the run that first sees it has no earlier observation
      // to age against (P2): it goes for maxBytes, and by age in the next run.
      expect(events, [
        'cache a 10 EvictionReason.maxBytes',
        'cache b 10 EvictionReason.maxBytes',
        'cache c 10 EvictionReason.maxBytes',
        'cache d 10 EvictionReason.shrinkTo',
      ]);
      expect(changed, ['a', 'b', 'c', 'd']);
    });

    test(
      'canEvict hears the bucket and the reason, as onEvicted does',
      () async {
        final asked = <(String, String, EvictionReason)>[];
        final probe = _Probe();
        final lifecycle = Lifecycle(
          maxAge: const Duration(days: 7),
          maxBytes: 15,
          runInterval: const Duration(days: 1),
          canEvict: (eviction) {
            asked.add((eviction.bucket, eviction.entry.key, eviction.reason));
            return true;
          },
        );
        final now = DateTime.now().toUtc();
        await probe.write('old', _bytes(10));
        probe.memory.setLastModified(
          'old',
          now.subtract(const Duration(days: 30)),
        );
        // The first run only looks; the second may delete by age.
        final first = await _open(probe, Lifecycle(maxAge: lifecycle.maxAge));
        await first.dispose();
        final cellar = await _open(probe, lifecycle);
        await cellar.runLifecycle();
        expect(asked, [('cache', 'old', EvictionReason.maxAge)]);

        asked.clear();
        await cellar.write('a', _bytes(10));
        await cellar.write('b', _bytes(10));
        probe.memory.setLastModified(
          'a',
          now.subtract(const Duration(hours: 2)),
        );
        await cellar.runLifecycle();
        expect(asked.first, ('cache', 'a', EvictionReason.maxBytes));

        asked.clear();
        await cellar.shrinkTo(0);
        expect(asked, [('cache', 'b', EvictionReason.shrinkTo)]);
      },
    );

    test('a failure carries the error and the stack trace of the throw, and '
        'prints where and what', () async {
      final failures = <LifecycleFailure>[];
      final place = StackTrace.fromString('the place of the throw');
      final probe = _Probe();
      final cellar = Cellar.withBackends(
        {'cache': probe},
        defaultBucket: 'cache',
        lifecycles: {
          'cache': Lifecycle(
            maxBytes: 5,
            canEvict: (_) =>
                Error.throwWithStackTrace(StateError('refused'), place),
          ),
        },
        onLifecycleError: failures.add,
        trustedNow: () async =>
            Error.throwWithStackTrace(StateError('no time'), place),
      );
      await cellar.open();
      addTearDown(cellar.dispose);
      await cellar.write('a', _bytes(10));
      failures.clear();
      await cellar.runLifecycle();
      expect(
        {for (final failure in failures) '$failure'},
        {
          'LifecycleFailure(cache): Bad state: no time',
          'LifecycleFailure(cache/a): Bad state: refused',
        },
      );
      for (final failure in failures) {
        expect('${failure.stackTrace}', contains('the place of the throw'));
      }
    });

    test('an onEvicted that throws goes to the zone once, and the pass goes '
        'on', () async {
      final errors = <(String, String?)>[];
      final heard = <Object>[];
      final probe = _Probe();
      final cellar = Cellar.withBackends(
        {'cache': probe},
        defaultBucket: 'cache',
        lifecycles: {
          'cache': Lifecycle(
            maxBytes: 15,
            onEvicted: (_) => throw StateError('no'),
          ),
        },
        onLifecycleError: (failure) =>
            errors.add((failure.bucket, failure.key)),
      );
      // Open starts a pass of its own, in the zone that opens the cellar, so
      // the guard covers the open as well as the run.
      await runZonedGuarded(
        () => cellar.open(),
        (error, stack) => heard.add(error),
      );
      addTearDown(cellar.dispose);
      await _fill(cellar, probe, 3, 10);
      final changed = <String>[];
      final marker = Completer<void>();
      final sub = cellar.changes.listen((change) {
        if (change is KeyChanged) {
          if (change.key == 'barrier') {
            if (!marker.isCompleted) marker.complete();
          } else {
            changed.add(change.key);
          }
        }
      });

      await runZonedGuarded(
        () => cellar.runLifecycle(),
        (error, stack) => heard.add(error),
      );
      await cellar.write('barrier', Uint8List(0));
      await marker.future.boundedStep(_wait, 'the announced changes arrive');
      await sub.cancel();

      expect(errors, isEmpty);
      expect(heard, hasLength(2));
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
              canEvict: (eviction) {
                asked.add(eviction.entry.key);
                return true;
              },
              onEvicted: (eviction) => evicted.add(eviction.entry.key),
            ),
          },
        );
        await cellar.open();
        addTearDown(cellar.dispose);
        await _fill(cellar, probe, 3, 10, prefix: 'user/u1/');
        final changed = <String>[];
        final marker = Completer<void>();
        final sub = cellar.changes.listen((change) {
          if (change is KeyChanged) {
            if (change.key == 'barrier') {
              if (!marker.isCompleted) marker.complete();
            } else {
              changed.add(change.key);
            }
          }
        });

        await cellar.runLifecycle();
        await cellar.write('barrier', Uint8List(0));
        await marker.future.boundedStep(_wait, 'the announced changes arrive');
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
      await eventLoopTurn();
      expect(firstDone, isFalse);
      expect(secondDone, isFalse);

      probe.hold!.complete();
      await Future.wait([first, second]);
      // The open pass (P1) runs first; both callers share the one extra pass.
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
        Lifecycle(
          maxBytes: 1000,
          canEvict: (eviction) => eviction.entry.key != _key(1),
        ),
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
    'PartStoreBackend over MemoryPartStore': partStoreBackend,
  };
  group('Lifecycle pass: over every stack', () {
    for (final stack in stacks.entries) {
      test('${stack.key}: a pass removes what the walk lists', () async {
        final errors = <String?>[];
        final cellar = Cellar.withBackends(
          {'cache': stack.value()},
          defaultBucket: 'cache',
          lifecycles: {'cache': const Lifecycle(maxBytes: 1 << 20)},
          onLifecycleError: (failure) => errors.add(failure.key),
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
        encryption: testEncryption(),
        onLifecycleError: (failure) => errors.add(failure.key),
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

  /// The walks started so far.
  int walkCalls = 0;

  /// Callbacks by the number of the entry (1 is the first of a walk) after
  /// which they run once, when the runner has taken that entry.
  final Map<int, Future<void> Function()> afterEntry = {};

  int _entry = 0;

  late final _CountingReporter reporter = _CountingReporter(
    inner.capabilities.storedBytes!,
  );

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: null,
    mover: inner.capabilities.mover,
    storedBytes: reporter,
    conditions: inner.capabilities.conditions,
    encryption: inner.capabilities.encryption,
    otherWriters: inner.capabilities.otherWriters,
    verifier: null,
    materializer: inner.capabilities.materializer,
    persistence: inner.capabilities.persistence,
    leftovers: inner.capabilities.leftovers,
    ageStamps: inner.capabilities.ageStamps,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    walkCalls++;
    _entry = 0;
    await for (final entry in super.walk(prefix, withInfo: withInfo)) {
      yield entry;
      _entry++;
      final act = afterEntry.remove(_entry);
      if (act != null) await act();
    }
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

/// A part store whose record write can pause in the gap after the record is
/// visible and before its call returns, and can take a few turns.
final class _SlowPartStore extends ForwardingPartStore {
  _SlowPartStore() : super.memory(maxValueBytes: 64 * 1024);

  Future<void> Function()? inGap;
  int turns = 3;

  @override
  Future<String?> writeRecord(
    String key,
    Uint8List value, {
    String? ifMatch,
    bool ifAbsent = false,
  }) async {
    final rev = await super.writeRecord(
      key,
      value,
      ifMatch: ifMatch,
      ifAbsent: ifAbsent,
    );
    final hook = inGap;
    if (hook != null) {
      inGap = null;
      await hook();
    }
    for (var i = 0; i < turns; i++) {
      await eventLoopTurn();
    }
    return rev;
  }

  @override
  Future<void> deleteRecord(String key, {String? ifMatch}) async {
    await super.deleteRecord(key, ifMatch: ifMatch);
    final hook = inGap;
    if (hook != null) {
      inGap = null;
      await hook();
    }
    for (var i = 0; i < turns; i++) {
      await eventLoopTurn();
    }
  }
}

/// A runner registered over a bucket of [_PageHook] and a scope with a key
/// prefix, closed after the test.
final class _KnownRig {
  /// With [slow], the bucket is a part-store engine over a [_SlowPartStore],
  /// whose reports come a few turns after its records are visible.
  _KnownRig({this.maxTouched = 1024, Lifecycle? lifecycle, bool slow = false})
    : memory = InMemoryBackend(),
      _lifecycle =
          lifecycle ??
          const Lifecycle(maxBytes: 1 << 30, runInterval: Duration(days: 30)) {
    if (slow) {
      final store = _SlowPartStore();
      backing = store;
      hook = _PageHook(PartStoreBackend(store: store, partSize: 64));
    } else {
      hook = _PageHook(memory);
    }
    scope = StorageScope(hook, keyPrefix: 'p');
    runner = _newRunner();
    addTearDown(() => runner.dispose());
  }

  final InMemoryBackend memory;
  _SlowPartStore? backing;
  late final _PageHook hook;
  late final StorageScope scope;
  late LifecycleRunner runner;
  final int maxTouched;
  final Lifecycle _lifecycle;

  LifecycleRunner _newRunner() {
    final fresh = LifecycleRunner(maxTouched: maxTouched);
    fresh.register('b', scope, _lifecycle);
    return fresh;
  }

  /// Starts a second run over the same store: the first run's runner is
  /// disposed, which saves its record, and a new runner loads that record. Its
  /// open pass is the run's first observation of the clock, and it finishes
  /// before this returns.
  Future<void> reopen() async {
    await runner.dispose();
    runner = _newRunner();
    await runner.loadStates();
    await runner.passesIdle;
  }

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

  Future<void> pass() => runner
      .evaluate('b')
      .boundedStep(const Duration(seconds: 10), 'the evaluation finishes');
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
      final listed = rig.hook.walkCalls;

      await rig.scope.write('k000', _bytes(33));
      await rig.scope.write('new', _bytes(5));
      await rig.scope.delete('k001');
      await rig.scope.copy('k002', 'copy');
      await rig.scope.move('k003', 'moved');
      await rig.scope.move('k004', 'k005');
      await rig.scope.replaceMetadata('k006', metadata: const {'a': 'b'});
      final counted = rig.hook.walkCalls - listed;
      expect(rig.known, await rig.walk());
      expect(counted, 0, reason: 'no listing was asked for the total');

      await rig.scope.deletePrefix('k00');
      expect(rig.known, isNull);
      await rig.pass();
      expect(rig.known, await rig.walk());
    });

    test('a report that takes the count below zero proves it wrong: it is not '
        'known, and the record that is saved can be read', () async {
      final memory = InMemoryBackend();
      final reports = StoredBytesEmitter();
      final scope = StorageScope(_OwnReports(memory, reports));
      const lifecycle = Lifecycle(
        maxAge: Duration(days: 7),
        runInterval: Duration(days: 1),
      );
      final runner = LifecycleRunner();
      runner.register('b', scope, lifecycle);
      await runner.loadStates();
      await runner.passesIdle;
      memory.plant('own', _bytes(100));
      await runner.evaluate('b');
      expect(runner.estimatedBytes('b'), 100);

      // Another instance wrote 500 bytes, which this one was not told of, and
      // then this one deletes them.
      reports
        ..changing('theirs', before: 500)
        ..changed('theirs', before: 500, after: 0);
      expect(runner.estimatedBytes('b'), isNull);

      await runner.dispose();
      final saved = BucketState.parse(await memory.read(stateKey));
      expect(saved, isNotNull, reason: 'the record is still readable');
      expect(saved!.estimate, isNull);
      expect(saved.lastPassAt, isNotNull, reason: 'what else it held is kept');
    });

    test('a record never holds a negative count', () {
      final state = BucketState(
        bits: 0,
        current: Uint8List(0),
        previous: Uint8List(0),
        turnBytes: 0,
        estimate: -400,
        objects: null,
        lastPassAt: DateTime.utc(2026, 12, 16),
      );
      final read = BucketState.parse(state.toBytes());
      expect(read, isNotNull);
      expect(read!.estimate, isNull);
      expect(read.lastPassAt, DateTime.utc(2026, 12, 16));
    });

    test('over a stack that reports nothing it is never known', () async {
      final memory = InMemoryBackend();
      final runner = LifecycleRunner();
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
      // The first run saves the stamp and ages nothing (no earlier observation);
      // the second run's open pass is the observation that ages the old ones.
      await rig.pass();
      await rig.reopen();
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
        // The first run saves the stamp and ages nothing; the second run's
        // open pass is the observation that ages the ten old objects.
        await rig.pass();
        await rig.reopen();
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
          rig.hook.afterEntry[key] = () => value(rig);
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
            rig.hook.afterEntry[page] = () => rig.scope.delete(key);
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
        Future<void> clear(_KnownRig r) => r.scope.deletePrefix('k00');
        final without = await run({1: clear}, first: false);
        expect(without.known, isNull);
        final with_ = await run({1: clear});
        expect(with_.known, isNull);
      });
    });

    test('close during a walk leaves no listener behind', () async {
      final rig = _KnownRig();
      await rig.fill(8, 10);
      final release = Completer<void>();
      final reached = Completer<void>();
      rig.hook.afterEntry[1] = () async {
        reached.complete();
        await release.future;
      };
      expect(rig.hook.reporter.attached, 1);
      final pass = rig.runner.evaluate('b');
      await reached.future.boundedStep(
        const Duration(seconds: 10),
        'the held call reaches its hold',
      );
      final closing = rig.runner.dispose();
      release.complete();
      await closing.boundedStep(
        const Duration(seconds: 10),
        'the close finishes',
      );
      await pass.boundedStep(const Duration(seconds: 10), 'the pass finishes');
      expect(rig.hook.reporter.attached, 0);
      await rig.scope.write('late', _bytes(5));
      expect(rig.known, isNull);
    });
  });
}

void _timer() {
  group('Lifecycle runner: a bucket with no rules', () {
    test('has no timer, and a use of it after an hour sweeps once', () async {
      await runFakeTime((time) async {
        final backend = _SweepCount(InMemoryBackend());
        final scope = StorageScope(backend);
        final runner = LifecycleRunner(clock: time.clock(DateTime.utc(2026)))
          ..register('plain', scope, null);
        expect(time.pendingTimers, isEmpty);

        await scope.write('a', _bytes(1));
        await time.elapse(const Duration(minutes: 59));
        await scope.write('a', _bytes(2));
        runner.noteRead('plain', 'a');
        await time.elapse(Duration.zero);
        expect(backend.sweeps, 0, reason: 'the hour has not passed');

        await time.elapse(const Duration(minutes: 1));
        expect(backend.sweeps, 0, reason: 'nothing used the bucket');
        runner.noteRead('plain', 'a');
        await scope.write('a', _bytes(3));
        await time.elapse(Duration.zero);
        expect(backend.sweeps, 1);

        await time.elapse(const Duration(hours: 1));
        await scope.write('a', _bytes(4));
        await time.elapse(Duration.zero);
        expect(backend.sweeps, 2, reason: 'a write asks too');
        expect(time.pendingTimers, isEmpty);
        await runner.dispose();
      });
    });
  });

  group('Lifecycle runner: the timer', () {
    test('a sweep that outlasts the interval is not started again beside '
        'itself, and holds no pass', () async {
      await runFakeTime((time) async {
        final backend = _SweepCount(InMemoryBackend())
          ..held = Completer<void>();
        final scope = StorageScope(backend);
        final runner = LifecycleRunner(clock: time.clock(DateTime.utc(2026)))
          ..register(
            'cache',
            scope,
            const Lifecycle(
              maxBytes: 10,
              runInterval: Duration(milliseconds: 20),
            ),
          );
        await time.elapse(const Duration(milliseconds: 100));
        expect(backend.sweeps, 1, reason: 'the first one still runs');

        await scope.write('old', _bytes(10));
        await time.elapse(const Duration(milliseconds: 20));
        await scope.write('new', _bytes(10));
        await time.elapse(const Duration(milliseconds: 20));
        expect(await scope.listKeys(''), ['new']);

        backend.held!.complete();
        backend.held = null;
        await time.elapse(const Duration(milliseconds: 20));
        expect(backend.sweeps, 2, reason: 'the next tick sweeps again');
        await runner.dispose();
      });
    });

    test('a tick whose listing fails reports the bucket with no key, and a '
        'later tick completes a pass', () async {
      await runFakeTime((time) async {
        final memory = InMemoryBackend();
        await memory.write('a', _bytes(10));
        await memory.write('b', _bytes(10));
        final backend = _FirstListingFails(memory);
        final errors = <(String, String?)>[];
        var evicted = false;
        final runner = LifecycleRunner(
          clock: time.clock(DateTime.utc(2026)),
          onLifecycleError: (failure) =>
              errors.add((failure.bucket, failure.key)),
          onEvicted: (_) => evicted = true,
        );

        runner.register(
          'cache',
          StorageScope(backend),
          const Lifecycle(
            maxBytes: 10,
            runInterval: Duration(milliseconds: 20),
          ),
        );

        await time.elapse(const Duration(milliseconds: 20));
        expect(errors, [('cache', null)]);
        expect(evicted, isFalse);
        await time.elapse(const Duration(milliseconds: 20));
        expect(evicted, isTrue);
        expect(await memory.list(''), hasLength(1));
        await runner.dispose();
      });
    });

    test('a 30-day interval runs no pass within 300 ms', () async {
      await runFakeTime((time) async {
        final memory = InMemoryBackend();
        await memory.write('a', _bytes(10));
        await memory.write('b', _bytes(10));
        var evictions = 0;
        final runner = LifecycleRunner(
          clock: time.clock(DateTime.utc(2026)),
          onEvicted: (_) => evictions++,
        );

        runner.register(
          'cache',
          StorageScope(memory),
          const Lifecycle(maxBytes: 10, runInterval: Duration(days: 30)),
        );
        await time.elapse(const Duration(milliseconds: 300));

        expect(evictions, 0);
        expect(await memory.list(''), hasLength(2));
        expect(runner.currentInterval, const Duration(days: 30));
        await runner.dispose();
      });
    });

    test('a pass runs when the whole interval has passed, in steps', () async {
      await runFakeTime((time) async {
        final memory = InMemoryBackend();
        await memory.write('a', _bytes(10));
        await memory.write('b', _bytes(10));
        var evicted = false;
        final runner = LifecycleRunner(
          clock: time.clock(DateTime.utc(2026)),
          timerStep: const Duration(milliseconds: 20),
          onEvicted: (_) => evicted = true,
        );

        runner.register(
          'cache',
          StorageScope(memory),
          const Lifecycle(
            maxBytes: 10,
            runInterval: Duration(milliseconds: 70),
          ),
        );
        await time.elapse(const Duration(milliseconds: 69));
        expect(evicted, isFalse, reason: 'not before three steps');
        await time.elapse(const Duration(milliseconds: 1));
        expect(evicted, isTrue);
        expect(time.elapsed, const Duration(milliseconds: 70));
        expect(runner.currentInterval, const Duration(milliseconds: 70));
        await runner.dispose();
      });
    });
  });
}

/// A backend that counts the sweeps of its leftovers.
final class _SweepCount extends ForwardingBackend implements LeftoverSweeper {
  _SweepCount(super.inner);

  int sweeps = 0;

  /// Holds every sweep that starts until it completes; null holds none.
  Completer<void>? held;

  @override
  Future<void> sweep({DateTime? deletionNow}) async {
    sweeps++;
    await held?.future;
  }

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: inner.capabilities.storedBytes,
    conditions: inner.capabilities.conditions,
    encryption: inner.capabilities.encryption,
    otherWriters: null,
    verifier: null,
    materializer: inner.capabilities.materializer,
    persistence: null,
    leftovers: this,
    ageStamps: null,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );
}

/// A backend whose first listing fails.
final class _FirstListingFails extends ForwardingBackend {
  _FirstListingFails(super.inner);

  bool _failed = false;

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    if (!_failed) {
      _failed = true;
      throw StateError('listing is down');
    }
    return super.walk(prefix, withInfo: withInfo);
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
  rig.hook.afterEntry[1] = () async {
    rig.backing!.inGap = () async {
      visible.complete();
      await release.future;
    };
    running = change();
    await visible.future.boundedStep(
      const Duration(seconds: 10),
      'the write is visible',
    );
  };
  if (releaseInWalk) {
    // A chunk layer pages by records, an object of 10 bytes being two of
    // them: the walk has seven pages, and the key under change is met by the
    // fifth at the latest.
    rig.hook.afterEntry[6] = () async {
      release.complete();
      await running.boundedStep(
        const Duration(seconds: 10),
        'the running pass finishes',
      );
    };
  }
  return () async {
    if (!release.isCompleted) release.complete();
    await running.boundedStep(
      const Duration(seconds: 10),
      'the running pass finishes',
    );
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
        await visible.future.boundedStep(
          const Duration(seconds: 10),
          'the write is visible',
        );

        await rig.pass();
        release.complete();
        await write.boundedStep(
          const Duration(seconds: 10),
          'the write finishes',
        );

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

  /// Callbacks by the number of the entry (1 is the first of a walk) after
  /// which they run once, when the runner has taken that entry.
  final Map<int, Future<void> Function()> afterEntry = {};

  int _entry = 0;

  void _call(String call) {
    if (closed) callsAfterClose.add(call);
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    _call('walk');
    listings++;
    walks++;
    _entry = 0;
    if (failWalks > 0) {
      failWalks--;
      throw StateError('listing is down');
    }
    final waiting = hold;
    if (waiting != null) {
      final signal = held;
      if (signal != null && !signal.isCompleted) signal.complete();
      await waiting.future;
    }
    await for (final entry in super.walk(prefix, withInfo: withInfo)) {
      yield entry;
      _entry++;
      final act = afterEntry.remove(_entry);
      if (act != null) await act();
    }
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
  _EnforceRig(this.lifecycle, {int maxCandidates = 8192, String? keyPrefix})
    : store = _Store() {
    scope = StorageScope(store, keyPrefix: keyPrefix);
    runner = LifecycleRunner(
      maxCandidates: maxCandidates,
      onLifecycleError: (failure) => errors.add(failure.key),
      onEvicted: (eviction) => _evictedEntry(eviction.entry.key),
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

  Completer<void>? _evictedWaiter;
  int _evictedTarget = 0;

  /// Completes when at least [count] objects have been evicted.
  Future<void> evictedAtLeast(int count) {
    if (evicted.length >= count) return Future<void>.value();
    _evictedTarget = count;
    return (_evictedWaiter ??= Completer<void>()).future;
  }

  void _evictedEntry(String key) {
    evicted.add(key);
    final waiter = _evictedWaiter;
    if (waiter != null && evicted.length >= _evictedTarget) {
      _evictedWaiter = null;
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  void start() => runner.register('cache', scope, lifecycle);

  /// Writes the object named `_key(i)` of [size] bytes through the scope.
  Future<void> write(int i, [int size = 10]) =>
      scope.write(_key(i), _bytes(size));

  /// Completes when no pass runs or is asked for.
  Future<void> idle() => runner.idle.boundedStep(_wait, 'the runner goes idle');

  /// The bytes of the bucket's objects the store holds, as a listing would add
  /// them up: the record that the runner keeps beside them is not an object.
  int get stored =>
      store.memory.totalBytes -
      (store.memory.sizeOf(stateKey) ?? 0) -
      (store.memory.sizeOf(encryptedStateKey) ?? 0);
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
      await rig.store.held!.future.boundedStep(
        _wait,
        'the held call of the store completes',
      );
      expect(rig.store.walks, 2);
      await Future.wait([for (var i = 100; i < 120; i++) rig.write(i, 1)])
          .boundedStep(_wait, 'every concurrent call finishes');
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
      )..start();
      for (var i = 0; i < 10; i++) {
        await rig.write(i);
        await rig.idle();
      }
      expect(rig.store.walks, 1);
      // The pass for the write below needs 20 bytes; the write that lands
      // during its walk makes it 30, and the pass ends at the limit.
      rig.store.afterEntry[1] = () => rig.write(100);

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
        await eventLoopTurn();
        expect(called, isFalse);

        rig.store.hold!.complete();
        await call.boundedStep(_wait, 'the call finishes');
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
      );
      for (var i = 0; i < 10; i++) {
        await rig.store.memory.write(_key(i), _bytes(10));
      }
      rig.start();
      // The first page is read, then a key not yet reached is deleted.
      rig.store.afterEntry[1] = () => rig.store.memory.delete(_key(9));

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
      await rig.store.held!.future.boundedStep(
        _wait,
        'the held call of the store completes',
      );

      var closeDone = false;
      final closing = rig.runner.dispose().then((_) => closeDone = true);
      await eventLoopTurn();
      expect(closeDone, isFalse);

      rig.store.hold!.complete();
      await closing.boundedStep(_wait, 'the close finishes');
      rig.store.closed = true;
      await rig.write(1, 200);
      await eventLoopTurn();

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
        expect(
          await rig.runner
              .countBytes('cache')
              .boundedStep(_wait, 'the byte count finishes'),
          4000,
        );
        expect(rig.store.walks, 1);

        await rig.runner
            .evaluate('cache')
            .boundedStep(_wait, 'the evaluation finishes');

        expect(rig.store.walks, 2, reason: 'one walk for the whole pass');
        expect(rig.store.deleted, oldest300);
        expect(rig.stored, 1000);
        expect(rig.runner.largestCandidateSet, inInclusiveRange(300, 301));
      },
    );

    test('with a small candidate count the same pass takes several walks and '
        'ends in the same state', () async {
      final rig = await bucket(maxCandidates: 50);
      await rig.runner
          .countBytes('cache')
          .boundedStep(_wait, 'the byte count finishes');

      await rig.runner
          .evaluate('cache')
          .boundedStep(_wait, 'the evaluation finishes');

      expect(rig.store.walks, 1 + 6);
      expect(rig.store.deleted, oldest300);
      expect(rig.stored, 1000);
      expect(rig.runner.largestCandidateSet, 50);
    });

    test('the first pass after open has no size to go by: the count bound '
        'only', () async {
      final rig = await bucket();

      await rig.runner
          .evaluate('cache')
          .boundedStep(_wait, 'the evaluation finishes');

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
      await rig.runner
          .countBytes('cache')
          .boundedStep(_wait, 'the byte count finishes');
      rig.store.failingDeletes.add(_key(0));

      await rig.runner
          .evaluate('cache')
          .boundedStep(_wait, 'the evaluation finishes');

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
      await to.runner
          .evaluate('cache')
          .boundedStep(_wait, 'the evaluation finishes');
      expect(to.stored, 100);
      expect(to.store.deleted, [for (var i = 0; i < 30; i++) _key(i)]);
      expect(
        await to.runner
            .shrinkTo('cache', 60)
            .boundedStep(_wait, 'the shrink to the limit finishes'),
        60,
      );

      final plain = _EnforceRig(
        const Lifecycle(maxBytes: 150, runInterval: interval),
      );
      await _plantOld(plain, 40);
      plain.start();
      await plain.runner
          .evaluate('cache')
          .boundedStep(_wait, 'the evaluation finishes');
      expect(plain.stored, 150);
    });

    test('shrinkTo keeps its own target', () async {
      final rig = _EnforceRig(
        const Lifecycle(maxBytes: 150, evictTo: 100, runInterval: interval),
      );
      await _plantOld(rig, 40);
      rig.start();

      expect(
        await rig.runner
            .shrinkTo('cache', 130)
            .boundedStep(_wait, 'the shrink to the limit finishes'),
        130,
      );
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

      await rig
          .evictedAtLeast(30)
          .boundedStep(_wait, 'the timer pass has evicted 30 objects');

      expect(rig.evicted, [for (var i = 0; i < 30; i++) _key(i)]);
      expect(rig.stored, 100);
    });
  });
}

/// A clock that stands still: the wall time and the monotonic reading never
/// move, so every write of a run falls in one clock step.
final class _FrozenClock implements Clock {
  _FrozenClock(this.wall);

  final DateTime wall;

  @override
  DateTime now() => wall;

  @override
  Duration monotonic() => Duration.zero;
}

/// An in-memory store that counts the age stamps a pass writes to it.
final class _CountingStamps extends InMemoryBackend {
  int stamps = 0;

  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) {
    stamps++;
    return super.stamp(key, agedFrom: agedFrom, ifMatch: ifMatch);
  }
}

void _tie() {
  group('Lifecycle pass: objects written in one clock step', () {
    final frozen = _FrozenClock(DateTime.utc(2030, 1, 1));

    LifecycleRunner runnerOn(
      StorageScope scope,
      Lifecycle? lifecycle, {
      Future<DateTime?> Function()? trustedNow,
    }) {
      final runner = LifecycleRunner(clock: frozen, trustedNow: trustedNow);
      runner.register('cache', scope, lifecycle);
      addTearDown(runner.dispose);
      return runner;
    }

    test('a second stamp in one clock step is later than the first', () {
      final time = BelievedTime(
        trustedSource: null,
        clock: frozen,
        now: () => frozen.wall,
        stopped: Completer<void>(),
        onLifecycleError: null,
      );
      final bucket = BucketLedger(
        'cache',
        StorageScope(InMemoryBackend()),
        null,
      );
      final first = time.stampForWrite(bucket)!;
      final second = time.stampForWrite(bucket)!;
      expect(second.isAfter(first), isTrue);
    });

    test('with a trusted source that has answered, a second stamp in one '
        'clock step is later too', () {
      final time = BelievedTime(
        trustedSource: () async => frozen.wall,
        clock: frozen,
        now: () => frozen.wall,
        stopped: Completer<void>(),
        onLifecycleError: null,
      )..heard = (time: frozen.wall, at: Duration.zero, wall: frozen.wall);
      final bucket = BucketLedger(
        'cache',
        StorageScope(InMemoryBackend()),
        null,
      );
      final first = time.stampForWrite(bucket)!;
      final second = time.stampForWrite(bucket)!;
      expect(second.isAfter(first), isTrue);
    });

    test('two writes in one clock step: the earlier write goes first, '
        'whatever its name', () async {
      final probe = _Probe();
      final scope = StorageScope(probe);
      final runner = runnerOn(scope, const Lifecycle(maxBytes: 12));
      await scope.write('zzz', _bytes(10));
      await scope.write('aaa', _bytes(10));

      await runner.evaluate('cache');

      expect(await probe.memory.exists('zzz'), isFalse);
      expect(await probe.memory.exists('aaa'), isTrue);
    });

    test('the same with `EvictionOrder.unreadFirst` and no read', () async {
      final probe = _Probe();
      final scope = StorageScope(probe);
      final runner = runnerOn(
        scope,
        const Lifecycle(maxBytes: 12, order: EvictionOrder.unreadFirst),
      );
      await scope.write('zzz', _bytes(10));
      await scope.write('aaa', _bytes(10));

      await runner.evaluate('cache');

      expect(await probe.memory.exists('zzz'), isFalse);
      expect(await probe.memory.exists('aaa'), isTrue);
    });

    test('the same through `shrinkTo` on a bucket with no limit', () async {
      final probe = _Probe();
      final scope = StorageScope(probe);
      final runner = runnerOn(scope, null);
      await scope.write('zzz', _bytes(10));
      await scope.write('aaa', _bytes(10));

      await runner.shrinkTo('cache', 10);

      expect(await probe.memory.exists('zzz'), isFalse);
      expect(await probe.memory.exists('aaa'), isTrue);
    });

    test('two objects stamped by one trusted pass tie on the stamp: the '
        'earlier date goes first, not the name', () async {
      final mem = InMemoryBackend();
      final scope = StorageScope(mem);
      final runner = runnerOn(
        scope,
        const Lifecycle(maxAge: Duration(days: 365), maxBytes: 100),
        trustedNow: () async => frozen.wall,
      );
      await mem.write('zzz', _bytes(10));
      mem.setLastModified('zzz', DateTime.utc(2029, 1, 1));
      await mem.write('aaa', _bytes(10));
      mem.setLastModified('aaa', DateTime.utc(2029, 6, 1));

      await runner.evaluate('cache');
      expect(
        (await mem.head('zzz'))!.agedFrom,
        (await mem.head('aaa'))!.agedFrom,
        reason: 'the trusted pass stamped both with one time',
      );
      await runner.shrinkTo('cache', 12);

      expect(await mem.exists('zzz'), isFalse);
      expect(await mem.exists('aaa'), isTrue);
    });

    test('a pass in the clock step of 1,000 writes rewrites no stamp and '
        'evicts the first written', () async {
      final mem = _CountingStamps();
      final scope = StorageScope(mem);
      final runner = runnerOn(
        scope,
        const Lifecycle(maxAge: Duration(days: 365), maxBytes: 9990),
      );
      // The first written has the largest name, so a name order is the
      // reverse of the write order.
      for (var i = 0; i < 1000; i++) {
        await scope.write(
          'k${(1000 - i).toString().padLeft(4, '0')}',
          _bytes(10),
        );
      }

      await runner.evaluate('cache');

      expect(mem.stamps, 0, reason: 'no object is aged or stamped again');
      expect(await mem.exists('k1000'), isFalse);
      expect(await mem.exists('k0999'), isTrue);
    });

    test('two runners on one store in one clock step leave one object within '
        'the cap', () async {
      final mem = InMemoryBackend();
      final a = StorageScope(mem);
      final b = StorageScope(mem);
      final runnerA = runnerOn(a, const Lifecycle(maxBytes: 12));
      final runnerB = runnerOn(b, const Lifecycle(maxBytes: 12));
      await a.write('a', _bytes(10));
      await b.write('b', _bytes(10));

      await runnerA.evaluate('cache');
      await runnerB.evaluate('cache');

      expect(mem.totalBytes, lessThanOrEqualTo(12));
      expect(await mem.exists('a') != await mem.exists('b'), isTrue);
    });

    test('equal stamps rank by lastModified, then by key', () {
      final stamp = DateTime.utc(2029, 1, 1);
      final early = DateTime.utc(2028, 1, 1);
      final late = DateTime.utc(2028, 6, 1);
      ObjectEntry entry(String key, DateTime lastModified) => ObjectEntry(
        key: key,
        storedBytes: 10,
        lastModified: lastModified,
        info: ObjectInfo(
          key: key,
          size: 10,
          storedBytes: 10,
          lastModified: lastModified,
          encrypted: false,
          agedFrom: stamp,
        ),
      );
      List<String> oldestFirst(List<ObjectEntry> entries) {
        final set = EvictionCandidates(entries.length);
        for (final item in entries) {
          set.add(item);
        }
        set.finish();
        final keys = <String>[];
        while (set.isNotEmpty) {
          keys.add(set.takeOldest().key);
        }
        return keys;
      }

      expect(oldestFirst([entry('a', late), entry('b', early)]), ['b', 'a']);
      expect(oldestFirst([entry('b', early), entry('a', early)]), ['a', 'b']);
    });
  });
}

/// A store whose deletes refuse with `IncompatibleStoreError`, and count them.
final class _RefusingDeletes extends InMemoryBackend {
  int deletes = 0;

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    deletes++;
    throw IncompatibleStoreError(
      found: 2,
      opensOldest: 1,
      opensNewest: 1,
      readable: true,
    );
  }
}

/// A backend whose first [refusals] deletes throw a [WriteError], and whose later
/// deletes are made. Counting the calls, not the keys, keeps the test free of
/// the order a frozen clock leaves the objects in.
final class _FailingDeletes extends InMemoryBackend {
  _FailingDeletes(this.refusals);

  final int refusals;
  int deletes = 0;

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    deletes++;
    if (deletes <= refusals) {
      throw WriteError(key, cause: StateError('the disk refused $key'));
    }
    return super.delete(key, ifMatch: ifMatch);
  }
}

void _outcomes() {
  group('Lifecycle pass: outcomes, callbacks and the dispose', () {
    final frozen = _FrozenClock(DateTime.utc(2030, 1, 1));

    test('a backend without conditions evicts its oldest object and stays '
        'within the limit', () async {
      final mem = InMemoryBackend(conditions: false);
      final scope = StorageScope(mem);
      final runner = LifecycleRunner(clock: frozen);
      runner.register('cache', scope, const Lifecycle(maxBytes: 25));
      addTearDown(runner.dispose);
      for (var i = 0; i < 4; i++) {
        await scope.write('k$i', _bytes(10));
      }

      await runner.evaluate('cache');

      expect(await mem.exists('k0'), isFalse);
      expect(mem.totalBytes, lessThanOrEqualTo(25));
    });

    test(
      'an object removed inside its own head is not announced as evicted',
      () async {
        final rig = _Rig(_Probe(), const Lifecycle(maxBytes: 150));
        await _plant(rig.probe, 40, 10);
        rig.probe.beforeHead = () => rig.probe.memory.delete(_key(0));

        await rig.pass();

        // The object gone inside its head leaves the count, so one delete less
        // reaches the limit: 24 more objects go, not 25.
        expect(rig.announced, isNot(contains(_key(0))));
        expect(rig.announced, [for (var i = 1; i <= 24; i++) _key(i)]);
      },
    );

    test('a delete that refuses with IncompatibleStoreError is reported once, '
        'with no key, and no further delete is made', () async {
      final mem = _RefusingDeletes();
      final scope = StorageScope(mem);
      final errors = <String?>[];
      final runner = LifecycleRunner(
        clock: frozen,
        onLifecycleError: (failure) => errors.add(failure.key),
      );
      await mem.write('a', _bytes(10));
      await mem.write('b', _bytes(10));
      runner.register(
        'cache',
        scope,
        const Lifecycle(maxBytes: 12, enforceOnWrite: true),
      );
      addTearDown(runner.dispose);

      await scope.write('c', _bytes(1));
      await runner.idle;

      expect(errors, [null]);
      expect(mem.deletes, 1);
    });

    test('a pass stops after eight refusals in a row: twenty objects that all '
        'refuse are tried eight times, and twenty stay', () async {
      final mem = _FailingDeletes(1 << 30);
      final scope = StorageScope(mem);
      final errors = <String>[];
      final runner = LifecycleRunner(
        clock: frozen,
        onLifecycleError: (failure) => errors.add(failure.key!),
      );
      for (var i = 0; i < 20; i++) {
        await mem.write(_key(i), _bytes(10));
      }
      runner.register('cache', scope, const Lifecycle(maxBytes: 10));
      addTearDown(runner.dispose);

      await runner.evaluate('cache');

      expect(errors, hasLength(8));
      expect(mem.deletes, 8);
      expect(mem.totalBytes, 200);
    });

    test('seven refusals in a row do not stop a pass: it goes on to its limit '
        'and reports the seven', () async {
      final mem = _FailingDeletes(7);
      final scope = StorageScope(mem);
      final errors = <String>[];
      final runner = LifecycleRunner(
        clock: frozen,
        onLifecycleError: (failure) => errors.add(failure.key!),
      );
      for (var i = 0; i < 20; i++) {
        await mem.write(_key(i), _bytes(10));
      }
      // Seven objects fail and are tried only once in the pass, so the bucket
      // ends at 70 bytes at best; a limit of 80 is reached once 12 of the other
      // 13 are gone.
      runner.register('cache', scope, const Lifecycle(maxBytes: 80));
      addTearDown(runner.dispose);

      await runner.evaluate('cache');

      expect(errors, hasLength(7));
      expect(mem.totalBytes, lessThanOrEqualTo(80));
    });

    test(
      'an onLifecycleError that throws, after a failing delete, does not stop '
      'the pass: the zone hears the error',
      () async {
        final probe = _Probe();
        await _plant(probe, 40, 10);
        probe.failingDeletes.add(_key(0));
        final heard = <Object>[];
        final runner = LifecycleRunner(
          clock: frozen,
          onLifecycleError: (_) => throw StateError('the hook'),
        );
        runner.register(
          'cache',
          StorageScope(probe),
          const Lifecycle(maxBytes: 150),
        );
        addTearDown(runner.dispose);

        await runZonedGuarded(() async {
          await runner.evaluate('cache');
        }, (error, stack) => heard.add(error));

        expect(heard, hasLength(1));
        expect(probe.memory.totalBytes, lessThanOrEqualTo(150));
      },
    );

    test('a canEvict that throws for one key keeps that key, evicts the '
        'others down to the target, and reports the key', () async {
      final rig = _Rig(
        _Probe(),
        Lifecycle(
          maxBytes: 150,
          canEvict: (eviction) {
            if (eviction.entry.key == _key(0)) throw StateError('no');
            return true;
          },
        ),
      );
      await _plant(rig.probe, 40, 10);

      await rig.pass();

      expect(rig.probe.deleted, [for (var i = 1; i <= 25; i++) _key(i)]);
      expect(rig.errors, isNotEmpty);
      expect(rig.errors, everyElement(_key(0)));
    });

    test('a canEvict that waits for a call of its own cellar is answered safe '
        'within the bound', () {
      return runFakeTime((time) async {
        final probe = _Probe();
        final runner = LifecycleRunner(clock: time.clock(frozen.wall));
        runner.register(
          'cache',
          StorageScope(probe),
          Lifecycle(
            maxBytes: 5,
            canEvict: (_) => runner.countBytes('cache').then((_) => true),
          ),
        );
        await _plant(probe, 1, 10);

        var done = false;
        unawaited(runner.evaluate('cache').then((_) => done = true));
        await time.elapse(const Duration(seconds: 4));

        expect(done, isTrue);
        await runner.dispose();
      });
    });

    test('a pass held in a slow backend, then a dispose: countBytes throws a '
        'StateError', () async {
      final probe = _Probe();
      final runner = LifecycleRunner(clock: frozen);
      runner.register(
        'cache',
        StorageScope(probe),
        const Lifecycle(maxBytes: 12),
      );
      await _plant(probe, 2, 10);
      final hold = Completer<void>();
      probe.hold = hold;
      final pass = runner.evaluate('cache');
      await probe.listingBegun.future;

      final disposing = runner.dispose();
      await expectLater(runner.countBytes('cache'), throwsStateError);

      hold.complete();
      await disposing;
      await pass;
    });

    test('a trusted time answered after the dispose: the backend records no '
        'call after the dispose', () {
      return runFakeTime((time) async {
        final probe = _Probe();
        final answer = Completer<DateTime?>();
        final runner = LifecycleRunner(
          clock: time.clock(frozen.wall),
          trustedNow: () => answer.future,
        );
        runner.register(
          'cache',
          StorageScope(probe),
          const Lifecycle(maxAge: Duration(days: 365), maxBytes: 12),
        );
        await _plant(probe, 2, 10);

        unawaited(runner.evaluate('cache').catchError((_) {}));
        final disposing = runner.dispose();
        await time.elapse(const Duration(seconds: 1));
        answer.complete(frozen.wall);
        await disposing;
        final callsAtDispose = probe.calls.length;
        await time.elapse(const Duration(seconds: 5));

        expect(probe.calls, hasLength(callsAtDispose));
      });
    });

    test('a saved record of a higher version is left as it is by the load, a '
        'pass and the dispose', () async {
      final mem = InMemoryBackend();
      final newer = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'v': 2,
            'bits': 0,
            'current': '',
            'previous': '',
            'turnBytes': 0,
            'estimate': null,
            'objects': null,
            'lastPassAt': null,
            'witnessed': false,
            'believed': null,
            'extra': 'kept',
          }),
        ),
      );
      await mem.write(stateKey, newer);
      final scope = StorageScope(mem);
      final runner = LifecycleRunner(clock: frozen);
      runner.register(
        'cache',
        scope,
        const Lifecycle(maxBytes: 12, order: EvictionOrder.unreadFirst),
      );
      await runner.loadStates();
      await scope.write('a', _bytes(10));
      await scope.write('b', _bytes(10));

      await runner.evaluate('cache');
      await runner.dispose();

      expect(await mem.read(stateKey), newer);
    });
  });
}

Future<int> _sumListed(Cellar cellar) async {
  var total = 0;
  await for (final entry in cellar.walk('')) {
    total += entry.storedBytes;
  }
  return total;
}

void _enforcingCellar() {
  final stacks = <String, StorageBackend Function()>{
    'InMemoryBackend': InMemoryBackend.new,
    'PartStoreBackend over MemoryPartStore': partStoreBackend,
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
              onEvicted: (eviction) {
                evicted.add(eviction.entry.key);
                reasons.add(eviction.reason);
              },
            ),
          },
          onLifecycleError: (failure) => errors.add(failure.key),
        );
        await cellar.open();
        addTearDown(cellar.dispose);
        final announced = <String>[];
        final done = Completer<void>();
        final sub = cellar.changes.listen((change) {
          if (change is KeyChanged) announced.add(change.key);
        }, onDone: done.complete);

        for (var i = 0; i < 60; i++) {
          await cellar.write('a/b/${_key(i)}', _bytes(20));
          expect(await cellar.storedBytes(), lessThanOrEqualTo(600));
        }
        final listed = await _sumListed(cellar);
        final stored = await cellar.storedBytes();
        await cellar.dispose();
        await done.future.boundedStep(_wait, 'the changes stream ends');
        await sub.cancel();

        expect(listed, lessThanOrEqualTo(600));
        expect(stored, listed);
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
    test('a backend that reports nothing: CapabilityMissingError for '
        'storedBytes naming the bucket, '
        'before any clear', () async {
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
      expect(await scratch.exists('x'), isTrue, reason: 'no clear ran');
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
      final (cellar, _) = await open(encryption: testEncryption());
      await cellar.write('a', _bytes(10));

      expect(await cellar.storedBytes(), 42);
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
      await store.held!.future.boundedStep(
        _wait,
        'the held call of the store completes',
      );

      int? answer;
      final asked = cellar.storedBytes().then((bytes) => answer = bytes);
      await eventLoopTurn();
      expect(answer, isNull);

      store.hold!.complete();
      await Future.wait([pass, asked])
          .boundedStep(_wait, 'every concurrent call finishes');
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
            onEvicted: (eviction) {
              evicted.add(eviction.entry.key);
              reasons.add(eviction.reason);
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
      // The two walks are the open pass (P1) and the write's pass (plan A8,
      // group 5): the settled total answers the storedBytes calls. A listing is
      // a walk of listPage, so the listKeys below is one more.
      expect(store.walks, 2);
      expect(await cellar.listKeys(''), isEmpty);
      expect(store.walks, 3);
    });

    test('runner: a pinned one ends the pass over the limit with no error, '
        'and the small objects written after it go at once', () async {
      final rig = _EnforceRig(
        Lifecycle(
          maxBytes: limit,
          enforceOnWrite: true,
          canEvict: (eviction) => eviction.entry.key != _key(100),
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

      int cost(int capacity) {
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
        expect(taken, capacity);
        expect(set.largestHeld, capacity);
        return set.comparisons;
      }

      // Equivalent growth in the logarithm of the capacity makes the larger
      // one cost about twice the smaller; work that grows with the capacity
      // itself makes it cost over a hundred times.
      final small = cost(64);
      final large = cost(8192);
      expect(
        large,
        lessThan(small * 16),
        reason:
            'capacity 64 used $small comparisons and capacity 8192 used $large',
      );
    });
  });
}
