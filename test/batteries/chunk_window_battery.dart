import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show ChunkedBackendUpgrade, chunkedBackendUpgradeDrained;
import 'package:test/test.dart';

import '../harness/callback_store.dart';
import '../harness/in_memory_backend.dart';
import '../harness/memory_key_locks.dart';
import '../harness/timeouts.dart';
import 'chunk_drain_race_battery.dart'
    show GatedStore, keysOf, writeOldTwoChunks;

/// The stores of one held old object for [runChunkRecordNames]: `old` and
/// `current` may be one store, or two objects of one folder. `base` is the key
/// of the held object, which a listing shows.
typedef ChunkRecordStores = ({
  StorageBackend old,
  StorageBackend current,
  String base,
  Future<void> Function() close,
});

/// A store that refuses the next [failAt]-th manifest head: a read that fails
/// once, at a point the test chooses.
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

/// A store that counts how many streams it opened.
final class _StreamCount extends ForwardingBackend {
  _StreamCount(super.inner);

  int streams = 0;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Stream<List<int>> readStream(String key) {
    streams++;
    return inner.readStream(key);
  }
}

Uint8List _bytes(List<int> values) => Uint8List.fromList(values);

/// The error of a call that does not hold an object the name does not name.
final Matcher _absent = anyOf(
  isA<ObjectNotFoundError>(),
  isA<InvalidKeyError>(),
);

/// Completes with the error a future failed with, or null.
Future<Object?> _outcome(Future<void> future) =>
    future.then<Object?>((_) => null, onError: (Object error) => error);

/// Two instances over one store: the first is the one whose calls the test
/// inspects; the second writes or moves from inside the callback.
({ChunkedBackendUpgrade a, ChunkedBackendUpgrade b, CallbackStore cur})
_pair() {
  final old = InMemoryBackend(keyLocks: MemoryKeyLocks());
  final cur = CallbackStore(InMemoryBackend());
  return (
    a: ChunkedBackendUpgrade(oldStore: old, current: cur),
    b: ChunkedBackendUpgrade(oldStore: old, current: cur),
    cur: cur,
  );
}

/// An old object of `k` that a drain of instance `a` has not moved, and whose
/// current store answers `head` as a callback decides: the callback moves the
/// object wholly, from another instance, between the two reads of current.
Future<({ChunkedBackendUpgrade a, CallbackStore cur})> _movedUnderA() async {
  final old = InMemoryBackend(keyLocks: MemoryKeyLocks());
  final gate = GatedStore(InMemoryBackend())..refuseWrites = true;
  final cur = CallbackStore(gate);
  await writeOldTwoChunks(old, 'k', 0);
  final a = ChunkedBackendUpgrade(oldStore: old, current: cur);
  await chunkedBackendUpgradeDrained(a);
  cur.arm(
    method: 'head',
    key: 'k',
    at: 1,
    callback: () async {
      gate.refuseWrites = false;
      final b = ChunkedBackendUpgrade(oldStore: old, current: cur);
      await chunkedBackendUpgradeDrained(b);
      await b.dispose();
    },
  );
  return (a: a, cur: cur);
}

/// Each record name of a held old object reads as no object, and the records
/// stay whole. Run over [fresh]'s stores, whatever their shape.
void runChunkRecordNames(
  String label,
  Future<ChunkRecordStores> Function() fresh,
) {
  test(
    'the records of a held old object read as no object, in $label',
    () async {
      final s = await fresh();
      try {
        await writeOldTwoChunks(s.old, s.base, 0);
        final up = ChunkedBackendUpgrade(oldStore: s.old, current: s.current);
        await chunkedBackendUpgradeDrained(up);
        final base = s.base;
        for (final name in [
          '${base}__manifest',
          '${base}__g0__c0',
          '${base}__g0__c1',
        ]) {
          expect(await up.head(name), isNull, reason: name);
          expect(await up.exists(name), isFalse, reason: name);
          await expectLater(up.read(name), throwsA(_absent), reason: name);
          await expectLater(
            up.readRange(name, start: 0, length: 2),
            throwsA(_absent),
            reason: name,
          );
          await expectLater(
            up.readStream(name).toList(),
            throwsA(_absent),
            reason: name,
          );
          await expectLater(
            up.copy(name, 'copy'),
            throwsA(_absent),
            reason: name,
          );
          expect(await up.exists('copy'), isFalse, reason: name);
          final deleted = await _outcome(up.delete(name));
          expect(deleted, anyOf(isNull, isA<InvalidKeyError>()), reason: name);
        }
        expect(
          [for (final entry in await up.walk('').toList()) entry.key],
          [base],
        );
        expect(await s.old.read('${base}__g0__c0'), [1, 2]);
        expect(await s.old.read('${base}__g0__c1'), [3, 4]);
        expect(
          (await s.old.head('${base}__manifest'))!.metadata['generation'],
          '0',
        );
        await up.dispose();
      } finally {
        await s.close();
      }
    },
    timeout: t(30),
  );
}

/// The window tests: a call whose two reads of current straddle another
/// instance's change, and a streamed write whose finish cannot read its
/// manifest, and a read that opens no stream.
void runChunkWindowBattery() {
  group('a change between the reads of a call', () {
    test('a delete with an etag, and a write between the two reads of current, '
        'is refused and keeps the write', () async {
      final p = _pair();
      await p.a.write('k', _bytes([1, 2, 3, 4]));
      final e0 = (await p.a.head('k'))!.etag!;
      final x = _bytes([9]);
      p.cur.arm(
        method: 'head',
        key: 'k',
        at: 1,
        callback: () => p.b.write('k', x),
      );
      final outcome = await _outcome(p.a.delete('k', ifMatch: e0));
      expect(outcome, isA<PreconditionFailedError>());
      expect((outcome as PreconditionFailedError).expected, e0);
      expect(await p.b.read('k'), x);
    }, timeout: t(30));

    test(
      'a metadata replace with an etag, and a write between the two reads of '
      'current, is refused and keeps the write\'s metadata',
      () async {
        final p = _pair();
        await p.a.write('k', _bytes([1, 2, 3, 4]));
        final e0 = (await p.a.head('k'))!.etag!;
        final x = _bytes([9]);
        p.cur.arm(
          method: 'head',
          key: 'k',
          at: 1,
          callback: () => p.b.write('k', x),
        );
        final outcome = await _outcome(
          p.a.replaceMetadata('k', metadata: {'a': '1'}, ifMatch: e0),
        );
        expect(outcome, isA<PreconditionFailedError>());
        expect(await p.b.read('k'), x);
        expect((await p.b.head('k'))!.metadata, isEmpty);
      },
      timeout: t(30),
    );

    test('a write with an etag, and another instance\'s write with the same '
        'etag in its window: the later one is refused', () async {
      final p = _pair();
      await p.a.write('k', _bytes([0]));
      final e0 = (await p.a.head('k'))!.etag!;
      p.cur.arm(
        method: 'head',
        key: 'k',
        at: 1,
        callback: () => p.b.write('k', _bytes([2]), WriteOptions(ifMatch: e0)),
      );
      final outcome = await _outcome(
        p.a.write('k', _bytes([1]), WriteOptions(ifMatch: e0)),
      );
      expect(outcome, isA<PreconditionFailedError>());
      expect(await p.a.read('k'), [2]);
    }, timeout: t(30));

    test('a head of an old object answers the object when a whole move lands '
        'between the two reads of current', () async {
      final s = await _movedUnderA();
      final info = await s.a.head('k');
      expect(info?.size, 4);
      await s.a.dispose();
    }, timeout: t(30));

    test('an exists of an old object answers true when a whole move lands '
        'between the two reads of current', () async {
      final s = await _movedUnderA();
      expect(await s.a.exists('k'), isTrue);
      await s.a.dispose();
    }, timeout: t(30));

    test('a listing shows an old object when a whole move lands between the '
        'two reads of current', () async {
      final s = await _movedUnderA();
      final page = await s.a.listPage('', limit: 10);
      expect([for (final entry in page.entries) entry.key], ['k']);
      await s.a.dispose();
    }, timeout: t(30));

    test('a streamed write whose finish cannot read its manifest stands; the '
        'old side waits for the sweep', () async {
      final table = MemoryKeyLocks();
      final script = _ScriptedHeads(InMemoryBackend(keyLocks: table));
      final cur = InMemoryBackend();
      await writeOldTwoChunks(script, 'k', 0);
      final up = ChunkedBackendUpgrade(oldStore: script, current: cur);
      await chunkedBackendUpgradeDrained(up);
      await writeOldTwoChunks(script, 'k', 1);
      Stream<List<int>> body() async* {
        yield [9, 9];
        script.failAt = script.manifestHeads + 1;
        yield [9, 9];
      }

      await up.writeStream('k', body());
      expect(await up.read('k'), [9, 9, 9, 9]);
      expect([
        for (final key in await keysOf(script))
          if (key.contains('__')) key,
      ], isNotEmpty);
      await up.capabilities.leftovers!.sweep();
      expect([
        for (final key in await keysOf(script))
          if (key.contains('__')) key,
      ], isEmpty);
      expect(await up.read('k'), [9, 9, 9, 9]);
      await up.dispose();
    }, timeout: t(30));

    test(
      'reading a current object opens its stream only when a stream is read',
      () async {
        final counted = _StreamCount(InMemoryBackend());
        final up = ChunkedBackendUpgrade(
          oldStore: InMemoryBackend(keyLocks: MemoryKeyLocks()),
          current: counted,
        );
        await counted.write('plain', _bytes([1, 2, 3]));
        expect(await up.readRange('plain', start: 0, length: 2), [1, 2]);
        expect(await up.read('plain'), [1, 2, 3]);
        expect(counted.streams, 0);
        expect(await up.readStream('plain').expand((chunk) => chunk).toList(), [
          1,
          2,
          3,
        ]);
        expect(counted.streams, 1);
        await up.dispose();
      },
      timeout: t(30),
    );
  });

  runChunkRecordNames('one store, a reserved held object', () async {
    final store = InMemoryBackend(keyLocks: MemoryKeyLocks());
    return (old: store, current: store, base: 'k__g0__c0', close: () async {});
  });

  runChunkRecordNames('two stores, the object refuses to move', () async {
    final old = InMemoryBackend(keyLocks: MemoryKeyLocks());
    final current = GatedStore(InMemoryBackend())..refuseWrites = true;
    return (old: old, current: current, base: 'k', close: () async {});
  });
}
