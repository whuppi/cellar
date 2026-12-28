/// Objects that 1.0.0 copied or moved to a place that does not encrypt: it
/// stored the bytes plain and kept the names that say they are encrypted. The
/// stores were made by the 1.0.0 package itself (tool/compat/cut_1_0_0), on the
/// filesystem, through its chunk layer and in Chrome; the caller of
/// [runTransferredObjects] opens them.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../tool/compat/api_2/encryptor.dart';
import '../../tool/compat/core/test_encryptor.dart';
import 'header_reads.dart';
import 'test_encryption.dart';
import 'timeouts.dart';

final _text = Uint8List.fromList(utf8.encode('the secret text'));

/// [_text] as an application added to it, before it wrote the object back with
/// the metadata it had.
final _grown = Uint8List.fromList(
  utf8.encode('the secret text, and much more of it than a header is long'),
);

/// One store of 1.0.0, opened by today's backend.
typedef TransferredStore = ({
  StorageBackend backend,

  /// Reads a handle of the store, null where the test cannot.
  Future<Uint8List> Function(MaterializedObject handle)? bytesOf,

  /// Moves the old layout into today's, null where there is none.
  Future<void> Function()? drain,
});

/// Runs the tests over the store [open] makes afresh for each. [twice] says
/// whether it holds the object 1.0.0 transferred a second time. A real encrypted
/// object of the store costs [readsOfReal] header reads at a head.
void runTransferredObjects(
  String label,
  Future<TransferredStore> Function() open, {
  required bool twice,
  int readsOfReal = 0,
}) {
  group('objects 1.0.0 stored plain under encrypted names: $label', () {
    const encryptor = TestObjectEncryptorV2();
    final plain = {
      'copied': _text,
      'moved': _text,
      'by_hand': _text,
      'grown': _grown,
      'like_ciphertext': testEncryptBytes(_text, 'other key'),
      'empty': Uint8List(0),
      'no_size': _text,
      if (twice) 'twice': _text,
    };
    late TransferredStore store;
    late HeaderReads reads;
    late EncryptedBackend layer;

    EncryptedBackend over(StorageBackend inner) => encryptedOver(
      inner,
      encryption: testEncryption(
        encryptorFormat: testEncryptorFormat(encryptor: encryptor, key: 'key'),
      ),
    );

    setUp(() async {
      store = await open();
      reads = HeaderReads(store.backend, encryptor.headerSize);
      layer = over(reads);
    });

    Future<void> expectPlain(String key, Uint8List content) async {
      expect(await layer.read(key), content, reason: key);
      final streamed = BytesBuilder();
      await layer.readStream(key).forEach(streamed.add);
      expect(streamed.takeBytes(), content, reason: key);
      expect(
        await layer.readRange(key, start: 0, length: 4),
        content.take(4),
        reason: key,
      );
      final info = (await layer.head(key))!;
      expect(info.encrypted, isFalse, reason: key);
      expect(info.size, content.length, reason: key);
      expect(info.metadata.keys, isNot(contains('encrypted')), reason: key);
      expect(info.metadata.keys, isNot(contains('originalSize')), reason: key);
      final bytesOf = store.bytesOf;
      final materializer = layer.capabilities.materializer;
      if (bytesOf != null && materializer != null) {
        final handle = await materializer.materialize(key);
        expect(await bytesOf(handle), content, reason: key);
        await handle.dispose();
      }
    }

    Future<void> expectReal(String key) async {
      expect(await layer.read(key), _text);
      final info = (await layer.head(key))!;
      expect(info.encrypted, isTrue);
      expect(info.size, _text.length);
    }

    test('every read gives the stored bytes, and head says plain', () async {
      for (final MapEntry(:key, value: content) in plain.entries) {
        await expectPlain(key, content);
      }
      expect((await layer.head('copied'))!.contentType, 'a/b');
      expect((await layer.head('copied'))!.metadata, {'m': '1'});
      await expectReal('real');
      final page = await layer.listPage('', limit: 100, withInfo: true);
      expect(
        {
          for (final entry in page.entries)
            if (!entry.key.startsWith('.'))
              entry.key: (entry.info!.encrypted, entry.info!.size),
        },
        {
          for (final MapEntry(:key, value: content) in plain.entries)
            key: (false, content.length),
          'real': (true, _text.length),
        },
      );
    }, timeout: t(30));

    test('the sizes say it, and no byte is read', () async {
      await layer.head('real');
      for (final key in plain.keys) {
        if (key == 'no_size') continue;
        reads.count = 0;
        await layer.head(key);
        // No ciphertext of the size it names is as long, so its bytes say it.
        expect(reads.count, key == 'grown' ? 1 : 0, reason: key);
      }
      reads.count = 0;
      // An object no longer than a header is plain without a look.
      await layer.head('no_size');
      expect(reads.count, 0);
      await layer.head('real');
      expect(reads.count, readsOfReal);
    }, timeout: t(30));

    test('a stamp and a move inside the bucket change no answer', () async {
      for (final MapEntry(:key, value: content) in plain.entries) {
        final etag = (await layer.head(key))!.etag;
        if (etag != null) {
          try {
            await layer.capabilities.ageStamps?.stamp(
              key,
              agedFrom: DateTime.utc(2026),
              ifMatch: etag,
            );
          } on PreconditionFailedError {
            // An object still in the old layout takes no stamp, and a pass skips
            // it as one that changed.
            expect(store.drain, isNotNull, reason: key);
          }
        }
        await expectPlain(key, content);
        final mover = layer.capabilities.mover;
        if (mover == null) continue;
        await mover.move(key, '$key-moved');
        await expectPlain('$key-moved', content);
        expect(await layer.exists(key), isFalse);
        await layer.copy('$key-moved', '$key-copy');
        await expectPlain('$key-copy', content);
      }
    }, timeout: t(30));

    test('a metadata change drops the names, and settles what the object '
        'is', () async {
      for (final MapEntry(:key, value: content) in plain.entries) {
        await layer.replaceMetadata(key, metadata: {'n': '2'});
        reads.count = 0;
        expect((await layer.head(key))!.metadata, {'n': '2'});
        expect(reads.count, 0, reason: key);
        expect((await store.backend.head(key))!.metadata, {'n': '2'});
        await expectPlain(key, content);
      }
      await layer.replaceMetadata('real', metadata: {'n': '2'});
      reads.count = 0;
      expect((await layer.head('real'))!.metadata, {'n': '2'});
      expect(reads.count, 0);
      await expectReal('real');
    }, timeout: t(30));

    test('the answers stay after the old layout is drained', () async {
      final drain = store.drain;
      if (drain == null) {
        markTestSkipped('this store has no old layout to drain');
        return;
      }
      await layer.head('copied');
      await drain();
      for (final MapEntry(:key, value: content) in plain.entries) {
        await expectPlain(key, content);
      }
      await expectReal('real');
    }, timeout: t(30));

    test(
      'without encryption the sizes answer too: a stored plain object reads, '
      'a real encrypted one is refused',
      () async {
        // The open with encryption writes the mark the guard looks for.
        await layer.write('new', _text);
        final cellar = Cellar.withBackends({
          'main': store.backend,
        }, defaultBucket: 'main');
        await cellar.open();
        addTearDown(cellar.dispose);

        for (final MapEntry(:key, value: content) in plain.entries) {
          if (key == 'no_size' || key == 'grown') continue;
          expect(await cellar.read(key), content, reason: key);
          final info = (await cellar.head(key))!;
          expect(info.encrypted, isFalse, reason: key);
          expect(info.metadata.keys, isNot(contains('encrypted')), reason: key);
        }
        for (final key in ['real', 'new']) {
          await expectLater(
            cellar.read(key),
            throwsA(isA<EncryptionKeyMissingError>()),
            reason: key,
          );
        }
      },
      timeout: t(30),
    );

    test(
      'without encryption a plain object whose record names another size, or '
      'none, is refused: only an encryptor can tell it is plain',
      () async {
        await layer.write('new', _text);
        final cellar = Cellar.withBackends({
          'main': store.backend,
        }, defaultBucket: 'main');
        await cellar.open();
        addTearDown(cellar.dispose);

        for (final key in ['grown', 'no_size']) {
          await expectLater(
            cellar.read(key),
            throwsA(isA<EncryptionKeyMissingError>()),
            reason: key,
          );
          expect(await store.backend.read(key), plain[key], reason: key);
        }
      },
      timeout: t(30),
    );
  });
}
