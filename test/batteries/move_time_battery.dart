import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

/// A stack built for [runMoveTimeBattery], with what the battery cannot reach
/// through the contract.
typedef MoveTimeStack = ({
  StorageBackend stack,

  /// Stores [key]'s object as written at [when], without touching its bytes.
  Future<void> Function(String key, DateTime when) restamp,

  /// Every record key the stack keeps in its store, chunk records included.
  Future<List<String>> Function() records,
});

/// A move on a chunked stack keeps the time the object was written, reads back
/// whole, and leaves no record under the source's names or the destination's
/// old ones.
///
/// Platform-blind, so every runner calls it with the stacks it can build.
void runMoveTimeBattery(String label, MoveTimeStack Function() create) {
  group('a move on a chunked stack — $label', () {
    late MoveTimeStack built;
    late StorageScope scope;
    // Several chunks at the default chunk size.
    final data = Uint8List.fromList(
      List.generate(ChunkedBackend.defaultChunkSize * 2 + 100, (i) => i % 251),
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

    test('reads back whole, and leaves no record under the source', () async {
      await seed('a', data);

      await scope.move('a', 'b');

      expect(await scope.read('b'), data);
      expect(await scope.exists('a'), isFalse);
      final records = await built.records();
      expect(records.where((k) => k.startsWith('u/a')), isEmpty);
      expect(records.where((k) => k.startsWith('u/b')), isNotEmpty);
    });

    test('a replaced destination leaves none of its old records', () async {
      await seed('a', data);
      await seed('b', Uint8List.fromList([1, 2, 3]));
      final sourceChunks = (await built.records())
          .where((k) => k.startsWith('u/a${ChunkedBackend.generationPrefix}'))
          .length;
      expect(sourceChunks, greaterThan(1));

      await scope.move('a', 'b');

      expect(await scope.read('b'), data);
      final records = await built.records();
      final destination = records.where((k) => k.startsWith('u/b')).toList();
      final chunks = destination.where((k) => !k.endsWith('__manifest'));
      expect(chunks, hasLength(sourceChunks));
      // One generation only: the new one.
      expect(
        chunks.map(
          (k) => k.substring(0, k.indexOf(ChunkedBackend.chunkPrefix)),
        ),
        everyElement('u/b${ChunkedBackend.generationPrefix}1'),
      );
      expect(destination, hasLength(sourceChunks + 1));
    });
  });
}
