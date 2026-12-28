/// The part store's moves, shared parts, marks, key shapes, size checks and
/// generation tokens: over a memory store with faults, platform-blind.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/foundation/generation.dart';
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/failing_part_store.dart';
import '../harness/gate_refusal_matcher.dart';

const _partSize = 64;
final _gen = 'ab' * 16;

Uint8List _bytes(int length, [int salt = 0]) =>
    bytesBy(length, (i) => (i * 7 + salt) % 251);

Uint8List _encode(Map<String, Object?> map) =>
    Uint8List.fromList(utf8.encode(jsonEncode(map)));

/// Every record and every part the store holds, as bytes, for a before and
/// after comparison.
Future<Map<String, Object?>> _dump(FailingPartStore store) async {
  final records = <String, Object?>{};
  for (final key in store.recordKeys) {
    records[key] = (await store.readRecord(key))!.value.toList();
  }
  final parts = <String, Object?>{};
  for (final generation in store.partGenerations) {
    for (final index in store.partIndices(generation)) {
      parts['$generation/$index'] = (await store.readPart(
        generation,
        index,
      ))!.toList();
    }
  }
  return {'records': records, 'parts': parts};
}

Future<Map<String, Object?>> _rawRecord(
  FailingPartStore store,
  String key,
) async =>
    (jsonDecode(utf8.decode((await store.readRecord(key))!.value)) as Map)
        .cast<String, Object?>();

PartStoreBackend _engine(FailingPartStore store) =>
    PartStoreBackend(store: store, partSize: _partSize);

void registerPartStoreMovesBattery() {
  group('part store moves, shared parts and generation tokens', () {
    test('a move whose delete of the source fails is retried, and the '
        'destination reads', () async {
      final store = FailingPartStore();
      final backend = _engine(store);
      addTearDown(backend.dispose);
      final data = _bytes(200);
      await backend.write('a', data);
      store.failNextDeleteOf('a');
      await expectLater(
        backend.capabilities.mover!.move('a', 'b'),
        throwsA(isA<WriteError>()),
      );
      expect(await backend.read('b'), data);
      await backend.capabilities.mover!.move('a', 'b');
      expect(await backend.read('b'), data);
      expect(await backend.exists('a'), isFalse);
    });

    test('a source stamped between the two steps of a move is seen by the '
        'move, which retries and completes', () async {
      final store = FailingPartStore();
      final mover = _engine(store);
      final stamper = _engine(store);
      addTearDown(mover.dispose);
      addTearDown(stamper.dispose);
      final data = _bytes(200);
      await mover.write('a', data);
      var stamped = false;
      store.afterWrite = (key) async {
        if (key != 'b' || stamped) return;
        stamped = true;
        final head = (await stamper.head('a'))!;
        await stamper.capabilities.ageStamps!.stamp(
          'a',
          agedFrom: DateTime.utc(2024),
          ifMatch: head.etag!,
        );
      };
      await mover.capabilities.mover!.move('a', 'b');
      expect(stamped, isTrue);
      expect(await mover.read('b'), data);
      expect(await mover.exists('a'), isFalse);
    });

    test('after a move that crashed before its last step, deleting the source '
        'leaves the destination readable', () async {
      final store = FailingPartStore();
      final backend = _engine(store);
      addTearDown(backend.dispose);
      final data = _bytes(200);
      await backend.write('a', data);
      store.failNextDeleteOf('a');
      await expectLater(
        backend.capabilities.mover!.move('a', 'b'),
        throwsA(isA<WriteError>()),
      );
      await backend.delete('a');
      expect(await backend.read('b'), data);
    });

    test('without holds, a fill held through a sweep one hour later is kept '
        'and commits', () async {
      final store = FailingPartStore(holdless: true);
      final filler = _engine(store);
      final sweeper = _engine(store);
      addTearDown(filler.dispose);
      addTearDown(sweeper.dispose);
      final controller = StreamController<List<int>>();
      final pending = filler.writeStream('k', controller.stream);
      controller.add(_bytes(_partSize));
      for (var i = 0; i < 200; i++) {
        await Future<void>.value();
      }
      expect(store.partGenerations, hasLength(1));
      final now = DateTime.now().toUtc();
      await sweeper.capabilities.leftovers!.sweep(
        deletionNow: now.add(const Duration(hours: 1)),
      );
      expect(store.partGenerations, hasLength(1));
      final rest = _bytes(36, 1);
      controller.add(rest);
      await controller.close();
      await pending;
      expect(await sweeper.read('k'), [..._bytes(_partSize), ...rest]);
    });

    test('without holds, a sweep 25 hours after an unnamed generation\'s token '
        'removes its parts', () async {
      final store = FailingPartStore(holdless: true);
      final backend = _engine(store);
      addTearDown(backend.dispose);
      final token = newGeneration(DateTime.now().toUtc());
      await store.putPart(token, 0, _bytes(10));
      await backend.capabilities.leftovers!.sweep(
        deletionNow: DateTime.now().toUtc().add(const Duration(hours: 1)),
      );
      expect(store.hasPart(token, 0), isTrue);
      await backend.capabilities.leftovers!.sweep(
        deletionNow: DateTime.now().toUtc().add(const Duration(hours: 25)),
      );
      expect(store.hasPart(token, 0), isFalse);
    });

    test('a record named .cellar/kept/<generation> keeps that generation\'s '
        'parts through a sweep, until the record is deleted', () async {
      final store = FailingPartStore();
      final backend = _engine(store);
      addTearDown(backend.dispose);
      await store.putPart(_gen, 0, _bytes(5));
      await store.writeRecord('.cellar/kept/$_gen', _bytes(3));
      await backend.capabilities.leftovers!.sweep();
      expect(store.hasPart(_gen, 0), isTrue);
      await store.deleteRecord('.cellar/kept/$_gen');
      await backend.capabilities.leftovers!.sweep();
      expect(store.hasPart(_gen, 0), isFalse);
    });

    test('replacing an object removes its old parts with one deleteParts and '
        'reads none', () async {
      final store = FailingPartStore();
      final backend = _engine(store);
      addTearDown(backend.dispose);
      await backend.write('k', _bytes(200));
      final readsBefore = store.partReads;
      await backend.write('k', _bytes(200, 3));
      expect(store.deletePartsCalls, 1);
      expect(store.partReads, readsBefore);
      expect(await backend.read('k'), _bytes(200, 3));
    });

    test('with a writer above this build, every mutator throws and changes '
        'nothing, and the sweep changes nothing', () async {
      final store = FailingPartStore();
      final writer = _engine(store);
      addTearDown(writer.dispose);
      await writer.write('a', _bytes(200));
      await writer.write('b', _bytes(10, 2));
      await store.putPart(newGeneration(DateTime.now().toUtc()), 0, _bytes(5));
      await store.writeRecord(
        '.cellar/format',
        _encode({'v': 1, 'born': 1, 'minor': 0, 'writer': 1}),
      );
      final refused = _engine(store);
      addTearDown(refused.dispose);
      final before = await _dump(store);
      final etag = (await refused.head('a'))!.etag!;
      final mutators = <String, Future<void> Function()>{
        'write': () => refused.write('c', _bytes(4)),
        'writeStream': () => refused.writeStream('c', Stream.value(_bytes(4))),
        'replaceMetadata': () =>
            refused.replaceMetadata('a', metadata: const {'m': '1'}),
        'stamp': () => refused.capabilities.ageStamps!.stamp(
          'a',
          agedFrom: DateTime.utc(2024),
          ifMatch: etag,
        ),
        'delete': () => refused.delete('a'),
        'deletePrefix': () => refused.deletePrefix('a'),
        'copy': () => refused.copy('a', 'x'),
        'move': () => refused.capabilities.mover!.move('a', 'x'),
        'clear': () => refused.capabilities.clearer!.clear(),
      };
      for (final entry in mutators.entries) {
        await expectLater(
          entry.value(),
          throwsA(
            isA<IncompatibleStoreError>().having(
              (e) => e.readable,
              'readable',
              isTrue,
            ),
          ),
          reason: entry.key,
        );
        expect(await _dump(store), before, reason: entry.key);
      }
      await refused.capabilities.leftovers!.sweep(
        deletionNow: DateTime.now().toUtc().add(const Duration(days: 30)),
      );
      expect(await _dump(store), before);
      expect(await refused.read('a'), _bytes(200));
    });

    test('a clear leaves the format mark\'s bytes as they were', () async {
      final store = FailingPartStore();
      final backend = _engine(store);
      addTearDown(backend.dispose);
      final mark = utf8.encode(
        '{"future": "keep", "v": 1, "born": 1, "minor": 1}',
      );
      await store.writeRecord('.cellar/format', Uint8List.fromList(mark));
      await backend.write('a', _bytes(10));
      await backend.capabilities.clearer!.clear();
      final after = await store.readRecord('.cellar/format');
      expect(after!.value, mark);
    });

    test('a build below the mark\'s writer refuses every write and changes '
        'nothing', () async {
      final store = FailingPartStore();
      final writer = _engine(store);
      addTearDown(writer.dispose);
      final data = _bytes(10);
      await writer.write('a', data);
      final mark = (await store.readRecord('.cellar/format'))!.value;
      await store.writeRecord(
        '.cellar/format',
        _encode({'v': 1, 'born': 1, 'minor': 0, 'writer': 1}),
      );
      final raised = (await store.readRecord('.cellar/format'))!.value;
      final later = _engine(store);
      addTearDown(later.dispose);
      await expectLater(
        later.write('b', data),
        throwsA(
          gateRefusal(owner: 'part_store', readable: true, requiredMinor: 1),
        ),
      );
      expect(await later.read('a'), data);
      expect(await later.exists('b'), isFalse);
      expect((await store.readRecord('.cellar/format'))!.value, raised);
      expect(mark, isNot(raised));
    });

    test('a build below the mark\'s reader refuses every read, and says the '
        'store is not readable', () async {
      final store = FailingPartStore();
      final writer = _engine(store);
      addTearDown(writer.dispose);
      await writer.write('a', _bytes(10));
      await store.writeRecord(
        '.cellar/format',
        _encode({'v': 1, 'born': 1, 'minor': 0, 'reader': 1}),
      );
      final later = _engine(store);
      addTearDown(later.dispose);
      await expectLater(
        later.read('a'),
        throwsA(
          gateRefusal(owner: 'part_store', readable: false, requiredMinor: 1),
        ),
      );
    });

    test(
      'a key shaped like a part is refused before the store is called',
      () async {
        final store = FailingPartStore();
        final backend = _engine(store);
        addTearDown(backend.dispose);
        final shaped = 'part-space/$_gen/0';
        final calls = <Future<Object?> Function()>[
          () => backend.write(shaped, _bytes(4)),
          () => backend.read(shaped),
          () => backend.readRange(shaped, start: 0, length: 1),
          () => backend.head(shaped),
          () => backend.exists(shaped),
          () => backend.delete(shaped),
          () => backend.replaceMetadata(shaped, metadata: const {}),
          () => backend.copy(shaped, 'x'),
          () => backend.capabilities.mover!.move('x', shaped),
          () => backend.capabilities.ageStamps!.stamp(
            shaped,
            agedFrom: DateTime.utc(2024),
            ifMatch: 'e',
          ),
        ];
        for (final call in calls) {
          await expectLater(call(), throwsA(isA<InvalidKeyError>()));
        }
        expect(store.touches, 0);
      },
    );

    test('a part one byte short is corrupted, not returned', () async {
      final store = FailingPartStore();
      final backend = _engine(store);
      addTearDown(backend.dispose);
      await backend.write('k', _bytes(100));
      store.shortFirstPart = true;
      await expectLater(
        backend.read('k'),
        throwsA(isA<CorruptedObjectError>()),
      );
    });

    test('a record whose part size is 0 is corrupted', () async {
      final store = FailingPartStore();
      final backend = _engine(store);
      addTearDown(backend.dispose);
      await backend.write('k', _bytes(100));
      final raw = await _rawRecord(store, 'k');
      await store.writeRecord('k', _encode({...raw, 'partSize': 0}));
      await expectLater(
        backend.read('k'),
        throwsA(isA<CorruptedObjectError>()),
      );
    });

    test(
      'a second record read that throws leaves the generation free',
      () async {
        final store = FailingPartStore();
        final backend = _engine(store);
        addTearDown(backend.dispose);
        await backend.write('k', _bytes(100));
        final gen = (await _rawRecord(store, 'k'))['generation']! as String;
        store.failSecondReadOf('k');
        await expectLater(backend.read('k'), throwsA(isA<StateError>()));
        final letGo = await store.tryHoldExclusive(gen);
        expect(letGo, isNotNull);
        await letGo!.release();
      },
    );

    test('a write\'s generation begins with the time it was written', () async {
      final store = FailingPartStore();
      final backend = _engine(store);
      addTearDown(backend.dispose);
      final before = DateTime.now().toUtc();
      await backend.write('k', _bytes(100));
      final gen = (await _rawRecord(store, 'k'))['generation']! as String;
      final born = generationBorn(gen);
      expect(
        born.isBefore(before.subtract(const Duration(seconds: 1))),
        isFalse,
      );
      expect(
        born.isAfter(DateTime.now().toUtc().add(const Duration(seconds: 1))),
        isFalse,
      );
    });
  });
}
