/// A store that keeps an object and its record in one write: the encryption
/// layer never reads a header to learn what an object is. The filesystem, which
/// keeps them apart, has its own tests (record_of_body_battery.dart).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../harness/fake_encryptor.dart';
import '../harness/header_reads.dart';
import '../harness/test_encryption.dart';

/// The layer over [inner] with [encryptor] as the reader of 1.0.0's objects.
EncryptedBackend _reading(StorageBackend inner, ObjectEncryptor encryptor) =>
    encryptedOver(
      inner,
      encryption: testEncryption(
        encryptorFormat: testEncryptorFormat(encryptor: encryptor, key: 'key'),
      ),
    );

void runHeaderReadBattery(String label, StorageBackend Function() make) {
  group('header reads: $label', () {
    test('head and a listing of whole records read no header, an old record '
        'included', () async {
      final encryptor = FakeEncryptor();
      final body = Uint8List.fromList(utf8.encode('the secret text'));
      final raw = make();
      addTearDown(raw.dispose);
      // An object of an earlier layout, whose record holds the bare names. It
      // is there before the layer opens the store, which is then an old one.
      await raw.write(
        'old',
        await encryptor.encryptBytes(body, 'key'),
        WriteOptions(
          metadata: {'encrypted': 'true', 'originalSize': '${body.length}'},
        ),
      );
      final reads = HeaderReads(raw, encryptor.headerSize);
      final layer = _reading(reads, encryptor);
      await layer.write('new', body);
      await layer.write('plain', body, const WriteOptions(encrypt: false));
      reads.count = 0;

      for (final key in ['old', 'new', 'plain']) {
        final info = (await layer.head(key))!;
        expect(info.size, body.length, reason: key);
        expect(info.encrypted, key != 'plain', reason: key);
      }
      final page = await layer.listPage('', limit: 10, withInfo: true);
      expect(
        {
          for (final entry in page.entries)
            if (!entry.key.startsWith('.')) entry.key: entry.info!.encrypted,
        },
        {'old': true, 'new': true, 'plain': false},
      );
      expect(reads.count, 0);
    });

    test('a listing looks at the bytes of an old object only when its record '
        'names no size', () async {
      final encryptor = FakeEncryptor();
      final body = Uint8List.fromList(List.generate(200, (i) => i));
      final cipher = await encryptor.encryptBytes(body, 'key');
      final raw = make();
      addTearDown(raw.dispose);
      for (var i = 0; i < 100; i++) {
        final sized = WriteOptions(
          metadata: {'encrypted': 'true', 'originalSize': '${body.length}'},
        );
        await raw.write('honest$i', cipher, sized);
        await raw.write('stored_plain$i', body, sized);
        await raw.write(
          'unsized$i',
          cipher,
          const WriteOptions(metadata: {'encrypted': 'true'}),
        );
      }
      final reads = HeaderReads(raw, encryptor.headerSize);
      final layer = _reading(reads, encryptor);
      await layer.exists('honest0');
      Future<int> cost(String prefix, {required bool encrypted}) async {
        reads.count = 0;
        final page = await layer.listPage(prefix, limit: 500, withInfo: true);
        expect(page.entries, hasLength(100));
        for (final entry in page.entries) {
          expect(entry.info!.encrypted, encrypted, reason: entry.key);
          expect(entry.info!.size, body.length, reason: entry.key);
        }
        return reads.count;
      }

      expect(await cost('honest', encrypted: true), 0);
      expect(await cost('stored_plain', encrypted: false), 0);
      expect(await cost('unsized', encrypted: true), 100);
    });

    test("in a store of this build the bare name is the application's "
        'own', () async {
      final encryptor = FakeEncryptor();
      final body = Uint8List.fromList(utf8.encode('the secret text'));
      final raw = make();
      addTearDown(raw.dispose);
      final reads = HeaderReads(raw, encryptor.headerSize);
      final layer = _reading(reads, encryptor);
      const own = {'encrypted': 'true', 'originalSize': '15'};
      await layer.write(
        'k',
        body,
        const WriteOptions(encrypt: false, metadata: own),
      );
      reads.count = 0;

      expect((await layer.head('k'))!.metadata, own);
      expect((await layer.head('k'))!.encrypted, isFalse);
      expect(await layer.read('k'), body);
      expect(reads.count, 0);
    });
  });
}
