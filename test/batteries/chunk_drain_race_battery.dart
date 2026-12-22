import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/event_loop/event_loop.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show
        chunkedBackendUpgradeDrained,
        debugAfterMoveWrite,
        debugBeforeOldRead,
        debugBeforeMoveWrite;
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/timeouts.dart';

/// Zone value naming the one move the drain of a zone pauses at.
final Object _gateKey = Object();

/// Zone value holding the future a zone's drain waits on before its first walk.
final Object _walkGateKey = Object();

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
final class _Walks {
  bool counting = false;
  int count = 0;
  Future<void> Function()? atSecond;
}

final class _WalkingStore extends InMemoryBackend {
  _WalkingStore(this.walks);

  final _Walks walks;

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    final stall = Zone.current[_walkGateKey];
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
        final walks = _Walks();
        final old = _WalkingStore(walks);
        final current = _WalkingStore(walks);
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
}
