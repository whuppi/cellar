import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../harness/fake_encryptor.dart';

/// A resolver whose every answer is a new object, as one that reads its key
/// from a store at each call gives.
final class NewKeyEachCall implements EncryptionKeyResolver {
  /// Always the same bytes, never the same object.
  @override
  Future<Object?> resolveKey(String storageKey) async =>
      Uint8List.fromList(const [1, 2, 3]);

  @override
  void clearCache() {}
}

final DateTime _aged = DateTime.utc(2025);
final Uint8List _data = Uint8List.fromList(List.generate(300, (i) => i % 251));

/// What each call does whose source and destination are one key, over [create]
/// and over an encryption layer on top of it. [volumes] says that the backend
/// hosts volumes.
void runOwnKeyBattery(
  String name,
  StorageBackend Function() create, {
  bool volumes = false,
}) {
  _runOwnKey(name, create, volumes: volumes);
  _runOwnKey(
    'EncryptedBackend over $name',
    () => EncryptedBackend(
      inner: create(),
      encryptor: FakeEncryptor(streamChunkSize: 64),
      keyResolver: const FixedKeyResolver('own-key'),
    ),
    volumes: volumes,
  );
  _runOwnKey(
    'EncryptedBackend over $name, a new key object at each call',
    () => EncryptedBackend(
      inner: create(),
      encryptor: FakeEncryptor(streamChunkSize: 64),
      keyResolver: NewKeyEachCall(),
    ),
    volumes: volumes,
  );
}

void _runOwnKey(
  String name,
  StorageBackend Function() create, {
  required bool volumes,
}) {
  group('one key as source and destination: $name', () {
    late StorageBackend backend;

    setUp(() async {
      backend = create();
      await backend.write(
        'k',
        _data,
        WriteOptions(
          contentType: 'a/a',
          metadata: const {'m': '1'},
          agedFrom: _aged,
        ),
      );
    });
    tearDown(() => backend.dispose());

    Future<ObjectInfo> whole() async {
      expect(await backend.read('k'), _data);
      final info = (await backend.head('k'))!;
      expect(info.contentType, 'a/a');
      expect(info.metadata, {'m': '1'});
      expect(info.size, _data.length);
      return info;
    }

    test(
      'a move leaves the object, its etag, age and time as they are',
      () async {
        final before = await whole();
        expect(before.agedFrom, _aged);
        await backend.capabilities.mover!.move('k', 'k');
        final after = await whole();
        expect(after.etag, before.etag);
        expect(after.agedFrom, _aged);
        expect(after.lastModified, before.lastModified);
      },
    );

    test('a move of a missing key throws ObjectNotFoundError', () async {
      await expectLater(
        backend.capabilities.mover!.move('nope', 'nope'),
        throwsA(isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'nope')),
      );
      expect(await backend.exists('nope'), isFalse);
    });

    test('a copy is a new object of the same bytes and metadata: a new etag '
        'and no age stamp', () async {
      final before = await whole();
      await backend.copy('k', 'k');
      final after = await whole();
      if (backend.capabilities.conditions) {
        expect(after.etag, isNot(before.etag));
      } else {
        expect(after.etag, isNull);
      }
      expect(after.agedFrom, isNull);
    });

    test('a metadata replace with the same metadata takes a new etag and keeps '
        'the age and the time', () async {
      final before = await whole();
      await backend.replaceMetadata(
        'k',
        contentType: 'a/a',
        metadata: const {'m': '1'},
      );
      final after = await whole();
      if (backend.capabilities.conditions) {
        expect(after.etag, isNot(before.etag));
      }
      expect(after.agedFrom, _aged);
      expect(after.lastModified, before.lastModified);
    });

    if (volumes) {
      test('a volume copied or moved onto its own key is a KeyConflictError, '
          'and stays', () async {
        final host = backend.capabilities.volumes!;
        await host.create('db');
        await expectLater(
          host.copyTo('db', host, 'db'),
          throwsA(isA<KeyConflictError>()),
        );
        await expectLater(
          host.moveTo('db', host, 'db'),
          throwsA(isA<KeyConflictError>()),
        );
        expect(await host.keys(''), ['db']);
        await expectLater(
          host.moveTo('none', host, 'none'),
          throwsA(isA<ObjectNotFoundError>()),
        );
      });
    }
  });
}
