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
      final layer = EncryptedBackend(
        inner: reads,
        encryptor: encryptor,
        keyResolver: const FixedKeyResolver('key'),
      );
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
  });
}
