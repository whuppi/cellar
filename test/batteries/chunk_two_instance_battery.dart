import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show ChunkedBackendUpgrade, chunkedBackendUpgradeDrained;
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/upgrade_drain.dart'
    show debugAfterMoveWrite, debugBeforeMoveWrite;
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/testing.dart' show KeyLocksStack;
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/key_locks_run.dart';
import '../harness/memory_key_locks.dart';
import '../harness/timeouts.dart';
import 'chunk_drain_race_battery.dart'
    show GatedStore, PausedStream, keysOf, writeOldTwoChunks;

/// The stores two instances run over. The first instance has `oldFirst` and
/// `currentFirst`; the second has `oldSecond` and `currentSecond`. The pair
/// may share objects, or be two backends of one folder. `gates` are the
/// wrappers of the current stores: setting `refuseWrites` on them keeps an
/// old object where it is, so a test can read or remove it.
typedef TwoStores = ({
  StorageBackend oldFirst,
  StorageBackend currentFirst,
  StorageBackend oldSecond,
  StorageBackend currentSecond,
  List<GatedStore> gates,
  Future<void> Function() close,
});

/// A pause of the drain's move of `k`, at [point]: `before` is after the old
/// object is read and before its copy is written, `after` is after the copy is
/// checked and before its old side goes.
final class _Gate {
  _Gate(this.point);

  final String point;
  final Completer<void> arrived = Completer<void>();
  final Completer<void> released = Completer<void>();
}

_Gate? _gate;

_Gate _pauseNextMove(String point) => _gate = _Gate(point);

Future<void> _at(String key, String point) async {
  final gate = _gate;
  if (gate == null || gate.point != point) return;
  _gate = null;
  gate.arrived.complete();
  await gate.released.future;
}

/// Lets the event loop turn a number of times, so every call that can finish
/// has done so.
Future<void> _turns([int count = 60]) async {
  for (var i = 0; i < count; i++) {
    await eventLoopTurn();
  }
}

Uint8List _bytes(List<int> values) => Uint8List.fromList(values);

/// The keys of old records under [store]. On a folder the current objects are
/// listed too, so a record's key is the one with the reserved `__` shape.
Future<List<String>> _records(StorageBackend store) async => [
  for (final key in await keysOf(store))
    if (key.contains('__')) key,
];

void runChunkTwoInstanceBattery(
  String label,
  Future<TwoStores> Function() fresh,
) {
  group('two instances of one old store, $label', () {
    setUp(() {
      debugBeforeMoveWrite = (key) => _at(key, 'before');
      debugAfterMoveWrite = (key) => _at(key, 'after');
    });

    tearDown(() {
      debugBeforeMoveWrite = null;
      debugAfterMoveWrite = null;
      _gate = null;
    });

    test('a delete waits while a move of the key is paused in the other '
        'instance, then the object is gone', () async {
      final s = await fresh();
      try {
        await writeOldTwoChunks(s.oldFirst, 'k', 0);
        final gate = _pauseNextMove('before');
        final mover = ChunkedBackendUpgrade(
          oldStore: s.oldFirst,
          current: s.currentFirst,
        );
        await gate.arrived.future;
        final other = ChunkedBackendUpgrade(
          oldStore: s.oldSecond,
          current: s.currentSecond,
        );
        var deleted = false;
        final delete = other.delete('k').whenComplete(() => deleted = true);
        await _turns();
        expect(deleted, isFalse, reason: 'the delete waits for the move');
        gate.released.complete();
        await delete;
        await chunkedBackendUpgradeDrained(mover);
        expect(await other.exists('k'), isFalse);
        expect(await _records(s.oldSecond), isEmpty);
        await mover.dispose();
        await other.dispose();
      } finally {
        await s.close();
      }
    }, timeout: t(30));

    test('a write waits for a move paused after its copy, and the moved bytes '
        'are never read back as corrupt', () async {
      final s = await fresh();
      try {
        await writeOldTwoChunks(s.oldFirst, 'k', 0);
        final notices = <String>[];
        final gate = _pauseNextMove('after');
        final mover = ChunkedBackendUpgrade(
          oldStore: s.oldFirst,
          current: s.currentFirst,
          onNotice: (notice) => notices.add(notice.message),
        );
        await gate.arrived.future;
        final other = ChunkedBackendUpgrade(
          oldStore: s.oldSecond,
          current: s.currentSecond,
        );
        var written = false;
        final write = other
            .write('k', _bytes([9]))
            .whenComplete(() => written = true);
        await _turns();
        expect(written, isFalse, reason: 'the write waits for the move');
        gate.released.complete();
        await write;
        await chunkedBackendUpgradeDrained(mover);
        expect(await other.read('k'), [9]);
        expect(notices.where((n) => n.contains('could not')), isEmpty);
        await mover.dispose();
        await other.dispose();
      } finally {
        await s.close();
      }
    }, timeout: t(30));

    test('a streamed write waits for a move paused before its copy', () async {
      final s = await fresh();
      try {
        await writeOldTwoChunks(s.oldFirst, 'k', 0);
        final gate = _pauseNextMove('before');
        final mover = ChunkedBackendUpgrade(
          oldStore: s.oldFirst,
          current: s.currentFirst,
        );
        await gate.arrived.future;
        final other = ChunkedBackendUpgrade(
          oldStore: s.oldSecond,
          current: s.currentSecond,
        );
        var written = false;
        final write = other
            .writeStream('k', Stream.value([9]))
            .whenComplete(() => written = true);
        await _turns();
        expect(written, isFalse, reason: 'the stream waits for the move');
        gate.released.complete();
        await write;
        await chunkedBackendUpgradeDrained(mover);
        expect(await other.read('k'), [9]);
        await mover.dispose();
        await other.dispose();
      } finally {
        await s.close();
      }
    }, timeout: t(30));

    test('a metadata replace waits for a move paused before its copy, and '
        'keeps the new metadata', () async {
      final s = await fresh();
      try {
        await writeOldTwoChunks(s.oldFirst, 'k', 0);
        final gate = _pauseNextMove('before');
        final mover = ChunkedBackendUpgrade(
          oldStore: s.oldFirst,
          current: s.currentFirst,
        );
        await gate.arrived.future;
        final other = ChunkedBackendUpgrade(
          oldStore: s.oldSecond,
          current: s.currentSecond,
        );
        var replaced = false;
        final replace = other
            .replaceMetadata('k', metadata: {'a': 'b'})
            .whenComplete(() => replaced = true);
        await _turns();
        expect(replaced, isFalse, reason: 'the replace waits for the move');
        gate.released.complete();
        await replace;
        await chunkedBackendUpgradeDrained(mover);
        expect((await other.head('k'))!.metadata, {'a': 'b'});
        expect(await other.read('k'), [1, 2, 3, 4]);
        await mover.dispose();
        await other.dispose();
      } finally {
        await s.close();
      }
    }, timeout: t(30));

    test('a stream paused in one instance keeps its bytes while the other '
        'replaces and deletes; the stream finish cleans the removal', () async {
      final s = await fresh();
      try {
        await writeOldTwoChunks(s.oldFirst, 'k', 0);
        for (final gate in s.gates) {
          gate.refuseWrites = true;
        }
        final reader = ChunkedBackendUpgrade(
          oldStore: s.oldFirst,
          current: s.currentFirst,
        );
        final paused = PausedStream(reader.readStream('k'));
        await paused.ready;
        for (final gate in s.gates) {
          gate.refuseWrites = false;
        }
        final other = ChunkedBackendUpgrade(
          oldStore: s.oldSecond,
          current: s.currentSecond,
        );
        await other.replaceMetadata('k', metadata: {'m': '1'});
        expect((await other.head('k'))!.metadata, {'m': '1'});
        await other.delete('k');
        expect(await other.exists('k'), isFalse);
        expect(await paused.resumed(), [1, 2, 3, 4]);
        await reader.dispose();
        await other.dispose();
        expect(await _records(s.oldFirst), isEmpty);
      } finally {
        await s.close();
      }
    }, timeout: t(30));

    test('a drain skips a key whose change lock another instance holds, and '
        'a sweep tries it again', () async {
      final s = await fresh();
      try {
        await writeOldTwoChunks(s.oldFirst, 'k', 0);
        final gate = _pauseNextMove('before');
        final mover = ChunkedBackendUpgrade(
          oldStore: s.oldFirst,
          current: s.currentFirst,
        );
        await gate.arrived.future;
        final other = ChunkedBackendUpgrade(
          oldStore: s.oldSecond,
          current: s.currentSecond,
        );
        await chunkedBackendUpgradeDrained(other);
        expect(await other.exists('k'), isTrue);
        gate.released.complete();
        await chunkedBackendUpgradeDrained(mover);
        await other.capabilities.leftovers!.sweep();
        expect(await _records(s.oldSecond), isEmpty);
        expect(await other.read('k'), [1, 2, 3, 4]);
        await mover.dispose();
        await other.dispose();
      } finally {
        await s.close();
      }
    }, timeout: t(30));

    test('a delete with an etag and a write of the other instance: the write '
        'is never lost', () async {
      final s = await fresh();
      try {
        await writeOldTwoChunks(s.oldFirst, 'k', 0);
        for (final gate in s.gates) {
          gate.refuseWrites = true;
        }
        final first = ChunkedBackendUpgrade(
          oldStore: s.oldFirst,
          current: s.currentFirst,
        );
        final second = ChunkedBackendUpgrade(
          oldStore: s.oldSecond,
          current: s.currentSecond,
        );
        await chunkedBackendUpgradeDrained(first);
        await chunkedBackendUpgradeDrained(second);
        final etag = (await first.head('k'))!.etag;
        for (final gate in s.gates) {
          gate.refuseWrites = false;
        }
        final deleted = first
            .delete('k', ifMatch: etag)
            .then<Object?>((_) => null)
            .catchError((Object error) => error);
        final written = second.write('k', _bytes([9]));
        final deleteOutcome = await deleted;
        await written;
        expect(
          deleteOutcome == null || deleteOutcome is PreconditionFailedError,
          isTrue,
          reason: 'the delete succeeds or names its etag: $deleteOutcome',
        );
        expect(await first.read('k'), [9]);
        await first.dispose();
        await second.dispose();
      } finally {
        await s.close();
      }
    }, timeout: t(30));

    test(
      'two conditional writes with one etag: one wins, the other is refused',
      () async {
        final s = await fresh();
        try {
          await writeOldTwoChunks(s.oldFirst, 'k', 0);
          for (final gate in s.gates) {
            gate.refuseWrites = true;
          }
          final first = ChunkedBackendUpgrade(
            oldStore: s.oldFirst,
            current: s.currentFirst,
          );
          final second = ChunkedBackendUpgrade(
            oldStore: s.oldSecond,
            current: s.currentSecond,
          );
          await chunkedBackendUpgradeDrained(first);
          await chunkedBackendUpgradeDrained(second);
          final etag = (await first.head('k'))!.etag;
          for (final gate in s.gates) {
            gate.refuseWrites = false;
          }
          final a = first
              .write('k', _bytes([1]), WriteOptions(ifMatch: etag))
              .then<Object?>((_) => null)
              .catchError((Object error) => error);
          final b = second
              .write('k', _bytes([2]), WriteOptions(ifMatch: etag))
              .then<Object?>((_) => null)
              .catchError((Object error) => error);
          final outcomes = [await a, await b];

          expect(
            outcomes.where((o) => o == null),
            hasLength(1),
            reason: 'exactly one write wins: $outcomes',
          );
          expect(outcomes.whereType<PreconditionFailedError>(), hasLength(1));
          final winner = outcomes[0] == null ? 1 : 2;
          expect(await first.read('k'), [winner]);
          await first.dispose();
          await second.dispose();
        } finally {
          await s.close();
        }
      },
      timeout: t(30),
    );

    test('a metadata replace with an etag and a write of the other instance: '
        'the write is never lost', () async {
      final s = await fresh();
      try {
        await writeOldTwoChunks(s.oldFirst, 'k', 0);
        for (final gate in s.gates) {
          gate.refuseWrites = true;
        }
        final first = ChunkedBackendUpgrade(
          oldStore: s.oldFirst,
          current: s.currentFirst,
        );
        final second = ChunkedBackendUpgrade(
          oldStore: s.oldSecond,
          current: s.currentSecond,
        );
        await chunkedBackendUpgradeDrained(first);
        await chunkedBackendUpgradeDrained(second);
        final etag = (await first.head('k'))!.etag;
        for (final gate in s.gates) {
          gate.refuseWrites = false;
        }
        final replaced = first
            .replaceMetadata('k', metadata: {'x': '1'}, ifMatch: etag)
            .then<Object?>((_) => null)
            .catchError((Object error) => error);
        final written = second.write('k', _bytes([9]));
        final outcome = await replaced;
        await written;
        expect(
          outcome == null || outcome is PreconditionFailedError,
          isTrue,
          reason: 'the replace succeeds or names its etag: $outcome',
        );
        expect(await first.read('k'), [9]);
        await first.dispose();
        await second.dispose();
      } finally {
        await s.close();
      }
    }, timeout: t(30));

    for (final keys in [
      ['a', 'b', 'c'],
      ['a'],
    ]) {
      test('a drain of ${keys.length} that meets a key the other instance '
          'holds counts it in its notice', () async {
        final s = await fresh();
        try {
          for (final key in keys) {
            await writeOldTwoChunks(s.oldFirst, key, 0);
          }
          final gate = _pauseNextMove('before');
          final mover = ChunkedBackendUpgrade(
            oldStore: s.oldFirst,
            current: s.currentFirst,
          );
          await gate.arrived.future;
          final notices = <String>[];
          final other = ChunkedBackendUpgrade(
            oldStore: s.oldSecond,
            current: s.currentSecond,
            onNotice: (notice) => notices.add(notice.message),
          );
          await chunkedBackendUpgradeDrained(other);
          expect(
            notices.single,
            endsWith(
              '${keys.length == 1 ? 'older layout' : '2 were moved'}; 1 were '
              'held by another instance and are left to it or to a later open',
            ),
          );
          gate.released.complete();
          await chunkedBackendUpgradeDrained(mover);
          for (final key in keys) {
            expect(await other.read(key), [1, 2, 3, 4]);
          }
          await mover.dispose();
          await other.dispose();
        } finally {
          await s.close();
        }
      }, timeout: t(30));
    }

    test(
      'a drain on a full store counts every object that stays old',
      () async {
        final s = await fresh();
        try {
          for (final key in ['a', 'b']) {
            await writeOldTwoChunks(s.oldFirst, key, 0);
          }
          for (final gate in s.gates) {
            gate.refuseWrites = true;
          }
          final notices = <String>[];
          final up = ChunkedBackendUpgrade(
            oldStore: s.oldFirst,
            current: s.currentFirst,
            onNotice: (notice) => notices.add(notice.message),
          );
          await chunkedBackendUpgradeDrained(up);
          expect(
            notices.single,
            endsWith('0 were moved; 2 could not be moved'),
          );
          // The sweep tries again, and has nothing new to tell.
          await up.capabilities.leftovers!.sweep();
          expect(notices, hasLength(1));
          for (final key in ['a', 'b']) {
            expect(await up.read(key), [1, 2, 3, 4]);
          }
          await up.dispose();
        } finally {
          await s.close();
        }
      },
      timeout: t(30),
    );

    test('no key locks: one notice, once, when old objects exist', () async {
      final old = InMemoryBackend();
      final current = InMemoryBackend();
      await writeOldTwoChunks(old, 'k', 0);
      final notices = <String>[];
      final up = ChunkedBackendUpgrade(
        oldStore: old,
        current: current,
        onNotice: (notice) => notices.add(notice.message),
      );
      await chunkedBackendUpgradeDrained(up);
      await up.capabilities.leftovers!.sweep();
      expect(notices, hasLength(1));
      expect(notices.single, contains('no key locks'));
      await up.dispose();
    }, timeout: t(30));

    test('no key locks and no old objects: no notice', () async {
      final up = ChunkedBackendUpgrade(
        oldStore: InMemoryBackend(),
        current: InMemoryBackend(),
        onNotice: (notice) => fail('unexpected notice: $notice'),
      );
      await chunkedBackendUpgradeDrained(up);
      await up.dispose();
    }, timeout: t(30));
  });
}

/// The memory store pair: one store object per pair half, and one lock table
/// shared by both instances. [lockWait] bounds a waiting take.
Future<TwoStores> memoryStores({
  Duration lockWait = const Duration(seconds: 30),
}) async {
  final table = MemoryKeyLocks(lockWait: lockWait);
  final oldStore = InMemoryBackend(keyLocks: table);
  final current = InMemoryBackend();
  final first = GatedStore(current);
  final second = GatedStore(current);
  return (
    oldFirst: oldStore,
    currentFirst: first,
    oldSecond: oldStore,
    currentSecond: second,
    gates: [first, second],
    close: () async {},
  );
}

/// A waiting change that outlasts the lock wait fails with a `WriteError` and
/// leaves the object as it was; the caller's next try succeeds.
void runChunkLockWaitBattery() {
  group('a lock wait that runs out, over the memory store', () {
    setUp(() {
      debugBeforeMoveWrite = (key) => _at(key, 'before');
    });

    tearDown(() {
      debugBeforeMoveWrite = null;
      _gate = null;
    });

    test('a delete that waits out the lock wait throws and changes nothing, '
        'and its next try succeeds', () async {
      final s = await memoryStores(lockWait: const Duration(milliseconds: 100));
      await writeOldTwoChunks(s.oldFirst, 'k', 0);
      final gate = _pauseNextMove('before');
      final mover = ChunkedBackendUpgrade(
        oldStore: s.oldFirst,
        current: s.currentFirst,
      );
      await gate.arrived.future;
      final other = ChunkedBackendUpgrade(
        oldStore: s.oldSecond,
        current: s.currentSecond,
      );
      await expectLater(other.delete('k'), throwsA(isA<WriteError>()));
      expect(await _records(s.oldFirst), contains('k__manifest'));
      expect((await other.head('k'))!.size, 4);
      gate.released.complete();
      await chunkedBackendUpgradeDrained(mover);
      await other.delete('k');
      expect(await other.exists('k'), isFalse);
      expect(await _records(s.oldFirst), isEmpty);
      await mover.dispose();
      await other.dispose();
    }, timeout: t(30));
  });
}

/// Everything the memory store runs for the chunk layer's locks: the two-instance
/// battery, the lock wait, the random run, and the key-lock conformance over
/// the memory double. Runs on the VM and in the browser.
void runChunkMemoryLockBatteries() {
  runChunkTwoInstanceBattery('the memory store', memoryStores);
  runChunkLockWaitBattery();

  runKeyLocksBattery('MemoryKeyLocks', () {
    final table = MemoryKeyLocks();
    return KeyLocksStack(
      backend: InMemoryBackend(keyLocks: table),
      openSecond: () async => InMemoryBackend(keyLocks: table),
    );
  });
}
