/// A range read of the part store asks its store for the bytes the range needs
/// and for no other: over memory stores, platform-blind.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/testing.dart' show MemoryPartStore;
import 'package:test/test.dart';

import '../harness/forwarding_part_store.dart';
import '../harness/timeouts.dart';

const _partSize = 4096;

Uint8List _bytes(int length) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (i * 7) % 251]);

/// A store that notes what each part read asked for and how many bytes it
/// answered.
final class _AskedStore extends ForwardingPartStore {
  _AskedStore({this.holdless = false}) : super.memory();

  final bool holdless;

  /// Each read as its part, its start, its length and the bytes answered.
  final List<(int, int, int?, int)> asked = [];

  @override
  PartStoreCapabilities get capabilities => PartStoreCapabilities(
    conditions: super.capabilities.conditions,
    holds: holdless ? null : memory,
  );

  @override
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) async {
    final bytes = await super.readPart(
      generation,
      index,
      start: start,
      length: length,
    );
    asked.add((index, start, length, bytes?.length ?? -1));
    return bytes;
  }
}

/// A store whose part reads answer [change] of what they should.
final class _WrongStore extends ForwardingPartStore {
  _WrongStore(this.change) : super.memory();

  final Uint8List Function(Uint8List part, int start, int? length) change;

  @override
  Future<Uint8List?> readPart(
    String generation,
    int index, {
    int start = 0,
    int? length,
  }) async {
    final part = await super.readPart(generation, index);
    return part == null ? null : change(part, start, length);
  }
}

PartStoreBackend _engine(PartStore store, {int partSize = _partSize}) {
  final backend = PartStoreBackend(store: store, partSize: partSize);
  addTearDown(backend.dispose);
  return backend;
}

void registerPartStoreRangesBattery() {
  group('part store ranges', () {
    test('a 16-byte range asks for 16 bytes of one part', () async {
      final store = _AskedStore();
      final backend = _engine(store);
      final data = _bytes(3 * _partSize);
      await backend.write('k', data);
      store.asked.clear();

      expect(
        await backend.readRange('k', start: _partSize + 100, length: 16),
        data.sublist(_partSize + 100, _partSize + 116),
      );

      expect(store.asked, [(1, 100, 16, 16)]);
    }, timeout: t(10));

    test('a range over three parts asks for the end of the first, the whole '
        'second and the start of the third', () async {
      final store = _AskedStore();
      final backend = _engine(store);
      final data = _bytes(3 * _partSize + 50);
      await backend.write('k', data);
      store.asked.clear();

      const start = _partSize - 10;
      expect(
        await backend.readRange('k', start: start, length: _partSize + 30),
        data.sublist(start, start + _partSize + 30),
      );

      expect(store.asked, [
        (0, _partSize - 10, 10, 10),
        (1, 0, null, _partSize),
        (2, 0, 20, 20),
      ]);
    }, timeout: t(10));

    test('a range past the end asks for the bytes there are, and one that '
        'begins there asks for nothing', () async {
      final store = _AskedStore();
      final backend = _engine(store);
      final data = _bytes(_partSize + 50);
      await backend.write('k', data);
      store.asked.clear();

      expect(
        await backend.readRange('k', start: _partSize + 40, length: 1000),
        data.sublist(_partSize + 40),
      );
      expect(store.asked, [(1, 40, 10, 10)]);
      store.asked.clear();
      expect(
        await backend.readRange('k', start: _partSize + 50, length: 5),
        isEmpty,
      );
      expect(store.asked, isEmpty);
    }, timeout: t(10));

    test('every range of a small object is the bytes of it', () async {
      final backend = _engine(MemoryPartStore(), partSize: 8);
      final data = _bytes(27);
      await backend.write('k', data);
      for (var start = 0; start <= 28; start++) {
        for (var length = 0; length <= 28; length++) {
          final end = (start + length).clamp(0, 27);
          expect(
            await backend.readRange('k', start: start, length: length),
            start < end ? data.sublist(start, end) : isEmpty,
            reason: 'from $start, $length bytes',
          );
        }
      }
    }, timeout: t(20));

    test('without holds, a write of two parts asks for one byte of the first '
        'before it commits', () async {
      final store = _AskedStore(holdless: true);
      await _engine(store).write('k', _bytes(_partSize + 1));
      expect(store.asked, [(0, 0, 1, 1)]);
    }, timeout: t(10));

    final wrong = {
      'a part that ends inside the range': (
        Uint8List part,
        int start,
        int? n,
      ) => Uint8List.sublistView(part, start, start + (n ?? 1) - 1),
      'a store that answers the whole part': (Uint8List part, int _, int? _) =>
          part,
    };
    for (final MapEntry(key: what, value: change) in wrong.entries) {
      test('$what is a CorruptedObjectError', () async {
        final backend = _engine(_WrongStore(change));
        await backend.write('k', _bytes(_partSize));
        await expectLater(
          backend.readRange('k', start: 10, length: 16),
          throwsA(
            isA<CorruptedObjectError>()
                .having((e) => e.key, 'key', 'k')
                .having((e) => '${e.cause}', 'cause', contains('part 0')),
          ),
        );
      }, timeout: t(10));
    }

    test('MemoryPartStore answers a range as the contract says', () async {
      final store = MemoryPartStore();
      await store.putPart('g', 0, Uint8List.fromList([1, 2, 3, 4]));
      expect(await store.readPart('g', 0), [1, 2, 3, 4]);
      expect(await store.readPart('g', 0, start: 1), [2, 3, 4]);
      expect(await store.readPart('g', 0, start: 1, length: 2), [2, 3]);
      expect(await store.readPart('g', 0, start: 3, length: 9), [4]);
      expect(await store.readPart('g', 0, start: 4, length: 1), isEmpty);
      expect(await store.readPart('g', 0, start: 9), isEmpty);
      expect(await store.readPart('g', 0, length: 0), isEmpty);
      expect(await store.readPart('g', 1, start: 1, length: 2), isNull);
    }, timeout: t(10));
  });
}
