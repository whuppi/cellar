import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/testing.dart' show MemoryPartStore;
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/upgrade_drain.dart'
    show debugAfterMoveWrite, debugBeforeMoveWrite, debugBeforeOldRead;
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/timeouts.dart';

/// Zone value naming the one move the drain of a zone pauses at.
final Object _gateKey = Object();

/// Zone value holding the future a zone's drain waits on before its first walk.
final Object walkGateKey = Object();

/// Pauses the drain of one key at one point of its move, and says when it got
/// there. [point] is `before` (after the old object is read, before the copy is
/// written) or `after` (after the copy is written, before the old records go).
final class _Gate {
  _Gate(this.key, this.point);

  final String key;
  final String point;
  final Completer<void> arrived = Completer<void>();
  final Completer<void> released = Completer<void>();
}

Future<void> _pauseAt(String key, String point) async {
  final gate = Zone.current[_gateKey];
  if (gate is! _Gate || gate.key != key || gate.point != point) return;
  if (!gate.arrived.isCompleted) gate.arrived.complete();
  await gate.released.future;
}

/// Counts the walks of the listings a test makes, and runs [atSecond] when the
/// second walk of the listing starts: the first pass of a listing is the first
/// walk, the second pass the second.
final class WalkCount {
  bool counting = false;
  int count = 0;
  Future<void> Function()? atSecond;
}

final class WalkingStore extends InMemoryBackend {
  WalkingStore(this.walks);

  final WalkCount walks;

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    final stall = Zone.current[walkGateKey];
    if (stall is Future<void>) await stall;
    if (walks.counting) {
      walks.count++;
      if (walks.count == 2 && walks.atSecond != null) {
        await walks.atSecond!();
      }
    }
    yield* super.walk(prefix, withInfo: withInfo);
  }
}

/// One object in the 1.0.0 chunk layout: a chunk and its manifest.
Future<void> _oldObject(StorageBackend old, String key, List<int> bytes) async {
  final data = Uint8List.fromList(bytes);
  await old.write(
    '${key}__g0__c0',
    data,
    const WriteOptions(contentType: 'application/octet-stream'),
  );
  await old.write(
    '${key}__manifest',
    Uint8List(0),
    WriteOptions(
      contentType: 'application/octet-stream',
      metadata: {
        'generation': '0',
        'chunkCount': '1',
        'totalSize': '${data.length}',
      },
    ),
  );
}

Future<List<String>> _listed(ChunkedBackendUpgrade backend) =>
    backend.walk('').map((entry) => entry.key).toList();

/// The one read the next test pauses, between choosing an old object's records
/// and reading their chunks. Set by the test, cleared when the read pauses.
_Gate? _readGate;

void runChunkDrainRaceBattery() {
  test('the drain moves a record beside the objects as it moves an object, '
      'and the scope hides it before and after', () async {
    const records = ['.cellar-state', '.cellar-later', 'p/.cellar-later'];
    final old = InMemoryBackend();
    final current = InMemoryBackend();
    for (final key in ['a', ...records]) {
      await _oldObject(old, key, [1, 2, 3]);
    }
    final backend = ChunkedBackendUpgrade(oldStore: old, current: current);
    final scope = StorageScope(backend);
    expect(await scope.listKeys(''), ['a']);
    await chunkedBackendUpgradeDrained(backend);
    expect(await scope.listKeys(''), ['a']);
    for (final record in records) {
      expect(await current.read(record), [1, 2, 3], reason: record);
    }
    expect((await old.listPage('', limit: 1)).entries, isEmpty);
    await backend.dispose();
    await old.dispose();
    await current.dispose();
  });

  setUp(() {
    debugBeforeMoveWrite = (key) => _pauseAt(key, 'before');
    debugAfterMoveWrite = (key) => _pauseAt(key, 'after');
    debugBeforeOldRead = (key) async {
      final gate = _readGate;
      if (gate == null || gate.key != key) return;
      _readGate = null;
      gate.arrived.complete();
      await gate.released.future;
    };
  });

  tearDown(() {
    debugBeforeMoveWrite = null;
    debugAfterMoveWrite = null;
    debugBeforeOldRead = null;
    _readGate = null;
  });

  group('a read that overlaps a move', () {
    test('a read paused on the old records while the move completes returns the moved bytes', () async {
      final old = InMemoryBackend();
      final current = InMemoryBackend();
      await _oldObject(old, 'k', [1, 2, 3]);
      final moveGate = _Gate('k', 'before');
      final backend = runZoned(
        () => ChunkedBackendUpgrade(oldStore: old, current: current),
        zoneValues: {_gateKey: moveGate},
      );
      await moveGate.arrived.future;
      final readGate = _Gate('k', 'read');
      _readGate = readGate;
      final read = backend.read('k');
      await readGate.arrived.future;
      moveGate.released.complete();
      await chunkedBackendUpgradeDrained(backend);
      readGate.released.complete();
      expect(await read, [1, 2, 3]);
      expect(await backend.head('k'), isNotNull);
    }, timeout: t(30));
  });

  group('a drain move of a key and a user operation on it', () {
    test('a delete while the drain is paused before the copy keeps the key deleted', () async {
      final old = InMemoryBackend();
      final current = InMemoryBackend();
      await _oldObject(old, 'k', [1, 2, 3]);
      final gate = _Gate('k', 'before');
      final backend = runZoned(
        () => ChunkedBackendUpgrade(oldStore: old, current: current),
        zoneValues: {_gateKey: gate},
      );
      await gate.arrived.future;
      final deleted = backend.delete('k');
      // Let every turn of the event loop run that the delete can take while
      // the drain is paused; a delete behind the key's door takes none.
      for (var turn = 0; turn < 100; turn++) {
        await eventLoopTurn();
      }
      gate.released.complete();
      await deleted;
      await chunkedBackendUpgradeDrained(backend);
      expect(await backend.head('k'), isNull);
      expect(await _listed(backend), isEmpty);
    }, timeout: t(30));

    test(
      'a write while the drain is paused before the copy keeps the new bytes',
      () async {
        final old = InMemoryBackend();
        final current = InMemoryBackend();
        await _oldObject(old, 'k', [1, 2, 3]);
        final gate = _Gate('k', 'before');
        final backend = runZoned(
          () => ChunkedBackendUpgrade(oldStore: old, current: current),
          zoneValues: {_gateKey: gate},
        );
        await gate.arrived.future;
        final written = backend.write('k', Uint8List.fromList([9, 9]));
        gate.released.complete();
        await written;
        await chunkedBackendUpgradeDrained(backend);
        expect(await backend.read('k'), [9, 9]);
        expect(await _listed(backend), ['k']);
      },
      timeout: t(30),
    );

    test(
      'a listing while the drain is paused before the copy shows the key once',
      () async {
        final old = InMemoryBackend();
        final current = InMemoryBackend();
        await _oldObject(old, 'k', [1, 2, 3]);
        final gate = _Gate('k', 'before');
        final backend = runZoned(
          () => ChunkedBackendUpgrade(oldStore: old, current: current),
          zoneValues: {_gateKey: gate},
        );
        await gate.arrived.future;
        expect(await _listed(backend), ['k']);
        gate.released.complete();
        await chunkedBackendUpgradeDrained(backend);
        expect(await _listed(backend), ['k']);
      },
      timeout: t(30),
    );

    test(
      'a listing while the drain is paused after the copy shows the key once',
      () async {
        final old = InMemoryBackend();
        final current = InMemoryBackend();
        await _oldObject(old, 'k', [1, 2, 3]);
        final gate = _Gate('k', 'after');
        final backend = runZoned(
          () => ChunkedBackendUpgrade(oldStore: old, current: current),
          zoneValues: {_gateKey: gate},
        );
        await gate.arrived.future;
        expect(await _listed(backend), ['k']);
        gate.released.complete();
        await chunkedBackendUpgradeDrained(backend);
        expect(await _listed(backend), ['k']);
        expect(await backend.read('k'), [1, 2, 3]);
      },
      timeout: t(30),
    );

    test(
      'a listing that spans the move shows the key: the old pass runs first',
      () async {
        final walks = WalkCount();
        final old = WalkingStore(walks);
        final current = WalkingStore(walks);
        await _oldObject(old, 'k', [1, 2, 3]);
        final gate = _Gate('k', 'before');
        final backend = runZoned(
          () => ChunkedBackendUpgrade(oldStore: old, current: current),
          zoneValues: {_gateKey: gate},
        );
        await gate.arrived.future;
        walks
          ..counting = true
          ..count = 0
          ..atSecond = () async {
            gate.released.complete();
            await chunkedBackendUpgradeDrained(backend);
          };
        final listed = await _listed(backend);
        walks
          ..counting = false
          ..atSecond = null;
        expect(listed, ['k']);
        expect(await backend.read('k'), [1, 2, 3]);
      },
      timeout: t(30),
    );
  });

  group('replaceMetadata with no content type means none', () {
    test(
      'an old object in the key-conflict layout loses its content type',
      () async {
        final old = InMemoryBackend();
        final current = InMemoryBackend();
        await _oldObject(old, 'k', [1, 2, 3]);
        // A folder beneath the key keeps the object in the old layout.
        await current.write('k/x', Uint8List.fromList([7]));
        final backend = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(backend);
        expect(
          (await backend.head('k'))!.contentType,
          'application/octet-stream',
        );
        await backend.replaceMetadata('k', metadata: {'a': 'b'});
        final info = await backend.head('k');
        expect(info!.contentType, isNull);
        expect(info.metadata, {'a': 'b'});
        expect(await backend.read('k'), [1, 2, 3]);
      },
      timeout: t(30),
    );

    test(
      'an old object under a reserved-shaped key loses its content type',
      () async {
        final store = InMemoryBackend();
        await _oldObject(store, 'x__g1__c2', [4, 5]);
        final backend = ChunkedBackendUpgrade(oldStore: store, current: store);
        await chunkedBackendUpgradeDrained(backend);
        await backend.replaceMetadata('x__g1__c2', metadata: {'a': 'b'});
        final info = await backend.head('x__g1__c2');
        expect(info!.contentType, isNull);
        expect(info.metadata, {'a': 'b'});
        expect(await backend.read('x__g1__c2'), [4, 5]);
      },
      timeout: t(30),
    );
  });

  group('a removal record and a paused old stream', () {
    test(
      'a paused stream reads the whole old object after an overwrite',
      () async {
        final old = InMemoryBackend();
        await writeOldTwoChunks(old, 'k', 0);
        final current = GatedStore(InMemoryBackend())..refuseWrites = true;
        final backend = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(backend);
        current.refuseWrites = false;
        final paused = PausedStream(backend.readStream('k'));
        await paused.ready;
        await backend.write('k', Uint8List.fromList([9]));
        expect(await paused.resumed(), [1, 2, 3, 4]);
        expect(await backend.read('k'), [9]);
        await backend.dispose();
        expect(await keysOf(old), isEmpty);
      },
      timeout: t(30),
    );

    test('a paused stream reads the whole old object after a delete', () async {
      final old = InMemoryBackend();
      await writeOldTwoChunks(old, 'k', 0);
      final current = GatedStore(InMemoryBackend())..refuseWrites = true;
      final backend = ChunkedBackendUpgrade(oldStore: old, current: current);
      await chunkedBackendUpgradeDrained(backend);
      final paused = PausedStream(backend.readStream('k'));
      await paused.ready;
      await backend.delete('k');
      expect(await paused.resumed(), [1, 2, 3, 4]);
      expect(await backend.exists('k'), isFalse);
      await backend.dispose();
      expect(await keysOf(old), isEmpty);
    }, timeout: t(30));

    test(
      'a paused stream reads the whole old object after a prefix delete',
      () async {
        final old = InMemoryBackend();
        await writeOldTwoChunks(old, 'k', 0);
        final current = GatedStore(InMemoryBackend())..refuseWrites = true;
        final backend = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(backend);
        final paused = PausedStream(backend.readStream('k'));
        await paused.ready;
        await backend.deletePrefix('k');
        expect(await paused.resumed(), [1, 2, 3, 4]);
        await backend.dispose();
        expect(await keysOf(old), isEmpty);
      },
      timeout: t(30),
    );

    test('a paused stream reads the whole old object after a move, and the last unpin finishes the removal', () async {
      final old = InMemoryBackend();
      await writeOldTwoChunks(old, 'k', 0);
      final current = GatedStore(InMemoryBackend())..refuseWrites = true;
      final backend = ChunkedBackendUpgrade(oldStore: old, current: current);
      await chunkedBackendUpgradeDrained(backend);
      final paused = PausedStream(backend.readStream('k'));
      await paused.ready;
      current.refuseWrites = false;
      await backend.replaceMetadata('k', metadata: {'a': 'b'});
      expect((await backend.head('k'))!.metadata, {'a': 'b'});
      expect(await paused.resumed(), [1, 2, 3, 4]);
      await backend.dispose();
      expect(await keysOf(old), isEmpty);
    }, timeout: t(30));

    test(
      'a write of a reserved old object leaves a paused reader its generation',
      () async {
        final store = InMemoryBackend();
        await writeOldTwoChunks(store, 'a__g0__c0', 0);
        final up = ChunkedBackendUpgrade(oldStore: store, current: store);
        await chunkedBackendUpgradeDrained(up);
        final paused = PausedStream(up.readStream('a__g0__c0'));
        await paused.ready;
        await up.write('a__g0__c0', Uint8List.fromList([9]));
        expect(await paused.resumed(), [1, 2, 3, 4]);
        expect(await up.read('a__g0__c0'), [9]);
        await up.dispose();
        expect(
          await keysOf(store),
          unorderedEquals(['a__g0__c0__manifest', 'a__g0__c0__g1__c0']),
        );
      },
      timeout: t(30),
    );

    test(
      'a delete that loses to another instance leaves no object and no record',
      () async {
        final old = InMemoryBackend();
        await writeOldTwoChunks(old, 'k', 0);
        final shared = InMemoryBackend();
        final gated = GatedStore(shared)..refuseWrites = true;
        final a = ChunkedBackendUpgrade(oldStore: old, current: gated);
        await chunkedBackendUpgradeDrained(a);
        gated
          ..refuseWrites = false
          ..beforeHead = () async {
            final b = ChunkedBackendUpgrade(oldStore: old, current: shared);
            await chunkedBackendUpgradeDrained(b);
            await b.dispose();
          };
        await a.delete('k');
        expect(await shared.exists('k'), isFalse);
        await a.dispose();
        expect(await keysOf(old), isEmpty);
        final reopened = ChunkedBackendUpgrade(oldStore: old, current: shared);
        await chunkedBackendUpgradeDrained(reopened);
        expect(await reopened.exists('k'), isFalse);
        expect(await keysOf(shared), isEmpty);
        await reopened.dispose();
      },
      timeout: t(30),
    );

    test(
      'a removal record and the chunks under its key finish at open',
      () async {
        final old = InMemoryBackend();
        await old.write('k__g0__c0', Uint8List.fromList([1, 2]));
        await old.write('k__g3__c1', Uint8List.fromList([3]));
        await old.write(
          'k__manifest',
          Uint8List(0),
          const WriteOptions(metadata: {'cellar.removed': '1'}),
        );
        final current = InMemoryBackend();
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(up);
        expect(await keysOf(old), isEmpty);
        expect(await up.exists('k'), isFalse);
        expect(await keysOf(current), isEmpty);
        await up.dispose();
      },
      timeout: t(30),
    );

    test('a damaged copy is removed and the object stays old; the drain moves the rest', () async {
      final old = InMemoryBackend();
      await writeOldTwoChunks(old, 'a', 0);
      await writeOldTwoChunks(old, 'b', 0);
      final inner = InMemoryBackend();
      final current = DamagedKey(inner, 'a');
      final notices = <String>[];
      final up = ChunkedBackendUpgrade(
        oldStore: old,
        current: current,
        onNotice: (notice) => notices.add(notice.message),
      );
      await chunkedBackendUpgradeDrained(up);
      expect(await inner.exists('a'), isFalse);
      expect(await inner.read('b'), [1, 2, 3, 4]);
      expect(await up.read('a'), [1, 2, 3, 4]);
      expect(notices.single, contains('1 could not be moved'));
      await up.dispose();
    }, timeout: t(30));

    test(
      'a failed removal leaves the new metadata on the moved object',
      () async {
        final inner = InMemoryBackend();
        await writeOldTwoChunks(inner, 'k', 0);
        final old = FailingManifests(inner);
        final current = GatedStore(InMemoryBackend())..refuseWrites = true;
        final backend = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(backend);
        current.refuseWrites = false;
        old.failing = true;
        await backend.replaceMetadata('k', metadata: {'a': 'b'});
        expect((await backend.head('k'))!.metadata, {'a': 'b'});
        expect(await backend.read('k'), [1, 2, 3, 4]);
        await backend.dispose();
      },
      timeout: t(30),
    );
  });

  group('a streamed write that commits while the drain checks its copy', () {
    final stores = <String, StorageBackend Function()>{
      'a store in memory': InMemoryBackend.new,
      'the part store': () => PartStoreBackend(store: MemoryPartStore()),
    };
    final plainStores = <String, StorageBackend Function()>{
      'a store in memory without conditions': () =>
          InMemoryBackend(conditions: false),
      'the part store without conditions': () =>
          PartStoreBackend(store: MemoryPartStore(conditions: false)),
    };
    for (final MapEntry(key: name, value: makeStore) in {
      ...stores,
      ...plainStores,
    }.entries) {
      for (final gap in CopyGap.values) {
        test(
          'over $name, ${gap.name}: the written object stays whole',
          () async {
            for (var round = 0; round < 30; round++) {
              final old = InMemoryBackend();
              await writeOldTwoChunks(old, 'k', 0);
              final store = makeStore();
              final current = GapStore(store, gap);
              final up = ChunkedBackendUpgrade(oldStore: old, current: current);
              await chunkedBackendUpgradeDrained(up);
              await current.openStream(up);

              await up.capabilities.leftovers!.sweep();
              await current.commit();
              await current.written;
              Future<void> expectWritten(ChunkedBackendUpgrade seen) async {
                expect(await seen.read('k'), GapStore.bytes);
                final info = (await seen.head('k'))!;
                expect(info.metadata, {'by': 'the user'});
                expect(info.contentType, 'text/plain');
              }

              await expectWritten(up);
              await up.dispose();

              final reopened = ChunkedBackendUpgrade(
                oldStore: old,
                current: store,
              );
              await chunkedBackendUpgradeDrained(reopened);
              await expectWritten(reopened);
              await reopened.dispose();
              expect(await keysOf(old), isEmpty);
              expect(await keysOf(store), ['k']);
            }
          },
          timeout: t(30),
        );
      }
    }

    for (final MapEntry(key: name, value: makeStore) in stores.entries) {
      test('over $name: a metadata change that names the old etag is refused '
          'and leaves the written object', () async {
        final old = InMemoryBackend();
        await writeOldTwoChunks(old, 'k', 0);
        final current = GapStore(makeStore(), CopyGap.afterTheCopy);
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(up);
        final oldEtag = (await up.head('k'))!.etag;
        await current.openStream(up);
        await expectLater(
          up.replaceMetadata('k', metadata: {'a': 'b'}, ifMatch: oldEtag),
          throwsA(isA<PreconditionFailedError>()),
        );
        await current.written;
        expect(await up.read('k'), GapStore.bytes);
        expect((await up.head('k'))!.metadata, {'by': 'the user'});
        await up.dispose();
      }, timeout: t(30));

      test('over $name: a second streamed write that names the old etag is '
          'refused and leaves the written object', () async {
        final old = InMemoryBackend();
        await writeOldTwoChunks(old, 'k', 0);
        final current = GapStore(makeStore(), CopyGap.afterTheCopy);
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(up);
        final oldEtag = (await up.head('k'))!.etag;
        await current.openStream(up);
        await expectLater(
          up.writeStream(
            'k',
            Stream.value([9]),
            WriteOptions(ifMatch: oldEtag),
          ),
          throwsA(isA<PreconditionFailedError>()),
        );
        await current.written;
        expect(await up.read('k'), GapStore.bytes);
        await up.dispose();
      }, timeout: t(30));
    }

    for (final MapEntry(key: name, value: makeStore) in plainStores.entries) {
      test(
        'over $name: the drain says the key is being written, a metadata change '
        'keeps it old, and a stream that fails leaves it to the next run',
        () async {
          final old = InMemoryBackend();
          await writeOldTwoChunks(old, 'k', 0);
          final current = GapStore(makeStore(), CopyGap.afterTheCopy);
          final notices = <String>[];
          final up = ChunkedBackendUpgrade(
            oldStore: old,
            current: current,
            onNotice: (notice) => notices.add(notice.message),
          );
          await chunkedBackendUpgradeDrained(up);
          await current.openStream(up);
          notices.clear();
          await up.capabilities.leftovers!.sweep();
          expect(
            notices.single,
            startsWith(
              'this store holds objects in an older layout; 1 are being '
              'written now and are left to that write or to a later open',
            ),
          );
          expect(notices.single, isNot(contains('held by another instance')));
          await up.replaceMetadata('k', metadata: {'a': 'b'});
          expect((await up.head('k'))!.metadata, {'a': 'b'});
          expect(await up.read('k'), [1, 2, 3, 4]);

          final failed = expectLater(current.written, throwsStateError);
          await current.fail(StateError('the source broke'));
          await failed;
          expect(await up.read('k'), [1, 2, 3, 4]);
          await up.capabilities.leftovers!.sweep();
          expect(await up.read('k'), [1, 2, 3, 4]);
          expect((await up.head('k'))!.metadata, {'a': 'b'});
          await up.dispose();
          expect(await keysOf(old), isEmpty);
        },
        timeout: t(30),
      );

      test(
        'over $name: a write that the drain left its key to replaces the old '
        'object, and no later run speaks of it',
        () async {
          final old = InMemoryBackend();
          await writeOldTwoChunks(old, 'k', 0);
          await writeOldTwoChunks(old, 'other', 0);
          final current = GapStore(makeStore(), CopyGap.afterTheCopy);
          final notices = <String>[];
          final up = ChunkedBackendUpgrade(
            oldStore: old,
            current: current,
            onNotice: (notice) => notices.add(notice.message),
          );
          await chunkedBackendUpgradeDrained(up);
          await current.openStream(up, commitsInGap: false);
          notices.clear();
          await up.capabilities.leftovers!.sweep();
          expect(
            notices.single,
            'this store held objects in an older layout; 1 were moved; 1 are '
            'being written now and are left to that write or to a later open',
          );
          notices.clear();
          await up.capabilities.leftovers!.sweep();
          expect(notices, isEmpty, reason: 'the same state is told once');
          await current.commit();
          await current.written;
          await up.capabilities.leftovers!.sweep();
          expect(notices, isEmpty);
          expect(await up.read('k'), GapStore.bytes);
          expect(await up.read('other'), [1, 2, 3, 4]);
          expect(await keysOf(old), isEmpty);
          await up.dispose();
        },
        timeout: t(30),
      );

      test(
        'over $name: while a write is open the drain still removes the old '
        'side of an object that was replaced, and calls it no write',
        () async {
          final inner = InMemoryBackend();
          await writeOldTwoChunks(inner, 'k', 0);
          final store = makeStore();
          await store.write('k', Uint8List.fromList([9]));
          final old = FailingManifests(inner)..failing = true;
          final current = GapStore(store, CopyGap.afterTheCopy);
          final notices = <String>[];
          final up = ChunkedBackendUpgrade(
            oldStore: old,
            current: current,
            onNotice: (notice) => notices.add(notice.message),
          );
          await chunkedBackendUpgradeDrained(up);
          expect(await keysOf(inner), isNotEmpty, reason: 'its removal failed');
          await current.openStream(up);
          old.failing = false;
          notices.clear();
          await up.capabilities.leftovers!.sweep();
          expect(await keysOf(inner), isEmpty);
          expect(notices.join(), isNot(contains('being written')));
          expect(await up.read('k'), [9]);
          await current.commit();
          await current.written;
          expect(await up.read('k'), GapStore.bytes);
          await up.dispose();
        },
        timeout: t(30),
      );

      test('over $name: replaceMetadata while a write is open changes the old '
          'object, and the write then replaces it', () async {
        final old = InMemoryBackend();
        await writeOldTwoChunks(old, 'k', 0);
        final current = GapStore(makeStore(), CopyGap.afterTheCopy);
        final up = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(up);
        await current.openStream(up);
        await up.replaceMetadata('k', contentType: 'a/b', metadata: {'a': 'b'});
        final info = (await up.head('k'))!;
        expect(info.metadata, {'a': 'b'});
        expect(info.contentType, 'a/b');
        expect(await up.read('k'), [1, 2, 3, 4]);
        await current.commit();
        await current.written;
        expect(await up.read('k'), GapStore.bytes);
        expect((await up.head('k'))!.metadata, {'by': 'the user'});
        expect(await keysOf(old), isEmpty);
        await up.dispose();
      }, timeout: t(30));

      // The documented limit of the layer: without `conditions` on both stores
      // it takes no locks and is safe for one instance only.
      final left = {
        CopyGap.whileItIsWritten: [1, 2, 3, 4],
        CopyGap.afterTheCopy: GapStore.bytes,
        CopyGap.atTheCheck: null,
        CopyGap.beforeTheUndo: null,
      };
      for (final MapEntry(key: gap, value: bytes) in left.entries) {
        final outcome = bytes == null
            ? 'nothing'
            : bytes == GapStore.bytes
            ? 'the written object'
            : 'the old object';
        test('the documented limit, over $name, ${gap.name}: a second instance '
            'moves the key and it holds $outcome', () async {
          final old = InMemoryBackend();
          await writeOldTwoChunks(old, 'k', 0);
          final current = GapStore(makeStore(), gap);
          final first = ChunkedBackendUpgrade(oldStore: old, current: current);
          await chunkedBackendUpgradeDrained(first);
          await current.openStream(first);
          final second = ChunkedBackendUpgrade(oldStore: old, current: current);
          await chunkedBackendUpgradeDrained(second);
          await current.written;
          if (bytes == null) {
            expect(await first.exists('k'), isFalse);
          } else {
            expect(await first.read('k'), bytes);
          }
          await first.dispose();
          await second.dispose();
        }, timeout: t(30));
      }
    }
  });
}

/// Where in the drain's move of a key a streamed write of it commits.
enum CopyGap {
  /// After the old bytes are read and before the copy is committed.
  whileItIsWritten,

  /// After the copy stands and before the drain looks at it.
  afterTheCopy,

  /// When the drain opens the copy to check its bytes.
  atTheCheck,

  /// After the check found a damaged copy and before the drain removes it.
  beforeTheUndo,
}

/// A current store that has no room for the copy of an old object until
/// [openStream], and then lets the opened stream commit at [gap], once.
final class GapStore extends ForwardingBackend {
  GapStore(super.inner, this.gap);

  static final Uint8List bytes = Uint8List.fromList(
    List.generate(40, (i) => i),
  );

  final CopyGap gap;
  final StreamController<List<int>> _body = StreamController();
  final Completer<void> _filling = Completer<void>();
  final Completer<void> _committed = Completer<void>();
  bool _full = true;
  bool _copied = false;
  bool _commitsInGap = true;

  /// The streamed write that [openStream] opened.
  late final Future<void> written;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  /// Opens a streamed write of `k` beside the old object, which finds no room,
  /// then makes room. [written] ends with the write.
  /// Without [commitsInGap] it commits only at [commit].
  Future<void> openStream(
    ChunkedBackendUpgrade up, {
    bool commitsInGap = true,
  }) async {
    _commitsInGap = commitsInGap;
    written = up.writeStream(
      'k',
      _body.stream,
      const WriteOptions(
        contentType: 'text/plain',
        metadata: {'by': 'the user'},
      ),
    );
    await _filling.future;
    _full = false;
  }

  Future<void> _commitAt(CopyGap point) async {
    if (point == gap && _copied && _commitsInGap) await commit();
  }

  /// Ends the opened stream and waits for its commit, once.
  Future<void> commit() async {
    if (_committed.isCompleted || _body.isClosed) return;
    _body.add(bytes);
    await _body.close();
    await _committed.future;
  }

  /// Ends the opened stream with [error]: it commits nothing.
  Future<void> fail(Object error) async {
    _body.addError(error);
    await _body.close();
  }

  Stream<List<int>> _untilWritten(Stream<List<int>> copy) async* {
    yield* copy;
    if (gap == CopyGap.whileItIsWritten && _commitsInGap) await commit();
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    if (options.metadata.containsKey('cellar.carriedEtag')) {
      if (_full) throw StorageFullError(key, cause: 'a full store');
      await inner.writeStream(
        key,
        gap == CopyGap.beforeTheUndo
            ? Stream.value([0])
            : _untilWritten(byteStream),
        options,
      );
      _copied = true;
      return _commitAt(CopyGap.afterTheCopy);
    }
    final isUsers = options.metadata.containsKey('by');
    if (isUsers) _filling.complete();
    await inner.writeStream(key, byteStream, options);
    if (isUsers) _committed.complete();
  }

  @override
  Stream<List<int>> readStream(String key) async* {
    await _commitAt(CopyGap.atTheCheck);
    yield* inner.readStream(key);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    await _commitAt(CopyGap.beforeTheUndo);
    return inner.delete(key, ifMatch: ifMatch);
  }
}

/// Two chunks, [1, 2] and [3, 4], and the manifest the 1.0.0 layer wrote for
/// them at [generation].
Future<void> writeOldTwoChunks(
  StorageBackend old,
  String key,
  int generation,
) async {
  const type = WriteOptions(contentType: 'application/octet-stream');
  await old.write(
    '${key}__g${generation}__c0',
    Uint8List.fromList([1, 2]),
    type,
  );
  await old.write(
    '${key}__g${generation}__c1',
    Uint8List.fromList([3, 4]),
    type,
  );
  await old.write(
    '${key}__manifest',
    Uint8List(0),
    WriteOptions(
      contentType: 'application/octet-stream',
      metadata: {
        'generation': '$generation',
        'chunkCount': '2',
        'totalSize': '4',
      },
    ),
  );
}

Future<List<String>> keysOf(StorageBackend store) async => [
  for (final entry in await store.walk('').toList()) entry.key,
];

/// A read of a stream that stops after its first chunk until [resumed].
final class PausedStream {
  PausedStream(Stream<List<int>> stream) {
    _sub = stream.listen(
      (chunk) {
        _got.add(chunk);
        if (!_ready.isCompleted) {
          _sub.pause();
          _ready.complete();
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!_rest.isCompleted) _rest.completeError(error, stack);
      },
      onDone: () {
        if (!_rest.isCompleted) _rest.complete(_got.takeBytes());
      },
    );
  }

  late final StreamSubscription<List<int>> _sub;
  final BytesBuilder _got = BytesBuilder(copy: false);
  final Completer<void> _ready = Completer<void>();
  final Completer<Uint8List> _rest = Completer<Uint8List>();

  Future<void> get ready => _ready.future;

  Future<Uint8List> resumed() {
    _sub.resume();
    return _rest.future;
  }

  Future<void> cancel() => _sub.cancel();
}

/// A current store that refuses writes while [refuseWrites] is set and runs
/// [beforeHead] once, after the next head.
final class GatedStore extends ForwardingBackend {
  GatedStore(super.inner);

  bool refuseWrites = false;

  /// How many of the next buffered writes are refused, whatever [refuseWrites]
  /// says: the moves of old objects.
  int refusedWrites = 0;

  bool _refusing() {
    if (refusedWrites > 0) {
      refusedWrites--;
      return true;
    }
    return refuseWrites;
  }

  Future<void> Function()? beforeHead;
  Future<void> Function()? beforeWalk;
  void Function(String key)? afterWrite;
  void Function(String key)? afterDelete;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    final hook = beforeWalk;
    if (hook != null) {
      beforeWalk = null;
      await hook();
    }
    yield* inner.walk(prefix, withInfo: withInfo);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    await inner.delete(key, ifMatch: ifMatch);
    afterDelete?.call(key);
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    if (_refusing()) throw StorageFullError(key, cause: 'a full store');
    await inner.write(key, bytes, options);
    afterWrite?.call(key);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) {
    if (refuseWrites) throw StorageFullError(key, cause: 'a full store');
    return inner.writeStream(key, byteStream, options);
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await inner.head(key);
    final hook = beforeHead;
    if (hook != null) {
      beforeHead = null;
      await hook();
    }
    return info;
  }
}

/// An old store whose mutations of manifests fail while [failing] is set.
final class FailingManifests extends ForwardingBackend {
  FailingManifests(super.inner);

  bool failing = false;

  /// The one manifest key that fails, or null for every manifest.
  String? onlyKey;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  void _refuse(String key) {
    if (failing &&
        key.endsWith('__manifest') &&
        (onlyKey == null || key == onlyKey)) {
      throw WriteError(key, cause: 'a failed write');
    }
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) {
    _refuse(key);
    return inner.delete(key, ifMatch: ifMatch);
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) {
    _refuse(key);
    return inner.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    );
  }
}

/// A current store that flips the first byte of the copy of one key.
final class DamagedKey extends ForwardingBackend {
  DamagedKey(super.inner, this._damaged);

  final String _damaged;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) {
    if (key != _damaged) return inner.write(key, bytes, options);
    final copy = Uint8List.fromList(bytes);
    if (copy.isNotEmpty) copy[0] ^= 0xFF;
    return inner.write(key, copy, options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    if (key != _damaged) return inner.writeStream(key, byteStream, options);
    final bytes = <int>[];
    await for (final piece in byteStream) {
      bytes.addAll(piece);
    }
    return write(key, Uint8List.fromList(bytes), options);
  }
}
