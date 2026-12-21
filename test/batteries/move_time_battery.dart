import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/testing.dart' show MemoryPartStore;
import 'package:test/test.dart';

/// A stack built for [runMoveTimeBattery], with what the battery cannot reach
/// through the contract.
typedef MoveTimeStack = ({
  StorageBackend stack,
  MemoryPartStore store,

  /// Stores [key]'s object as written at [when], without touching its bytes.
  Future<void> Function(String key, DateTime when) restamp,
});

/// A move on a part-store stack keeps the time the object was written, reads
/// back whole, copies no part, and leaves no record or part of the replaced
/// destination behind.
void runMoveTimeBattery(String label, MoveTimeStack Function() create) {
  group('a move on a part-store stack — $label', () {
    late MoveTimeStack built;
    late StorageScope scope;
    // Several parts long.
    final data = Uint8List.fromList(
      List.generate(64 * 1024 * 2 + 100, (i) => i % 251),
    );
    final old = DateTime.utc(2020, 1, 1);

    setUp(() {
      built = create();
      scope = StorageScope(built.stack, keyPrefix: 'u');
    });

    Future<void> seed(String key, Uint8List bytes) => scope.write(
      key,
      bytes,
      const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
    );

    Future<(String, int)> recordOf(String key) async {
      final record = await built.store.readRecord(key);
      final raw = (jsonDecode(utf8.decode(record!.value)) as Map)
          .cast<String, Object?>();
      return (raw['generation']! as String, raw['partCount']! as int);
    }

    test('keeps the time the object was written', () async {
      await seed('a', data);
      await built.restamp('u/a', old);
      expect((await scope.head('a'))!.lastModified, old);

      await scope.move('a', 'b');

      final info = (await scope.head('b'))!;
      expect(info.lastModified, old);
      expect(info.contentType, 'c/t');
      expect(info.metadata, {'m': '1'});
    });

    test('reads back whole, copies no part, and leaves no record under the '
        'source', () async {
      await seed('a', data);
      final (generation, parts) = await recordOf('u/a');
      final puts = built.store.partPuts;

      await scope.move('a', 'b');

      expect(await scope.read('b'), data);
      expect(await scope.exists('a'), isFalse);
      expect(built.store.partPuts, puts, reason: 'a move copies no part');
      final records = built.store.recordKeys;
      expect(records.where((k) => k.startsWith('u/a')), isEmpty);
      expect(records, contains('u/b'));
      expect(await recordOf('u/b'), (generation, parts));
    });

    test('a replaced destination leaves none of its old parts', () async {
      await seed('a', data);
      await seed('b', Uint8List.fromList([1, 2, 3]));
      final (genA, partsA) = await recordOf('u/a');
      final (genB, _) = await recordOf('u/b');
      expect(partsA, greaterThan(1));

      await scope.move('a', 'b');

      expect(await scope.read('b'), data);
      expect(await recordOf('u/b'), (genA, partsA));
      expect(built.store.hasPart(genB, 0), isFalse);
      expect(built.store.partGenerations, {genA});
      expect(built.store.partIndices(genA), hasLength(partsA));
    });
  });
}
