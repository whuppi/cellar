/// The record a bucket keeps of its marks and its size: what a restart loads,
/// when it is saved, and what a damaged or stale one does — pure, runs on
/// every platform.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/cellar/cellar.dart' show cellarOpenPassesIdle;
import 'package:cellar/src/cellar/lifecycle/bucket_state.dart';
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;
import 'package:test/test.dart';

import '../harness/capability_wrapper.dart';
import '../harness/fake_time.dart';
import '../harness/in_memory_backend.dart';
import '../harness/step_log.dart';
import '../harness/timeouts.dart';

/// The store of a test, as many backends as it asks for over one place: a
/// restart is a new backend over what the last one left.
typedef StoreFactory = StorageBackend Function();

/// A store that counts what the runner does to it, can fail the write of the
/// record, and notes every call after [closed] is set.
final class _Spy extends CapabilityWrapper {
  _Spy(super.inner) : super(passesOn: true);

  /// Listings that began with no cursor.
  int walks = 0;

  /// Every call that named the record, as `read`, `write`, `delete`.
  final List<String> stateCalls = [];

  /// Writes of the record that were tried.
  int get stateWrites => stateCalls.where((c) => c == 'write').length;

  int _stateWritesDone = 0;
  Completer<void>? _stateWriteWaiter;
  int _stateWriteTarget = 0;

  /// Completes once [count] writes of the record have returned.
  Future<void> stateWritesDoneAt(int count) {
    if (_stateWritesDone >= count) return Future<void>.value();
    _stateWriteTarget = count;
    return (_stateWriteWaiter ??= Completer<void>()).future;
  }

  void _stateWritten() {
    _stateWritesDone++;
    final waiter = _stateWriteWaiter;
    if (waiter != null && _stateWritesDone >= _stateWriteTarget) {
      _stateWriteWaiter = null;
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  /// Set once the cellar's close has returned.
  bool closed = false;

  /// The calls made after [closed] was set.
  final List<String> callsAfterClose = [];

  /// While set, the write of the record throws.
  bool failStateWrite = false;

  bool _isState(String key) => key.endsWith('.cellar-state');

  void _note(String call, [String? key]) {
    if (closed) callsAfterClose.add(call);
    if (key != null && _isState(key)) stateCalls.add(call);
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) {
    _note('write', key);
    if (failStateWrite && _isState(key)) {
      return Future<void>.error(StateError('the record cannot be written'));
    }
    final done = super.write(key, bytes, options);
    if (!_isState(key)) return done;
    return done.then((_) => _stateWritten());
  }

  @override
  Future<Uint8List> read(String key) {
    _note('read', key);
    return super.read(key);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) {
    _note('delete', key);
    return super.delete(key, ifMatch: ifMatch);
  }

  @override
  Future<void> deletePrefix(String prefix) {
    _note('deletePrefix');
    return super.deletePrefix(prefix);
  }

  @override
  Future<ObjectInfo?> head(String key) {
    _note('head');
    return super.head(key);
  }

  @override
  Future<bool> exists(String key) {
    _note('exists');
    return super.exists(key);
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    _note('walk');
    walks++;
    return super.walk(prefix, withInfo: withInfo);
  }
}

Uint8List _bytes(int n) => Uint8List(n);

String _key(int i) => 'k${i.toString().padLeft(3, '0')}';

Future<int> _listed(Cellar cellar) async {
  var total = 0;
  String? cursor;
  for (var i = 0; i < 1000; i++) {
    final page = await cellar.listPage('', cursor: cursor, limit: 50);
    for (final entry in page.entries) {
      total += entry.storedBytes;
    }
    cursor = page.cursor;
    if (cursor == null) return total;
  }
  fail('a listing did not end');
}

/// A cellar over a spy of one bucket `cache`, not yet open, torn down by the
/// test.
Cellar _cellar(_Spy spy, Lifecycle lifecycle, {List<String?>? errors}) {
  final cellar = Cellar.withBackends(
    {'cache': spy},
    defaultBucket: 'cache',
    lifecycles: {'cache': lifecycle},
    onLifecycleError: errors == null
        ? null
        : (failure) => errors.add(failure.key),
  );
  addTearDown(cellar.dispose);
  return cellar;
}

/// The records and what they do, over a store [newStore] makes for each test:
/// it answers the function that builds a backend over that store, called again
/// for each restart, and every backend it builds is disposed when the test
/// ends.
void runStateRecordBattery(
  String label,
  StoreFactory Function() newStore, {
  bool fakeTime = false,
}) {
  group('state record: $label', () {
    late StoreFactory make;
    setUp(() => make = newStore());

    _Spy makeSpy() {
      final backend = make();
      addTearDown(backend.dispose);
      return _Spy(backend);
    }

    const read = Lifecycle(
      maxBytes: 100,
      order: EvictionOrder.unreadFirst,
      runInterval: Duration(days: 30),
    );
    const enforcing = Lifecycle(
      maxBytes: 100,
      enforceOnWrite: true,
      runInterval: Duration(days: 30),
    );

    test('marks, size and count saved at close are what the next open '
        'starts with: an object read before the restart is kept', () async {
      final first = await _openWith(makeSpy(), read);
      for (var i = 0; i < 20; i++) {
        await first.write(_key(i), _bytes(10));
      }
      await first.read(_key(0));
      await first.dispose();

      final second = await _openWith(makeSpy(), read);
      await second.runLifecycle(bucket: 'cache');

      expect((await second.listKeys('')).toList()..sort(), [
        _key(0),
        for (var i = 11; i < 20; i++) _key(i),
      ]);
    });

    test('without the record the same object is evicted', () async {
      final first = await _openWith(makeSpy(), read);
      for (var i = 0; i < 20; i++) {
        await first.write(_key(i), _bytes(10));
      }
      await first.read(_key(0));
      // The record is removed with everything else by a bucket clear, and the
      // objects are written again.
      await first.dispose();
      final clear = makeSpy();
      await clear.deletePrefix('');
      final second = await _openWith(clear, read);
      for (var i = 0; i < 20; i++) {
        await second.write(_key(i), _bytes(10));
      }

      await second.runLifecycle(bucket: 'cache');

      expect(await second.exists(_key(0)), isFalse);
    });

    test('after a restart with enforceOnWrite, writes under the limit list '
        'nothing, and a write over it makes one pass', () async {
      final first = await _openWith(makeSpy(), enforcing);
      for (var i = 0; i < 5; i++) {
        await first.write(_key(i), _bytes(10));
      }
      expect(await first.storedBytes(), 50);
      await first.dispose();

      final spy = makeSpy();
      final second = await _openWith(spy, enforcing);
      for (var i = 5; i < 8; i++) {
        await second.write(_key(i), _bytes(10));
      }
      await cellarOpenPassesIdle(second);
      // The open pass walks once; the writes under the limit list nothing.
      expect(spy.walks, 1, reason: 'writes under the limit list nothing');

      for (var i = 8; i < 11; i++) {
        await second.write(_key(i), _bytes(10));
      }
      await second.runLifecycle(bucket: 'cache');
      expect(spy.walks, greaterThan(0));
      expect(await second.storedBytes(), lessThanOrEqualTo(100));
    });

    test('after a restart storedBytes counts once and is then known', () async {
      final first = await _openWith(makeSpy(), enforcing);
      for (var i = 0; i < 5; i++) {
        await first.write(_key(i), _bytes(10));
      }
      expect(await first.storedBytes(), 50);
      await first.dispose();

      final spy = makeSpy();
      final second = await _openWith(spy, enforcing);
      // The open pass walks once, and that walk counts the bytes. The pass
      // is serialised behind open, so its walk starts after open has returned.
      await cellarOpenPassesIdle(second);
      expect(spy.walks, 1);
      expect(await second.storedBytes(), 50);
      final counted = spy.walks;
      expect(counted, 1);
      await second.write(_key(9), _bytes(10));
      expect(await second.storedBytes(), 60);
      expect(spy.walks, counted, reason: 'known after one count');
    });

    test('a stale record: the first pass corrects the estimate and evicts '
        'nothing the rule would keep', () async {
      final first = await _openWith(makeSpy(), read);
      for (var i = 0; i < 5; i++) {
        await first.write(_key(i), _bytes(10));
      }
      await first.read(_key(0));
      await first.dispose();

      // Objects written without a save: a process that died.
      final raw = makeSpy();
      for (var i = 10; i < 25; i++) {
        await raw.write(_key(i), _bytes(10));
      }
      final second = await _openWith(raw, read);
      await second.runLifecycle(bucket: 'cache');

      expect(await second.exists(_key(0)), isTrue);
      final left = await _listed(second);
      expect(left, lessThanOrEqualTo(100));
      expect(await second.storedBytes(), left);
    });

    test('records that do not parse, hold a version below this build or give '
        'sets of the wrong size are ignored without an error, and replaced by '
        'the next save', () async {
      final good = BucketState(
        bits: 1024,
        current: Uint8List(128),
        previous: Uint8List(128),
        turnBytes: 0,
        estimate: 0,
        objects: 0,
      );
      final wrongSize = BucketState(
        bits: 1024,
        current: Uint8List(8),
        previous: Uint8List(8),
        turnBytes: 0,
        estimate: 0,
        objects: 0,
      );
      final bad = <String, Uint8List>{
        'not json': Uint8List.fromList('not json'.codeUnits),
        'a version below this build': Uint8List.fromList(
          String.fromCharCodes(good.toBytes())
              .replaceFirst('"v":1', '"v":0')
              .codeUnits,
        ),
        'sets of the wrong size': wrongSize.toBytes(),
        'bits that are no power of two': Uint8List.fromList(
          String.fromCharCodes(good.toBytes())
              .replaceFirst('"bits":1024', '"bits":1000')
              .codeUnits,
        ),
      };
      for (final MapEntry(key: name, value: record) in bad.entries) {
        make = newStore();
        final spy = makeSpy();
        await spy.write(keys.stateKey, record);
        final errors = <String?>[];
        final cellar = _cellar(spy, read, errors: errors);
        await cellar.open();
        await cellar.write('a', _bytes(5));
        expect(errors, isEmpty, reason: name);
        await cellar.dispose();

        final saved = BucketState.parse(await spy.read(keys.stateKey));
        expect(saved, isNotNull, reason: '$name was replaced');
        expect(saved!.bits, 1024, reason: name);
      }
    });

    test('a record of a higher version is left as it is, byte for byte, by an '
        'open, a write and a close', () async {
      final good = BucketState(
        bits: 1024,
        current: Uint8List(128),
        previous: Uint8List(128),
        turnBytes: 0,
        estimate: 0,
        objects: 0,
      );
      final newer = Uint8List.fromList(
        String.fromCharCodes(good.toBytes())
            .replaceFirst('"v":1', '"v":2')
            .codeUnits,
      );
      make = newStore();
      final spy = makeSpy();
      await spy.write(keys.stateKey, newer);
      final cellar = _cellar(spy, read);
      await cellar.open();
      await cellar.write('a', _bytes(5));
      await cellar.dispose();

      expect(await spy.read(keys.stateKey), newer);
    });

    test('G8: a record of another version or garbage is dropped, never '
        'parsed: the bucket is counted again and nothing throws', () async {
      final good = BucketState(
        bits: 1024,
        current: Uint8List(128),
        previous: Uint8List(128),
        turnBytes: 9000,
        estimate: 9000,
        objects: 9000,
        lastPassAt: DateTime.utc(2020),
        believed: DateTime.utc(2020),
      );
      Uint8List withTime(String name, int was, String now) {
        final text = String.fromCharCodes(good.toBytes());
        expect(text, contains('"$name":$was'));
        return Uint8List.fromList(
          text.replaceFirst('"$name":$was', '"$name":$now').codeUnits,
        );
      }

      final records = <String, Uint8List>{
        'a last pass that no DateTime holds': withTime(
          'lastPassAt',
          1577836800000,
          '8640000000000001',
        ),
        'a clock that no DateTime holds': withTime(
          'believed',
          1577836800000000,
          '9000000000000000000',
        ),
        'another version': Uint8List.fromList(
          String.fromCharCodes(good.toBytes())
              .replaceFirst('"v":1', '"v":2')
              .codeUnits,
        ),
        'garbage': Uint8List.fromList('not a record'.codeUnits),
      };
      for (final MapEntry(key: name, value: record) in records.entries) {
        expect(BucketState.parse(record), isNull, reason: '$name is dropped');
        make = newStore();
        final spy = makeSpy();
        await spy.write(keys.stateKey, record);
        final errors = <String?>[];
        final cellar = _cellar(spy, enforcing, errors: errors);
        await cellar.open();
        for (var i = 0; i < 3; i++) {
          await cellar.write(_key(i), _bytes(10));
        }
        expect(errors, isEmpty, reason: name);
        expect(await cellar.storedBytes(), 30, reason: name);
        await cellar.dispose();
      }
    });

    test('close saves a pending record, then disposes: no call reaches the '
        'store after it returns', () async {
      if (fakeTime) {
        await runFakeTime((time) async {
          final spy = _Spy(make());
          final cellar = Cellar.withBackends(
            {'cache': spy},
            defaultBucket: 'cache',
            lifecycles: {'cache': read},
          );
          try {
            await cellar.open();
            await cellar.write('a', _bytes(5));
            // The open pass's save runs in the bucket's queue; wait for it, so
            // the mark below is the only change still pending at close.
            await spy.stateWritesDoneAt(1);
            await cellar.read('a');
            final before = spy.stateWrites;

            await cellar.dispose();
            spy.closed = true;
            expect(time.pendingTimers, isEmpty);
            await time.elapse(const Duration(days: 60));

            expect(
              spy.stateWrites,
              before + 1,
              reason: 'close saved the pending mark',
            );
            expect(spy.callsAfterClose, isEmpty);
          } finally {
            await spy.dispose();
          }
        });
        return;
      }
      final spy = makeSpy();
      final cellar = await _openWith(spy, read);
      await cellar.write('a', _bytes(5));
      // The open pass's save runs in the bucket's queue; wait for it, so the
      // mark below is the only change still pending at close.
      await spy
          .stateWritesDoneAt(1)
          .boundedStep(const Duration(seconds: 5), 'the open pass saves');
      await cellar.read('a');
      final before = spy.stateWrites;

      await cellar.dispose();
      spy.closed = true;

      expect(
        spy.stateWrites,
        before + 1,
        reason: 'close saved the pending mark',
      );
      expect(spy.callsAfterClose, isEmpty);
    }, timeout: t(10));

    test('close with nothing pending saves nothing', () async {
      final spy = makeSpy();
      final cellar = await _openWith(spy, read);
      // The open pass's save is the only one: wait for it, so no change is
      // pending when the cellar closes.
      await spy
          .stateWritesDoneAt(1)
          .boundedStep(const Duration(seconds: 5), 'the open pass saves');
      final before = spy.stateWrites;

      await cellar.dispose();

      expect(spy.stateWrites, before, reason: 'nothing changed since the save');
    }, timeout: t(10));

    test('a bucket that clears on open loads and saves nothing, and one with '
        'neither order nor enforceOnWrite never touches the key', () async {
      final clearing = makeSpy();
      final cellar = await _openWith(
        clearing,
        const Lifecycle(
          maxBytes: 100,
          enforceOnWrite: true,
          clearOnOpen: true,
          order: EvictionOrder.unreadFirst,
          runInterval: Duration(days: 30),
        ),
      );
      await cellar.write('a', _bytes(5));
      await cellar.read('a');
      await cellar.dispose();
      expect(clearing.stateCalls, isEmpty);

      final plain = makeSpy();
      final other = await _openWith(
        plain,
        const Lifecycle(maxBytes: 100, runInterval: Duration(days: 30)),
      );
      await other.write('a', _bytes(5));
      await other.read('a');
      await other.runLifecycle(bucket: 'cache');
      await other.dispose();
      expect(plain.stateCalls, isEmpty);
    });

    test('the record is no object: not counted by storedBytes, and removed '
        'by deletePrefix of the empty prefix', () async {
      final spy = makeSpy();
      final cellar = await _openWith(spy, read);
      await cellar.write('a', _bytes(5));
      await cellar.read('a');
      await cellar.dispose();
      expect(await spy.exists(keys.stateKey), isTrue);

      final again = await _openWith(spy, read);
      expect(await again.storedBytes(), await _listed(again));
      expect(await again.storedBytes(), 5);
      expect(await again.listKeys(''), ['a']);
      await again.deletePrefix('');
      expect(await spy.exists(keys.stateKey), isFalse);
    });
  });
}

Future<Cellar> _openWith(_Spy spy, Lifecycle lifecycle) async {
  final cellar = _cellar(spy, lifecycle);
  await cellar.open();
  return cellar;
}

/// The timer that saves the record, over an in-memory store.
void runStateTimerBattery() {
  group('state record: the save timer', () {
    (_Spy, LifecycleRunner, List<Object>) rig({Clock? clock}) {
      final spy = _Spy(InMemoryBackend());
      final errors = <Object>[];
      final runner = LifecycleRunner(
        clock: clock,
        stateInterval: const Duration(milliseconds: 50),
        onLifecycleError: (failure) => errors.add(failure.error),
      );
      runner.register(
        'b',
        StorageScope(spy),
        const Lifecycle(
          maxBytes: 100,
          order: EvictionOrder.unreadFirst,
          runInterval: Duration(days: 30),
        ),
      );
      addTearDown(runner.dispose);
      return (spy, runner, errors);
    }

    test('one save follows a change after the interval, and none follows '
        'without a change', () async {
      await runFakeTime((time) async {
        final (spy, runner, _) = rig(clock: time.clock(DateTime.utc(2026)));
        await time.elapse(const Duration(milliseconds: 150));
        expect(spy.stateWrites, 0, reason: 'an idle bucket saves nothing');

        runner.noteRead('b', 'a');
        expect(spy.stateWrites, 0, reason: 'not before the interval');
        await time.elapse(const Duration(milliseconds: 49));
        expect(spy.stateWrites, 0, reason: 'not before the interval');
        await time.elapse(const Duration(milliseconds: 1));
        expect(spy.stateWrites, 1);
        await time.elapse(const Duration(milliseconds: 200));
        expect(spy.stateWrites, 1);

        runner.noteRead('b', 'a');
        await time.elapse(const Duration(milliseconds: 200));
        expect(spy.stateWrites, 1, reason: 'the same bit changes nothing');

        runner.noteRead('b', 'another');
        await time.elapse(const Duration(milliseconds: 49));
        expect(spy.stateWrites, 1, reason: 'not before the second interval');
        await time.elapse(const Duration(milliseconds: 1));
        expect(spy.stateWrites, 2);
        await time.elapse(const Duration(milliseconds: 200));
        expect(spy.stateWrites, 2);
      });
    });

    test('a failed save reaches onLifecycleError, and the next change saves '
        'again', () async {
      await runFakeTime((time) async {
        final (spy, runner, errors) = rig(
          clock: time.clock(DateTime.utc(2026)),
        );
        spy.failStateWrite = true;
        runner.noteRead('b', 'a');
        await time.elapse(const Duration(milliseconds: 50));
        expect(errors.single, isA<StateError>());
        expect(spy.stateWrites, 1, reason: 'no retry without a change');
        await time.elapse(const Duration(milliseconds: 200));
        expect(spy.stateWrites, 1, reason: 'no retry without a change');

        spy.failStateWrite = false;
        runner.noteRead('b', 'second');
        await time.elapse(const Duration(milliseconds: 49));
        expect(spy.stateWrites, 1, reason: 'not before the interval');
        await time.elapse(const Duration(milliseconds: 1));
        expect(spy.stateWrites, 2);
        await time.elapse(const Duration(milliseconds: 100));
        expect(spy.stateWrites, 2);
        expect(await StorageScope(spy).readState(), isNotNull);
      });
    });
  });
}
