/// The README's samples that run, called as the page shows them.
library;

import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../doc_samples/run/readme.dart' as readme;
import '../harness/in_memory_backend.dart';
import '../harness/test_encryption.dart';
import '../harness/test_seal_ciphers.dart';

final WrappingKey _oldKey = WrappingKey(
  '2026',
  Uint8List.fromList(List.filled(32, 1)),
);
final WrappingKey _newKey = WrappingKey(
  '2027',
  Uint8List.fromList(List.filled(32, 2)),
);

Uint8List _bytes(int length, int seed) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (i + seed) % 251]);

Future<Cellar> _open(InMemoryBackend store, WrappingKeys keys) async {
  final cellar = Cellar.withBackends(
    {'library': store},
    defaultBucket: 'library',
    encryption: testEncryption(cipher: testAes256Gcm, wrappingKeys: keys),
  );
  await cellar.open();
  addTearDown(cellar.dispose);
  return cellar;
}

/// Runs the samples of `test/doc_samples/run/`.
void runReadmeSamplesBattery() {
  group('README: the loop that changes the wrapping key', () {
    // No byte, less than a chunk, and several chunks.
    final bodies = {
      'episodes/one-piece/s01e03': _bytes(9000, 3),
      'posters/one-piece': _bytes(100, 5),
      'watchlist': Uint8List(0),
    };

    late InMemoryBackend store;

    setUp(() async {
      store = InMemoryBackend();
      final before = await _open(store, WrappingKeys.single(_oldKey));
      for (final MapEntry(:key, value: body) in bodies.entries) {
        await before.write(
          key,
          body,
          contentType: 'video/mp4',
          metadata: {'title': key},
        );
      }
    });

    Future<Cellar> openWithBoth() =>
        _open(store, WrappingKeys.ring(current: _newKey, retired: [_oldKey]));

    test('after it the new key alone reads every object, unchanged', () async {
      final cellar = await openWithBoth();
      await cellar.write('new', _bytes(10, 7));
      final newEtag = (await cellar.head('new'))!.etag;
      for (final key in bodies.keys) {
        expect((await cellar.head(key))!.seal!.wrappingKeyId, '2026');
      }

      expect(await readme.keyChange(cellar), isEmpty);

      final after = await _open(store, WrappingKeys.single(_newKey));
      expect(
        await after.listKeys(''),
        unorderedEquals([...bodies.keys, 'new']),
      );
      for (final MapEntry(:key, value: body) in bodies.entries) {
        final info = (await after.head(key))!;
        expect(info.seal!.wrappingKeyId, '2027', reason: key);
        expect(info.contentType, 'video/mp4');
        expect(info.metadata, {'title': key});
        expect(await after.read(key), body, reason: key);
      }
      expect((await after.head('new'))!.etag, newEtag);
    });

    test('it names an object whose record cellar cannot read, and changes the '
        'others', () async {
      store.damageObject('posters/one-piece');
      final cellar = await openWithBoth();

      expect(await readme.keyChange(cellar), ['posters/one-piece']);

      for (final key in ['episodes/one-piece/s01e03', 'watchlist']) {
        expect((await cellar.head(key))!.seal!.wrappingKeyId, '2027');
      }
    });
  });
}
