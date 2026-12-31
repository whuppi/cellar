import 'dart:async';

import 'package:cellar/backend.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show ChunkedBackendUpgrade, chunkedBackendUpgradeDrained;
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../harness/heard_by_zone.dart';
import '../harness/in_memory_backend.dart';
import '../harness/memory_key_locks.dart';
import '../harness/timeouts.dart';
import 'chunk_drain_race_battery.dart'
    show GatedStore, PausedStream, keysOf, writeOldTwoChunks;

/// The error a removal raises that is no storage error.
final StateError _fault = StateError('a fault that is no storage error');

/// An old store whose chunk deletes raise `_fault` once `armed` is set, and wait
/// for `held` before that when it is there.
final class _FaultyDelete extends ForwardingBackend {
  _FaultyDelete(super.inner);

  bool armed = false;
  Completer<void>? held;

  /// Completes when the first delete is about to raise it.
  final Completer<void> met = Completer();

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    if (armed && key.endsWith('__g0__c0')) {
      if (!met.isCompleted) met.complete();
      await held?.future;
      throw _fault;
    }
    await inner.delete(key, ifMatch: ifMatch);
  }
}

/// A layer whose drain is over and whose one key is deleted while a stream of it
/// is open: the removal of its chunks is owed to the end of the stream.
Future<({_FaultyDelete old, ChunkedBackendUpgrade up, PausedStream paused})>
_owedRemoval(InMemoryBackend inner) async {
  await writeOldTwoChunks(inner, 'k', 0);
  final old = _FaultyDelete(inner);
  final current = GatedStore(InMemoryBackend())..refuseWrites = true;
  final up = ChunkedBackendUpgrade(oldStore: old, current: current);
  final paused = PausedStream(up.readStream('k'));
  await paused.ready;
  await up.delete('k');
  await chunkedBackendUpgradeDrained(up);
  return (old: old, up: up, paused: paused);
}

/// The next open of the old store [inner] removes all that is left in it.
Future<void> _nextOpenFinishes(InMemoryBackend inner) async {
  expect(await keysOf(inner), isNotEmpty);
  final next = ChunkedBackendUpgrade(
    oldStore: inner,
    current: InMemoryBackend(),
  );
  await chunkedBackendUpgradeDrained(next);
  expect(await keysOf(inner), isEmpty);
  await next.dispose();
}

Future<void> _turns([int count = 60]) async {
  for (var i = 0; i < count; i++) {
    await eventLoopTurn();
  }
}

/// The proofs of the upgrade's background work: a stream that ends after
/// `dispose` began leaves the owed removal for the next open, and an error that is
/// no storage error, in a removal or in the drain, is heard once. Then its hearing
/// callbacks: one that throws fails no upgrade and no write.
void runChunkGuardBattery() {
  group('a hearing callback of the upgrade that throws', () {
    test(
      'an onNotice goes to the zone once, and the upgrade is whole',
      () async {
        final old = InMemoryBackend(keyLocks: MemoryKeyLocks());
        await writeOldTwoChunks(old, 'k', 0);
        final current = InMemoryBackend();
        final heard = await heardByZone(() async {
          final up = ChunkedBackendUpgrade(
            oldStore: old,
            current: current,
            onNotice: (notice) => throw StateError(notice.message),
          );
          await chunkedBackendUpgradeDrained(up);
          expect(await up.read('k'), [1, 2, 3, 4]);
          await up.dispose();
        });
        expect(heard, [
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('1 were moved'),
          ),
        ]);
        expect(await current.read('k'), [1, 2, 3, 4]);
        expect(await keysOf(old), isEmpty);
      },
      timeout: t(30),
    );

    test(
      'an onProgress goes to the zone once for each call, and the write '
      'over an old object whose key has an old record\'s shape lands',
      () async {
        final store = InMemoryBackend(keyLocks: MemoryKeyLocks());
        // One store for both sides, so this object cannot move and is written
        // where it is.
        await writeOldTwoChunks(store, 'k__g0__c0', 0);
        final up = ChunkedBackendUpgrade(oldStore: store, current: store);
        addTearDown(up.dispose);
        await chunkedBackendUpgradeDrained(up);
        final heard = await heardByZone(
          () => up.writeStream(
            'k__g0__c0',
            Stream.fromIterable([
              [1, 2],
              [3],
            ]),
            WriteOptions(
              onProgress: (written, total) => throw StateError('no'),
            ),
          ),
        );
        expect(heard, hasLength(2));
        expect(await up.read('k__g0__c0'), [1, 2, 3]);
      },
      timeout: t(30),
    );
  });

  group('background removals', () {
    test('a stream that ends after dispose began leaves the owed removal for '
        'the next open', () async {
      final old = InMemoryBackend(keyLocks: MemoryKeyLocks());
      await writeOldTwoChunks(old, 'k', 0);
      final current = GatedStore(InMemoryBackend())..refuseWrites = true;
      final up = ChunkedBackendUpgrade(oldStore: old, current: current);
      final paused = PausedStream(up.readStream('k'));
      await paused.ready;
      await up.delete('k');
      await up.dispose();
      expect(await paused.resumed(), [1, 2, 3, 4]);
      await _turns();
      expect(
        await keysOf(old),
        isNotEmpty,
        reason: 'the removal waits for the next open',
      );
      final next = ChunkedBackendUpgrade(
        oldStore: old,
        current: InMemoryBackend(),
      );
      await chunkedBackendUpgradeDrained(next);
      expect(await keysOf(old), isEmpty);
      await next.dispose();
    }, timeout: t(30));

    test('an error that is no storage error, raised by a removal that a '
        'stream ended, reaches the zone', () async {
      final inner = InMemoryBackend(keyLocks: MemoryKeyLocks());
      final errors = await heardByZone(() async {
        final (:old, :up, :paused) = await _owedRemoval(inner);
        old.armed = true;
        await paused.resumed();
        await _turns();
        await up.dispose();
      });
      expect(errors, hasLength(1));
      expect(identical(errors.single, _fault), isTrue);
      await _nextOpenFinishes(inner);
    }, timeout: t(30));

    test('and is thrown by a dispose that waits for the removal, which the '
        'zone then does not hear', () async {
      final inner = InMemoryBackend(keyLocks: MemoryKeyLocks());
      late final ChunkedBackendUpgrade layer;
      final errors = await heardByZone(() async {
        final (:old, :up, :paused) = await _owedRemoval(inner);
        layer = up;
        old
          ..armed = true
          ..held = Completer();
        await paused.resumed();
        await old.met.future;
        final disposed = expectLater(up.dispose(), throwsA(same(_fault)));
        await _turns();
        old.held!.complete();
        await disposed;
        await _turns();
      });
      expect(errors, isEmpty);
      expect(layer.isDisposed, isTrue);
      await _nextOpenFinishes(inner);
    }, timeout: t(30));
  });

  group('an error of the drain that is no storage error', () {
    test('reaches the zone once, every call and the dispose work on, and the '
        'next sweep moves what is left', () async {
      final inner = InMemoryBackend(keyLocks: MemoryKeyLocks());
      for (final key in ['k', 'z']) {
        await writeOldTwoChunks(inner, key, 0);
      }
      final old = _FaultyDelete(inner)..armed = true;
      final current = InMemoryBackend();
      final errors = await heardByZone(() async {
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        await old.met.future;
        await _turns();
        expect(await up.read('k'), [1, 2, 3, 4]);
        expect(await up.read('z'), [1, 2, 3, 4]);
        old.armed = false;
        await up.capabilities.leftovers!.sweep();
        expect(await keysOf(inner), isEmpty);
        expect(await current.read('z'), [1, 2, 3, 4]);
        await up.dispose();
      });
      expect(errors, [same(_fault)]);
    }, timeout: t(30));

    test('is thrown by a dispose that waits for the drain, which the zone then '
        'does not hear, and the next open finishes the move', () async {
      final inner = InMemoryBackend(keyLocks: MemoryKeyLocks());
      await writeOldTwoChunks(inner, 'k', 0);
      final old = _FaultyDelete(inner)
        ..armed = true
        ..held = Completer();
      final errors = await heardByZone(() async {
        final up = ChunkedBackendUpgrade(
          oldStore: old,
          current: InMemoryBackend(),
        );
        await old.met.future;
        final disposed = expectLater(up.dispose(), throwsA(same(_fault)));
        await _turns();
        old.held!.complete();
        await disposed;
        await _turns();
        expect(up.isDisposed, isTrue);
      });
      expect(errors, isEmpty);
      await _nextOpenFinishes(inner);
    }, timeout: t(30));
  });
}
