import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show ChunkedBackendUpgrade, chunkedBackendUpgradeDrained;
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/upgrade_drain.dart'
    show debugAfterMoveWrite, debugBeforeMoveWrite, debugBeforeOldRead;
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/memory_key_locks.dart';
import '../harness/timeouts.dart';
import 'chunk_drain_race_battery.dart'
    show GatedStore, PausedStream, keysOf, writeOldTwoChunks;

/// A pause at one point of one key: it says when it arrives, and waits until it
/// is released.
final class _Pause {
  _Pause(this.key);

  final String key;
  final Completer<void> arrived = Completer<void>();
  final Completer<void> released = Completer<void>();
}

_Pause? _beforeMove;
_Pause? _afterMove;
final List<_Pause> _reads = [];

Future<void> _hold(_Pause? gate, String key) async {
  if (gate == null || gate.key != key) return;
  gate.arrived.complete();
  await gate.released.future;
}

Future<void> _turns([int count = 60]) async {
  for (var i = 0; i < count; i++) {
    await eventLoopTurn();
  }
}

/// An old store that counts the heads of manifests and fails the one it is
/// told to, with a read error.
final class _ScriptedHeads extends ForwardingBackend {
  _ScriptedHeads(super.inner);

  int manifestHeads = 0;
  int? failAt;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<ObjectInfo?> head(String key) async {
    if (key.endsWith('__manifest')) {
      manifestHeads++;
      if (manifestHeads == failAt) throw ReadError(key, cause: 'scripted');
    }
    return inner.head(key);
  }
}

/// Lock takes of a table, by key and space, so a test can see which keys
/// took a lock.
final class _CountingLocks implements KeyLocks {
  _CountingLocks(this.inner);

  final KeyLocks inner;
  final List<(String, KeyLockSpace)> takes = [];

  @override
  Future<KeyLock?> take(
    String key,
    KeyLockSpace space, {
    required bool exclusive,
    required bool wait,
  }) {
    takes.add((key, space));
    return inner.take(key, space, exclusive: exclusive, wait: wait);
  }
}

Uint8List _bytes(List<int> values) => Uint8List.fromList(values);

/// The keys of old records under [store].
Future<List<String>> _records(StorageBackend store) async => [
  for (final key in await keysOf(store))
    if (key.contains('__')) key,
];

/// Key locks whose shared holds fail, as they do where a lock file cannot be
/// made. Exclusive holds pass through to [_inner].
final class _SharedRefused implements KeyLocks {
  _SharedRefused(this._inner);

  final KeyLocks _inner;

  @override
  Future<KeyLock?> take(
    String key,
    KeyLockSpace space, {
    required bool exclusive,
    required bool wait,
  }) async {
    if (!exclusive) throw WriteError(key, cause: 'a lock file cannot be made');
    return _inner.take(key, space, exclusive: exclusive, wait: wait);
  }
}

void runChunkPinBattery() {
  group('the pins of the chunk layer', () {
    setUp(() {
      debugBeforeMoveWrite = (key) => _hold(_beforeMove, key);
      debugAfterMoveWrite = (key) => _hold(_afterMove, key);
      debugBeforeOldRead = (key) async {
        if (_reads.isEmpty) return;
        final gate = _reads.removeAt(0);
        await _hold(gate, key);
      };
    });

    tearDown(() {
      debugBeforeMoveWrite = null;
      debugAfterMoveWrite = null;
      debugBeforeOldRead = null;
      _beforeMove = null;
      _afterMove = null;
      _reads.clear();
    });

    test('a stream and a read of an old object run while the drain is held, '
        'with no key locks', () async {
      final old = InMemoryBackend();
      final current = InMemoryBackend();
      await writeOldTwoChunks(old, 'k', 0);
      final gate = _Pause('k');
      _beforeMove = gate;
      final mover = ChunkedBackendUpgrade(oldStore: old, current: current);
      await gate.arrived.future;
      expect(await mover.read('k'), [1, 2, 3, 4]);
      final paused = PausedStream(mover.readStream('k'));
      await paused.ready;
      expect(await paused.resumed(), [1, 2, 3, 4]);
      gate.released.complete();
      await chunkedBackendUpgradeDrained(mover);
      await mover.dispose();
    }, timeout: t(30));

    test('a read of a key that has no object takes no lock', () async {
      final table = MemoryKeyLocks();
      final spy = _CountingLocks(table);
      final old = InMemoryBackend(keyLocks: spy);
      final current = GatedStore(InMemoryBackend())..refuseWrites = true;
      await writeOldTwoChunks(old, 'k', 0);
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      await chunkedBackendUpgradeDrained(up);
      expect(await up.read('k'), [1, 2, 3, 4]);
      expect(
        spy.takes.where((take) => take.$2 == KeyLockSpace.pins),
        hasLength(1),
        reason: 'a read of an old object takes its shared pin',
      );
      await _turns();
      spy.takes.clear();
      await expectLater(
        up.read('missing'),
        throwsA(isA<ObjectNotFoundError>()),
      );
      expect(await up.exists('missing'), isFalse);
      await expectLater(
        up.readStream('missing').toList(),
        throwsA(isA<ObjectNotFoundError>()),
      );
      expect(spy.takes, isEmpty, reason: 'no object, no lock');
      await up.dispose();
    }, timeout: t(30));

    test(
      'a buffered read whose shared pin cannot be taken answers the new object '
      'when another instance replaces the object after its manifest was chosen',
      () async {
        final table = MemoryKeyLocks();
        final shared = InMemoryBackend();
        final old = InMemoryBackend(keyLocks: _SharedRefused(table));
        await writeOldTwoChunks(old, 'k', 0);
        final reader = ChunkedBackendUpgrade(
          oldStore: old,
          current: GatedStore(shared)..refuseWrites = true,
        );
        await chunkedBackendUpgradeDrained(reader);
        final other = ChunkedBackendUpgrade(oldStore: old, current: shared);
        var replaced = false;
        debugBeforeOldRead = (key) async {
          if (replaced) return;
          replaced = true;
          await other.write('k', Uint8List.fromList([7, 7]));
        };
        expect(await reader.read('k'), [7, 7]);
        expect(
          replaced,
          isTrue,
          reason: 'the replacement ran after the choice',
        );
        await other.dispose();
        await reader.dispose();
        expect(await keysOf(old), isEmpty);
      },
      timeout: t(30),
    );

    test('a streamed write whose change lock another holds finishes without '
        'failing: the old side waits for the sweep', () async {
      final table = MemoryKeyLocks(lockWait: const Duration(milliseconds: 100));
      final old = InMemoryBackend(keyLocks: table);
      final current = InMemoryBackend();
      await writeOldTwoChunks(old, 'k', 0);
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      await chunkedBackendUpgradeDrained(up);
      // A current object beside a full stale manifest: the state a streamed
      // write over the key leaves a finish to do.
      await writeOldTwoChunks(old, 'k', 1);
      KeyLock? outside;
      Stream<List<int>> body() async* {
        yield [9, 9];
        outside = await table.take(
          'k',
          KeyLockSpace.change,
          exclusive: true,
          wait: false,
        );
        yield [9, 9];
      }

      await up.writeStream('k', body());
      expect(outside, isNotNull, reason: 'the test held the change lock');
      expect(await up.read('k'), [9, 9, 9, 9]);
      expect(await _records(old), isNotEmpty, reason: 'the old side waits');
      await outside!.release();
      await up.capabilities.leftovers!.sweep();
      expect(await _records(old), isEmpty);
      expect(await up.read('k'), [9, 9, 9, 9]);
      await up.dispose();
    }, timeout: t(30));

    test(
      'a move whose record step fails answers left, and the copy stands',
      () async {
        final scripted = _ScriptedHeads(InMemoryBackend());
        final current = InMemoryBackend();
        await writeOldTwoChunks(scripted, 'k', 0);
        debugAfterMoveWrite = (key) async {
          if (key != 'k') return;
          scripted.failAt = scripted.manifestHeads + 2;
        };
        final up = ChunkedBackendUpgrade(oldStore: scripted, current: current);
        await chunkedBackendUpgradeDrained(up);
        expect(await up.read('k'), [1, 2, 3, 4]);
        await up.capabilities.leftovers!.sweep();
        expect(await _records(scripted), isEmpty);
        expect(await up.read('k'), [1, 2, 3, 4]);
        await up.dispose();
      },
      timeout: t(30),
    );

    test('a drain that finds a key held by another instance leaves it for the '
        'sweep, which moves it', () async {
      final table = MemoryKeyLocks();
      final old = InMemoryBackend(keyLocks: table);
      final current = InMemoryBackend();
      await writeOldTwoChunks(old, 'k', 0);
      final hold = await table.take(
        'k',
        KeyLockSpace.change,
        exclusive: true,
        wait: false,
      );
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      await chunkedBackendUpgradeDrained(up);
      expect(await _records(old), isNotEmpty, reason: 'busy: left for later');
      await hold!.release();
      await up.capabilities.leftovers!.sweep();
      expect(await _records(old), isEmpty);
      expect(await up.read('k'), [1, 2, 3, 4]);
      await up.dispose();
    }, timeout: t(30));

    test(
      'a read of a current object reads no old record and ends no pin',
      () async {
        final old = _ScriptedHeads(InMemoryBackend());
        final current = InMemoryBackend();
        await current.write('plain', _bytes([1, 2]));
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(up);
        old.manifestHeads = 0;
        expect(await up.read('plain'), [1, 2]);
        await _turns();
        expect(old.manifestHeads, 0);
        await up.dispose();
      },
      timeout: t(30),
    );

    test('a read paused in one instance survives two rewrites of its object in '
        'the other', () async {
      final store = InMemoryBackend(keyLocks: MemoryKeyLocks());
      const key = 'a__g0__c0';
      await writeOldTwoChunks(store, key, 0);
      final first = ChunkedBackendUpgrade(oldStore: store, current: store);
      final second = ChunkedBackendUpgrade(oldStore: store, current: store);
      await chunkedBackendUpgradeDrained(first);
      await chunkedBackendUpgradeDrained(second);
      await second.replaceMetadata(key, metadata: {'n': '1'});
      final first0 = _Pause(key);
      final first1 = _Pause(key);
      _reads
        ..add(first0)
        ..add(first1);
      final read = first.read(key);
      await first0.arrived.future;
      await second.replaceMetadata(key, metadata: {'n': '2'});
      first0.released.complete();
      await Future.any<void>([
        first1.arrived.future,
        read.then<void>((_) {}, onError: (Object _) {}),
      ]);
      if (first1.arrived.isCompleted) {
        await second.replaceMetadata(key, metadata: {'n': '3'});
        first1.released.complete();
      }
      expect(await read, [1, 2, 3, 4]);
      await first.dispose();
      await second.dispose();
    }, timeout: t(30));

    test('a read paused in one instance survives two rewrites of its object by '
        'the same instance', () async {
      final store = InMemoryBackend(keyLocks: MemoryKeyLocks());
      const key = 'a__g0__c0';
      await writeOldTwoChunks(store, key, 0);
      final up = ChunkedBackendUpgrade(oldStore: store, current: store);
      await chunkedBackendUpgradeDrained(up);
      await up.replaceMetadata(key, metadata: {'n': '1'});
      final first0 = _Pause(key);
      final first1 = _Pause(key);
      _reads
        ..add(first0)
        ..add(first1);
      final read = up.read(key);
      await first0.arrived.future;
      await up.replaceMetadata(key, metadata: {'n': '2'});
      first0.released.complete();
      await Future.any<void>([
        first1.arrived.future,
        read.then<void>((_) {}, onError: (Object _) {}),
      ]);
      if (first1.arrived.isCompleted) {
        await up.replaceMetadata(key, metadata: {'n': '3'});
        first1.released.complete();
      }
      expect(await read, [1, 2, 3, 4]);
      await up.dispose();
    }, timeout: t(30));

    test('a stream paused with no key locks keeps its bytes while the drain '
        'runs on', () async {
      final old = InMemoryBackend();
      final current = InMemoryBackend();
      await writeOldTwoChunks(old, 'k', 0);
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      final paused = PausedStream(up.readStream('k'));
      await paused.ready;
      await chunkedBackendUpgradeDrained(up);
      expect(await paused.resumed(), [1, 2, 3, 4]);
      await up.dispose();
    }, timeout: t(30));
  });
}
