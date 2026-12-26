/// The age stamp: the time an object ages from, written at a write and at a
/// pass, and the age-stamp laws (laws 1-9 and the size rule). Pure, and runs
/// on every platform.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/timeouts.dart';

Uint8List _bytes(int n, [int fill = 7]) =>
    Uint8List.fromList(List<int>.filled(n, fill));

const Duration _maxAge = Duration(days: 7);

const Lifecycle _lifecycle = Lifecycle(
  maxAge: _maxAge,
  runInterval: Duration(days: 1),
);

final DateTime _today = DateTime.utc(2026, 12, 16, 12);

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

/// A runner registered on [scope] under the bucket `b`, with the clocks and
/// callbacks [test] gives. It does not load a record or run a pass: the test
/// asks for each pass.
LifecycleRunner _runner(
  StorageScope scope, {
  required _DeviceClock clock,
  Lifecycle? lifecycle = _lifecycle,
  Future<DateTime?> Function()? trustedNow,
  List<String>? evicted,
  List<(String, String?, Object)>? errors,
}) {
  final runner = LifecycleRunner(
    clock: clock,
    now: () => clock.wall,
    trustedNow: trustedNow,
    onEvicted: (eviction) => evicted?.add(eviction.entry.key),
    onLifecycleError: (failure) =>
        errors?.add((failure.bucket, failure.key, failure.error)),
  );
  runner.register('b', scope, lifecycle);
  return runner;
}

/// The stamp of a write when the device's two clocks agree about the time since
/// the source's answer, and none when they do not.
void _registerTwoClocks() {
  group('the age stamp: the two clocks of the device', () {
    /// Hears an answer at [_today], then lets the wall clock and the monotonic
    /// clock move by [wall] and [elapsed], and writes `k`. Answers its stamp,
    /// the store, the clock and the runner, which goes on hearing [_Source.now].
    Future<
      ({
        DateTime? stamp,
        InMemoryBackend store,
        _DeviceClock clock,
        LifecycleRunner runner,
        _Source source,
      })
    >
    write({
      required Duration wall,
      required Duration elapsed,
      DateTime? deviceNow,
    }) async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final clock = _DeviceClock(deviceNow ?? _today);
      final source = _Source(_today);
      final runner = _runner(scope, clock: clock, trustedNow: source.call);
      addTearDown(runner.dispose);
      await runner.evaluate('b');
      clock
        ..wall = clock.wall.add(wall)
        ..elapse(elapsed);
      await scope.write('k', Uint8List(3));
      return (
        stamp: store.agedFromOf('k'),
        store: store,
        clock: clock,
        runner: runner,
        source: source,
      );
    }

    const minute = Duration(minutes: 1);

    test('the monotonic clock stood still while the device slept: no stamp, '
        'and the next answer dates the object, which is not deleted', () async {
      final run = await write(wall: const Duration(days: 10), elapsed: minute);
      expect(run.stamp, isNull);

      final later = _today.add(const Duration(days: 10));
      run.source.now = later;
      await run.runner.evaluate('b');
      expect(await run.store.exists('k'), isTrue);
      expect(run.store.agedFromOf('k'), later);

      // From here the clocks count from the new answer.
      run.clock
        ..wall = run.clock.wall.add(minute)
        ..elapse(minute);
      await run.runner.dispose();
    }, timeout: t(10));

    test('a wall clock that jumps gives no stamp, either way', () async {
      for (final jump in const [
        Duration(days: 365),
        Duration(days: -1),
        Duration(seconds: 66),
        Duration(seconds: 54),
      ]) {
        final run = await write(wall: jump, elapsed: minute);
        expect(run.stamp, isNull, reason: 'the wall clock moved $jump');
      }
    }, timeout: t(10));

    test('within five seconds the stamp is the answer plus the larger of the '
        'two', () async {
      for (final (wall, larger) in const [
        (62, 62),
        (58, 60),
        (65, 65),
        (55, 60),
        (60, 60),
      ]) {
        final run = await write(
          wall: Duration(seconds: wall),
          elapsed: minute,
        );
        expect(
          run.stamp,
          _today.add(Duration(seconds: larger)),
          reason: 'wall $wall s, monotonic 60 s',
        );
      }
    }, timeout: t(10));

    test('a wall clock that is wrong by years, and a local one, stamp as a '
        'right one does', () async {
      for (final deviceNow in [
        DateTime.utc(2031),
        DateTime.utc(2001),
        // A summer date read as local time: its offset is no part of a
        // difference between two instants.
        DateTime(2026, 7, 1, 12),
      ]) {
        final run = await write(
          wall: minute,
          elapsed: minute,
          deviceNow: deviceNow,
        );
        expect(run.stamp, _today.add(minute), reason: '$deviceNow');
      }
    }, timeout: t(10));

    test('a new answer ends the doubt', () async {
      final run = await write(wall: const Duration(hours: 1), elapsed: minute);
      expect(run.stamp, isNull);
      final later = _today.add(const Duration(hours: 1));
      run.source.now = later;
      await run.runner.evaluate('b');
      final scope = StorageScope(run.store);
      run.runner.register('b', scope, _lifecycle);
      run.clock
        ..wall = run.clock.wall.add(minute)
        ..elapse(minute);
      await scope.write('next', Uint8List(3));
      expect(run.store.agedFromOf('next'), later.add(minute));
    }, timeout: t(10));

    test(
      'without a source a jump of the wall clock stamps as before',
      () async {
        final store = InMemoryBackend();
        final scope = StorageScope(store);
        final clock = _DeviceClock(_today);
        final runner = _runner(scope, clock: clock);
        addTearDown(runner.dispose);
        clock.wall = _today.add(const Duration(days: 10));
        await scope.write('k', Uint8List(3));
        expect(store.agedFromOf('k'), clock.wall);
      },
      timeout: t(10),
    );
  });
}

/// Writes [key] as the chunk layout of 1.0.0 kept it.
Future<void> _writeOldLayout(StorageBackend old, String key) async {
  await old.write('${key}__g0__c0', _bytes(10));
  await old.write(
    '${key}__manifest',
    Uint8List(0),
    const WriteOptions(
      metadata: {'generation': '0', 'chunkCount': '1', 'totalSize': '10'},
    ),
  );
}

/// The layer over a 1.0.0 chunk store offers the stamps of its current store,
/// so a `maxAge` ages every object behind it.
void _registerChunkUpgrade() {
  group('the age stamp: over a store of the 1.0.0 chunk layout', () {
    for (final (name, twoStores) in [('one store', false), ('two', true)]) {
      test('with a trustedNow the old object, one written before an answer and '
          'one written after it are all aged, $name', () async {
        final old = InMemoryBackend();
        final current = twoStores ? InMemoryBackend() : old;
        await _writeOldLayout(old, 'old');
        final layer = ChunkedBackendUpgrade(oldStore: old, current: current);
        addTearDown(layer.dispose);
        await chunkedBackendUpgradeDrained(layer);
        final etag = (await layer.head('old'))!.etag;
        final scope = StorageScope(layer);
        final clock = _DeviceClock(_today);
        DateTime? answer;
        final evicted = <String>[];
        final errors = <(String, String?, Object)>[];
        final runner = _runner(
          scope,
          clock: clock,
          lifecycle: const Lifecycle(
            maxAge: Duration(days: 7),
            runInterval: Duration(days: 1),
          ),
          trustedNow: () async => answer,
          evicted: evicted,
          errors: errors,
        );
        addTearDown(runner.dispose);
        await scope.write('before', _bytes(10));
        answer = _today;
        await runner.evaluate('b');
        await scope.write('after', _bytes(10));
        final dated = await scope.head('old');
        expect(dated!.agedFrom, _today);
        expect(dated.etag, etag, reason: 'a stamp changes no etag');

        for (final (days, left) in [(6, 3), (8, 0)]) {
          answer = _today.add(Duration(days: days));
          await runner.evaluate('b');
          expect(
            await scope.listKeys(''),
            hasLength(left),
            reason: '$days days on, evicted: $evicted',
          );
        }
        expect(evicted, unorderedEquals(['old', 'before', 'after']));
        expect(errors, isEmpty);
      }, timeout: t(10));
    }

    test('an object still in the old layout refuses a stamp as changed, and a '
        'pass keeps it and reports nothing', () async {
      final old = InMemoryBackend();
      final current = InMemoryBackend();
      await _writeOldLayout(old, 'a');
      // The current store cannot hold `a` beside `a/x`: the drain leaves it.
      await current.write('a/x', _bytes(10));
      final layer = ChunkedBackendUpgrade(oldStore: old, current: current);
      addTearDown(layer.dispose);
      await chunkedBackendUpgradeDrained(layer);
      final info = (await layer.head('a'))!;
      await expectLater(
        layer.capabilities.ageStamps!.stamp(
          'a',
          agedFrom: _today,
          ifMatch: info.etag!,
        ),
        throwsA(
          isA<PreconditionFailedError>().having(
            (error) => error.expected,
            'expected',
            info.etag,
          ),
        ),
      );

      final errors = <(String, String?, Object)>[];
      final runner = _runner(
        StorageScope(layer),
        clock: _DeviceClock(_today),
        trustedNow: () async => _today,
        errors: errors,
      );
      addTearDown(runner.dispose);
      await runner.evaluate('b');
      expect(errors, isEmpty);
      expect(await layer.read('a'), _bytes(10));
      expect((await layer.head('a/x'))!.agedFrom, _today);
    }, timeout: t(10));

    test('a stamp on another etag, or on no object, is refused in the '
        "caller's terms", () async {
      final store = InMemoryBackend();
      final layer = ChunkedBackendUpgrade(oldStore: store, current: store);
      addTearDown(layer.dispose);
      await layer.write('k', _bytes(10));
      for (final key in ['k', 'missing']) {
        await expectLater(
          layer.capabilities.ageStamps!.stamp(
            key,
            agedFrom: _today,
            ifMatch: 'another',
          ),
          throwsA(
            isA<PreconditionFailedError>()
                .having((error) => error.key, 'key', key)
                .having((error) => error.expected, 'expected', 'another'),
          ),
        );
      }
    }, timeout: t(10));

    test('over a current store that keeps no stamps the layer offers none', () {
      final layer = ChunkedBackendUpgrade(
        oldStore: InMemoryBackend(),
        current: ForwardingBackend(InMemoryBackend()),
      );
      addTearDown(layer.dispose);
      expect(layer.capabilities.ageStamps, isNull);
    });
  });
}

/// A trusted source a test moves.
final class _Source {
  _Source(this.now);

  DateTime now;

  Future<DateTime?> call() async => now;
}

/// One full run of [scope] at [clock]'s wall time: loads the record, runs the
/// open pass it starts, and disposes (which saves the record).
Future<void> _run(StorageScope scope, _DeviceClock clock) async {
  final runner = _runner(scope, clock: clock);
  await runner.loadStates();
  await runner.passesIdle;
  await runner.dispose();
}

/// A stamp writer that lets a write land before the inner stamp runs, as a
/// write between a pass's read and its stamp does.
final class _RacingStamp implements AgeStamper {
  _RacingStamp(this._inner, this._before);

  final AgeStamper _inner;
  final Future<void> Function() _before;
  bool raced = false;

  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) async {
    if (!raced) {
      raced = true;
      await _before();
    }
    await _inner.stamp(key, agedFrom: agedFrom, ifMatch: ifMatch);
  }
}

/// A backend whose age-stamp writer runs the given callback once before the
/// real one.
final class _RacingBackend extends ForwardingBackend {
  _RacingBackend(super.inner, this._before);

  final Future<void> Function() _before;

  late final _RacingStamp stamps = _RacingStamp(
    inner.capabilities.ageStamps!,
    _before,
  );

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = _capabilitiesOf();

  BackendCapabilities _capabilitiesOf() {
    final c = inner.capabilities;
    return BackendCapabilities(
      volumes: c.volumes,
      mover: c.mover,
      storedBytes: c.storedBytes,
      conditions: c.conditions,
      encryption: c.encryption,
      otherWriters: c.otherWriters,
      verifier: c.verifier,
      materializer: c.materializer,
      persistence: c.persistence,
      leftovers: c.leftovers,
      ageStamps: stamps,
      clearer: null,
      keyLocks: null,
      storeAccess: null,
    );
  }
}

/// A backend that keeps age stamps and has no mover, so a move of its objects
/// is a copy and a delete.
final class _StampsWithoutMover extends ForwardingBackend {
  _StampsWithoutMover(super.inner);

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: null,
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

void runAgeStampBattery() {
  _registerTwoClocks();
  _registerChunkUpgrade();

  group('the age stamp: the age-stamp laws', () {
    test('law 1: source at today and device at 2020 at the write: the object is kept and goes maxAge of trusted time later', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final clock = _DeviceClock(DateTime.utc(2020, 1, 1));
      var sourceTime = _today;
      final runner = _runner(
        scope,
        clock: clock,
        trustedNow: () async => sourceTime,
      );
      addTearDown(runner.dispose);

      // A pass hears the source; the write then gets its answer (A-1).
      await runner.evaluate('b');
      await scope.write('k', _bytes(10));
      expect(
        store.agedFromOf('k'),
        _today,
        reason: 'A-1: the write stamps the trusted answer plus monotonic time',
      );
      store.setStoreDate('k', DateTime.utc(2020, 1, 1));

      await runner.evaluate('b');
      expect(await store.exists('k'), isTrue);

      sourceTime = _today.add(_maxAge).subtract(const Duration(seconds: 1));
      await runner.evaluate('b');
      expect(
        await store.exists('k'),
        isTrue,
        reason: 'one second short of maxAge of trusted time',
      );

      sourceTime = _today.add(_maxAge).add(const Duration(seconds: 1));
      await runner.evaluate('b');
      expect(
        await store.exists('k'),
        isFalse,
        reason: 'past maxAge of trusted time, though the device says 2020',
      );
    }, timeout: t(10));

    test('law 2: source silent at the write, answering at the next pass: the object is stamped then, kept, and goes maxAge later', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final clock = _DeviceClock(DateTime.utc(2020, 1, 1));
      DateTime? sourceTime;
      final runner = _runner(
        scope,
        clock: clock,
        trustedNow: () async => sourceTime,
      );
      addTearDown(runner.dispose);

      await runner.evaluate('b'); // silent: no answer in this run
      await scope.write('k', _bytes(10));
      expect(
        store.agedFromOf('k'),
        isNull,
        reason: 'A-1: no answer in this run, so no stamp',
      );
      store.setStoreDate('k', DateTime.utc(2020, 1, 1));
      await runner.evaluate('b');
      expect(await store.exists('k'), isTrue);

      sourceTime = _today;
      await runner.evaluate('b');
      expect(
        store.agedFromOf('k'),
        _today,
        reason: 'A-2: stamped with the trusted time',
      );
      expect(
        await store.exists('k'),
        isTrue,
        reason: 'A-2: kept in the pass that stamped it',
      );

      sourceTime = _today.add(_maxAge).subtract(const Duration(seconds: 1));
      await runner.evaluate('b');
      expect(await store.exists('k'), isTrue);

      sourceTime = _today.add(_maxAge).add(const Duration(seconds: 1));
      await runner.evaluate('b');
      expect(await store.exists('k'), isFalse);
    }, timeout: t(10));

    test('law 3: source at today and device at 2030 at the write: deleted maxAge after its write or its trusted stamp, never kept to 2030', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final clock = _DeviceClock(DateTime.utc(2030, 6, 1));
      var sourceTime = _today;
      final runner = _runner(
        scope,
        clock: clock,
        trustedNow: () async => sourceTime,
      );
      addTearDown(runner.dispose);

      await runner.evaluate('b'); // hears today
      await scope.write('a1', _bytes(10));
      store.setStoreDate('a1', DateTime.utc(2030, 6, 1));
      expect(
        store.agedFromOf('a1'),
        _today,
        reason: 'A-1: the stamp is the trusted time, not the device date',
      );

      // C-1: an old object whose stamp is later than the trusted time.
      await scope.write('c1', _bytes(10));
      store.setAgedFrom('c1', DateTime.utc(2030, 6, 1));
      store.setStoreDate('c1', DateTime.utc(2030, 6, 1));

      await runner.evaluate('b');
      expect(await store.exists('a1'), isTrue);
      expect(
        store.agedFromOf('c1'),
        _today,
        reason: 'C-1: a stamp later than the trusted time is reset to it',
      );
      expect(
        await store.exists('c1'),
        isTrue,
        reason: 'kept in the pass that stamped it',
      );

      sourceTime = _today.add(_maxAge).add(const Duration(seconds: 1));
      await runner.evaluate('b');
      expect(
        await store.exists('a1'),
        isFalse,
        reason: 'A-1: maxAge after the trusted write time',
      );
      expect(
        await store.exists('c1'),
        isFalse,
        reason: 'C-1: maxAge after the trusted pass, never kept to 2030',
      );
    }, timeout: t(10));

    test('law 4: without a source, a write after the clock falls below what cellar believed is not deleted before that belief plus maxAge', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final monday = DateTime.utc(2026, 12, 14, 12);
      final clock = _DeviceClock(monday);

      // A run on Monday: its pass believes Monday and saves the record.
      await _run(scope, clock);

      // The device falls to 2020 and writes.
      clock.wall = DateTime.utc(2020, 1, 1);
      final runner = _runner(scope, clock: clock);
      addTearDown(runner.dispose);
      await runner.loadStates();
      await runner.passesIdle;
      await scope.write('k', _bytes(10));
      expect(
        store.agedFromOf('k'),
        monday,
        reason: 'B-2: the later of the device clock and the believed time',
      );
      store.setStoreDate('k', DateTime.utc(2020, 1, 1));
      await runner.dispose();

      // The device is put right, and looks at it again and again.
      for (final at in [
        monday.add(const Duration(hours: 1)),
        monday.add(const Duration(days: 3)),
        monday.add(_maxAge),
        monday.add(_maxAge).add(const Duration(hours: 1)),
      ]) {
        clock.wall = at;
        await _run(scope, clock);
        expect(
          await store.exists('k'),
          isTrue,
          reason: 'not deleted before Monday plus maxAge; looked at $at',
        );
      }
      clock.wall = monday.add(_maxAge).add(const Duration(hours: 2));
      await _run(scope, clock);
      expect(
        await store.exists('k'),
        isFalse,
        reason: 'gone once Monday plus maxAge is past and seen twice',
      );
    }, timeout: t(10));

    test('law 5: without a source, an object dated 2030 is reset at the first pass that sees it, kept, and goes maxAge later', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final clock = _DeviceClock(_today);
      final writer = _runner(scope, clock: clock);
      await scope.write('stamped', _bytes(10));
      await writer.dispose();
      store.setAgedFrom('stamped', DateTime.utc(2030, 1, 1));
      store.setStoreDate('stamped', DateTime.utc(2030, 1, 1));
      store.plant('bare', _bytes(10));
      store.setStoreDate('bare', DateTime.utc(2030, 1, 1));

      await _run(scope, clock);
      expect(
        store.agedFromOf('stamped'),
        _today,
        reason: 'C-2: a stamp later than the clock is reset to it',
      );
      expect(
        store.agedFromOf('bare'),
        _today,
        reason: 'C-2: an unstamped object dated ahead gets a stamp',
      );
      expect(
        await store.exists('stamped'),
        isTrue,
        reason: 'kept in the pass that reset it',
      );
      expect(await store.exists('bare'), isTrue);

      clock.wall = _today.add(_maxAge).subtract(const Duration(seconds: 1));
      await _run(scope, clock);
      expect(await store.exists('stamped'), isTrue);
      expect(await store.exists('bare'), isTrue);

      clock.wall = _today.add(_maxAge).add(const Duration(seconds: 1));
      await _run(scope, clock);
      expect(await store.exists('stamped'), isTrue);

      clock.wall = _today.add(_maxAge).add(const Duration(seconds: 2));
      await _run(scope, clock);
      expect(
        await store.exists('stamped'),
        isFalse,
        reason: 'maxAge after the pass that reset it',
      );
      expect(
        await store.exists('bare'),
        isFalse,
        reason: 'maxAge after the pass that stamped it',
      );
    }, timeout: t(10));

    test('law 6: a stamp at a pass changes neither etag nor lastModified, and a write that lands before it wins', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final clock = _DeviceClock(DateTime.utc(2020, 1, 1));
      DateTime? sourceTime;
      final runner = _runner(
        scope,
        clock: clock,
        trustedNow: () async => sourceTime,
      );
      addTearDown(runner.dispose);

      await runner.evaluate('b'); // source silent: the write gets no stamp
      await scope.write('k', _bytes(10), WriteOptions(metadata: {'m': '1'}));
      expect(store.agedFromOf('k'), isNull);
      final before = (await scope.head('k'))!;
      final reports = <StoredBytesReport>[];
      final stop = scope.storedBytes?.listen(reports.add);
      sourceTime = _today;
      await runner.evaluate('b');
      stop?.call();
      final after = (await scope.head('k'))!;
      expect(after.agedFrom, _today);
      expect(after.etag, before.etag, reason: 'the etag is unchanged');
      expect(
        after.lastModified,
        before.lastModified,
        reason: 'lastModified is unchanged',
      );
      expect(after.metadata, before.metadata);
      expect(
        reports,
        isEmpty,
        reason: 'the stamp makes no stored-bytes report',
      );

      // (b) A write lands between the walk's read and the stamp.
      final racingStore = InMemoryBackend();
      late _RacingBackend racer;
      racer = _RacingBackend(racingStore, () async {
        await racer.inner.write('k', _bytes(10, 9));
      });
      final racingScope = StorageScope(racer);
      final raceClock = _DeviceClock(DateTime.utc(2020, 1, 1));
      DateTime? raceTime;
      final raceRunner = _runner(
        racingScope,
        clock: raceClock,
        trustedNow: () async => raceTime,
      );
      addTearDown(raceRunner.dispose);
      await raceRunner.evaluate('b');
      await racingScope.write('k', _bytes(10, 7));
      raceTime = _today;
      await raceRunner.evaluate('b');
      expect(racer.stamps.raced, isTrue, reason: 'the stamp was attempted');
      expect(
        await racingScope.read('k'),
        _bytes(10, 9),
        reason: 'the write that landed wins',
      );
      expect(
        (await racingScope.head('k'))!.agedFrom,
        isNull,
        reason: 'the refused stamp wrote nothing',
      );
    }, timeout: t(10));

    test('law 7: a 1.0.0 store of 1,000 unstamped objects with a source: each pass stamps at most 256, none waits for ever, none goes before maxAge from its stamp', () async {
      final store = InMemoryBackend();
      for (var i = 0; i < 1000; i++) {
        store.plant('k${i.toString().padLeft(4, '0')}', _bytes(4));
      }
      final scope = StorageScope(store);
      final clock = _DeviceClock(DateTime.utc(2020, 1, 1));
      var sourceTime = _today;
      final runner = _runner(
        scope,
        clock: clock,
        trustedNow: () async => sourceTime,
      );
      addTearDown(runner.dispose);

      int stamped() {
        var count = 0;
        for (var i = 0; i < 1000; i++) {
          if (store.agedFromOf('k${i.toString().padLeft(4, '0')}') != null) {
            count++;
          }
        }
        return count;
      }

      int present() {
        var count = 0;
        for (var i = 0; i < 1000; i++) {
          if (store.sizeOf('k${i.toString().padLeft(4, '0')}') != null) {
            count++;
          }
        }
        return count;
      }

      await runner.evaluate('b');
      expect(stamped(), 256, reason: 'one pass writes at most 256 stamps');
      await runner.evaluate('b');
      expect(stamped(), 512);
      await runner.evaluate('b');
      expect(stamped(), 768);
      await runner.evaluate('b');
      expect(stamped(), 1000, reason: 'none waits for ever');
      expect(present(), 1000, reason: 'nothing aged yet');

      sourceTime = _today.add(_maxAge).subtract(const Duration(seconds: 1));
      await runner.evaluate('b');
      expect(
        present(),
        1000,
        reason: 'no object is deleted before maxAge from its stamp',
      );

      sourceTime = _today.add(_maxAge).add(const Duration(seconds: 1));
      await runner.evaluate('b');
      expect(present(), 0);
    }, timeout: t(20));

    test('law 8: a move keeps the age stamp; a copy takes a new one', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      final clock = _DeviceClock(_today);
      final runner = _runner(scope, clock: clock, lifecycle: null);
      addTearDown(runner.dispose);

      await scope.write('a', _bytes(10));
      expect(store.agedFromOf('a'), _today);
      await scope.move('a', 'b');
      expect(await store.exists('a'), isFalse);
      expect(
        store.agedFromOf('b'),
        _today,
        reason: 'a move keeps the time it was written from',
      );

      clock.wall = _today.add(const Duration(hours: 2));
      await scope.copy('b', 'c');
      expect(
        store.agedFromOf('b'),
        _today,
        reason: 'the source keeps its own stamp',
      );
      expect(
        store.agedFromOf('c'),
        _today.add(const Duration(hours: 2)),
        reason: 'a copy takes a new stamp, as a write does',
      );
    }, timeout: t(10));

    // An object with no stamp ages from its store date when no trusted source
    // is given, and a move that copies the object gives it a new store date.
    for (final trusted in [false, true]) {
      for (final (name, call) in [
        ('in one bucket', (Cellar c) => c.move('a', 'b')),
        (
          'in one bucket with ifAbsent',
          (Cellar c) => c.move('a', 'b', ifAbsent: true),
        ),
        ('by movePrefix', (Cellar c) => c.movePrefix('a', 'b')),
        (
          'into another bucket',
          (Cellar c) => c.move('a', 'b', toBucket: 'two'),
        ),
        (
          'by moveBucket',
          (Cellar c) => c.moveBucket(fromBucket: 'one', toBucket: 'two'),
        ),
      ]) {
        test('law 8: a copying move $name of an object with no stamp '
            '${trusted ? 'never stamps it with its store date when a trusted '
                      'source is given' : 'keeps its age'}', () async {
          final written = DateTime.utc(2020, 1, 1);
          final now = DateTime.utc(2030, 1, 1);
          final one = InMemoryBackend()..plant('a', _bytes(10));
          one.setStoreDate('a', written);
          final two = InMemoryBackend();
          final cellar = Cellar.withBackends(
            {'one': _StampsWithoutMover(one), 'two': _StampsWithoutMover(two)},
            defaultBucket: 'one',
            trustedNow: trusted ? () async => now : null,
          );
          await cellar.open();
          await call(cellar);
          final moved = one.objectCount == 1 ? one : two;
          final key = await moved.exists('b') ? 'b' : 'a';
          expect((await moved.head(key))!.lastModified, isNot(written));
          expect(moved.agedFromOf(key), trusted ? isNot(written) : written);
          await cellar.dispose();
        }, timeout: t(10));
      }
    }

    test('law 9: without a source, histories X and Y give the same answer: the same numbers are treated alike', () async {
      final d = DateTime.utc(2026, 1, 1);
      final delta = const Duration(days: 30);
      final right = d.add(delta);

      // X: written at D under a right clock; a pass at D + Δ under a right
      // clock. Y: the clock was right at true time D + Δ, fell Δ behind, the
      // object was written then (dated D), the clock was put right, and two
      // looks followed a moment later.
      Future<({DateTime? stamp, bool keptAfterOne, bool keptAfterTwo})>
      history({required bool y}) async {
        final store = InMemoryBackend();
        final scope = StorageScope(store);
        final clock = _DeviceClock(y ? right : d);
        if (y) clock.wall = d; // the device's clock fell behind
        final writer = _runner(scope, clock: clock, lifecycle: _lifecycle);
        await scope.write('k', _bytes(10));
        final stamp = store.agedFromOf('k');
        store.setStoreDate('k', d);
        await writer.dispose();
        clock.wall = right; // the clock is right at D + Δ in both histories
        await _run(scope, clock);
        final keptAfterOne = await store.exists('k');
        await _run(scope, clock);
        final keptAfterTwo = await store.exists('k');
        return (
          stamp: stamp,
          keptAfterOne: keptAfterOne,
          keptAfterTwo: keptAfterTwo,
        );
      }

      final x = await history(y: false);
      final y = await history(y: true);
      expect(
        x.stamp,
        d,
        reason: 'both histories read an object dated D and a clock at D',
      );
      expect(y.stamp, x.stamp);
      expect(y.keptAfterOne, x.keptAfterOne);
      expect(y.keptAfterTwo, x.keptAfterTwo);
      expect(
        x.keptAfterOne,
        isTrue,
        reason: 'the first look at D + Δ keeps it',
      );
      expect(
        x.keptAfterTwo,
        isFalse,
        reason:
            'pinned: the second look at D + Δ deletes it, in both histories; '
            'the no-source limit the README states',
      );
    }, timeout: t(10));

    test('law 10: an object written under a behind clock is not the first victim of a size pass', () async {
      final store = InMemoryBackend();
      final scope = StorageScope(store);
      // Behind by years, and steady: it runs beside the answers.
      final clock = _DeviceClock(DateTime.utc(2020, 1, 1));
      var sourceTime = _today;
      final evicted = <String>[];
      final runner = _runner(
        scope,
        clock: clock,
        lifecycle: const Lifecycle(maxBytes: 15),
        trustedNow: () async => sourceTime,
        evicted: evicted,
      );
      addTearDown(runner.dispose);

      await runner.evaluate('b'); // hears today
      await scope.write('old', _bytes(10));
      store.setStoreDate('old', _today);
      expect(store.agedFromOf('old'), _today);

      sourceTime = _today.add(const Duration(days: 1));
      await runner.evaluate(
        'b',
      ); // hears the new time; one object, under the cap

      await scope.write('new', _bytes(10));
      expect(
        store.agedFromOf('new'),
        sourceTime,
        reason: 'the behind clock did not date the write',
      );
      store.setStoreDate('new', DateTime.utc(2020, 1, 1));

      await runner.evaluate('b');
      expect(
        await store.exists('new'),
        isTrue,
        reason: 'not the first victim, though its store date is 2020',
      );
      expect(await store.exists('old'), isFalse);
      expect(evicted, ['old']);
    }, timeout: t(10));

    test('a clock set back between two answers: an object written then has no '
        'date yet, and with maxBytes alone it can go before an older one; with a '
        'maxAge the next pass dates it first', () async {
      for (final maxAge in [null, const Duration(days: 30)]) {
        final store = InMemoryBackend();
        final scope = StorageScope(store);
        final clock = _DeviceClock(_today);
        final evicted = <String>[];
        var answer = _today;
        final runner = _runner(
          scope,
          clock: clock,
          lifecycle: Lifecycle(
            maxBytes: 15,
            maxAge: maxAge,
            runInterval: const Duration(hours: 1),
          ),
          trustedNow: () async => answer,
          evicted: evicted,
        );
        addTearDown(runner.dispose);
        await runner.evaluate('b'); // hears today
        await scope.write('old', _bytes(10));
        store.setStoreDate('old', _today);

        clock.wall = DateTime.utc(2020, 1, 1);
        await scope.write('new', _bytes(10));
        store.setStoreDate('new', clock.wall);
        expect(store.agedFromOf('new'), isNull);

        answer = _today.add(const Duration(hours: 1));
        await runner.evaluate('b');
        expect(
          evicted,
          [if (maxAge == null) 'new' else 'old'],
          reason:
              'maxAge $maxAge: the size holds, and the order is by the '
              'best date there is',
        );
      }
    }, timeout: t(10));
  });
}
