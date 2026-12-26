/// A bucket on the filesystem that holds encrypted objects, opened without
/// encryption: what a handle of such an object is. Then objects whose metadata
/// file a cut of 1.0.0 left empty or short, with encryption and without.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../harness/fake_encryptor.dart';
import '../../harness/test_encryption.dart';
import '../../harness/temp_dir.dart';

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

void registerLockedFilesTests() {
  group('encrypted objects in a folder', () {
    late String base;
    late List<String> notices;

    setUp(() async {
      final folder = await makeTempDir('cellar_locked_');
      addTearDown(() => folder.delete(recursive: true));
      base = folder.path;
      notices = [];
    });

    Future<Cellar> opened({required bool encrypted}) async {
      final cellar = Cellar(
        name: 'app',
        roots: StorageRoots(persistent: '$base/p', purgeable: '$base/c'),
        buckets: const {
          'main': BucketConfig(encryptionMode: EncryptionMode.byDefault),
        },
        defaultBucket: 'main',
        encryption: encrypted
            ? testEncryption(
                encryptorFormat: testEncryptorFormat(
                  encryptor: FakeEncryptor(),
                  key: 'key',
                ),
              )
            : null,
        onNotice: (notice) => notices.add(notice.message),
      );
      await cellar.open();
      addTearDown(cellar.dispose);
      return cellar;
    }

    String body(String key) => '$base/p/app/main/$key';

    Future<Uint8List> bytesOf(MaterializedObject handle) async {
      final bytes = File((handle as MaterializedFile).path).readAsBytesSync();
      await handle.dispose();
      return bytes;
    }

    Future<Uint8List> bytesIn(Stream<List<int>> stream) async {
      final all = BytesBuilder();
      await stream.forEach(all.add);
      return all.takeBytes();
    }

    test('without encryption a handle is made of the stored bytes only when '
        'they are asked for', () async {
      final cellar = await opened(encrypted: true);
      await cellar.write('secret', _bytes('the secret'));
      await cellar.write('open', _bytes('the open'), encrypt: false);
      await cellar.dispose();

      final locked = await opened(encrypted: false);
      await expectLater(
        locked.materialize('secret'),
        throwsA(isA<EncryptionKeyMissingError>()),
      );
      expect(
        await bytesOf(await locked.materialize('secret', decrypt: false)),
        File(body('secret')).readAsBytesSync(),
      );
      expect(
        await bytesOf(await locked.materialize('open')),
        _bytes('the open'),
      );
    });

    /// The bucket as a cut of 1.0.0 leaves it: `secret` is the ciphertext of
    /// [plain], whole, and `open` a plain object, and the metadata file of each
    /// holds [left]: 1.0.0 wrote that file in place, after the body. With
    /// [encrypted] the ciphertext is given.
    Future<void> layCut(
      String left,
      Uint8List plain, {
      bool encrypted = false,
    }) async {
      Directory('$base/p/app/main').createSync(recursive: true);
      final cipher = encrypted
          ? plain
          : await FakeEncryptor().encryptBytes(plain, 'key');
      File(body('secret')).writeAsBytesSync(cipher);
      File(body('open')).writeAsBytesSync(_bytes('the open'));
      for (final key in ['secret', 'open']) {
        File('${body(key)}.meta.json').writeAsStringSync(left);
      }
    }

    final plain = _bytes('the secret text');
    for (final (name, left) in [
      ('empty', ''),
      ('short', '{"contentType":"a/b","metad'),
      ('blank', '\u0000' * 40),
    ]) {
      group('with a metadata file left $name', () {
        test('the encryption layer lets the bytes decide', () async {
          await layCut(left, plain);
          final cellar = await opened(encrypted: true);

          expect(await cellar.read('secret'), plain);
          expect(await bytesIn(cellar.readStream('secret')), plain);
          expect(
            await cellar.readRange('secret', start: 4, length: 6),
            plain.sublist(4, 10),
          );
          expect(await bytesOf(await cellar.materialize('secret')), plain);
          final info = (await cellar.head('secret'))!;
          expect(info.encrypted, isTrue);
          expect(info.size, plain.length);
          expect(info.metadata, isEmpty);

          // No header says what these bytes are, and the record that could is
          // damaged: they may be ciphertext, so no read hands them out.
          final damaged = throwsA(isA<CorruptedRecordError>());
          await expectLater(cellar.read('open'), damaged);
          await expectLater(cellar.readStream('open').drain<void>(), damaged);
          await expectLater(
            cellar.readRange('open', start: 0, length: 2),
            damaged,
          );
          await expectLater(cellar.materialize('open'), damaged);
          await expectLater(cellar.head('open'), damaged);
          expect(
            await bytesOf(await cellar.materialize('open', decrypt: false)),
            _bytes('the open'),
          );

          // It is listed, with a null info; `list`, which has no null, gives
          // the stored size and calls it encrypted.
          expect(
            {
              await for (final entry in cellar.walk('', withInfo: true))
                entry.key: entry.info?.size,
            },
            {'secret': plain.length, 'open': null},
          );
          expect(
            {
              for (final info in await cellar.list(''))
                info.key: (info.encrypted, info.size),
            },
            {'secret': (true, plain.length), 'open': (true, 8)},
          );

          // A write with no condition replaces it, and a delete removes it.
          await cellar.write('open', _bytes('new'));
          expect(await cellar.read('open'), _bytes('new'));
          await layCut(left, plain);
          await cellar.delete('open');
          expect(await cellar.exists('open'), isFalse);
        });

        test('a copy, a move and a metadata change keep the object '
            'readable', () async {
          await layCut(left, plain);
          final cellar = await opened(encrypted: true);

          await cellar.copy('secret', 'copied');
          await cellar.replaceMetadata('secret', metadata: {'m': '1'});
          expect(await cellar.read('secret'), plain);
          expect((await cellar.head('secret'))!.metadata, {'m': '1'});
          // The change sealed the object: the cut one of 1.0.0 is laid again.
          await layCut(left, plain);
          await cellar.move('secret', 'moved');
          await expectLater(
            cellar.move('open', 'open2'),
            throwsA(isA<CorruptedRecordError>()),
          );

          for (final key in ['copied', 'moved']) {
            expect(await cellar.read(key), plain, reason: key);
            expect((await cellar.head(key))!.encrypted, isTrue, reason: key);
          }
          // The object with no header is where it was, whole.
          expect(await cellar.exists('open2'), isFalse);
          expect(File(body('open')).readAsBytesSync(), _bytes('the open'));
        });

        test('without encryption, over a store with a mark, each read throws '
            'until the key is written', () async {
          await layCut(left, plain);
          await (await opened(encrypted: true)).dispose();
          notices.clear();
          final cellar = await opened(encrypted: false);
          final damaged = throwsA(isA<CorruptedRecordError>());

          for (final key in ['secret', 'open']) {
            final stored = File(body(key)).readAsBytesSync();
            await expectLater(cellar.read(key), damaged);
            await expectLater(cellar.readStream(key).drain<void>(), damaged);
            await expectLater(
              cellar.readRange(key, start: 0, length: 2),
              damaged,
            );
            await expectLater(cellar.materialize(key), damaged);
            await expectLater(cellar.copy(key, 'k2'), damaged);
            await expectLater(cellar.move(key, 'k2'), damaged);
            await expectLater(cellar.replaceMetadata(key), damaged);
            expect(
              await bytesOf(await cellar.materialize(key, decrypt: false)),
              stored,
            );
          }
          expect(await cellar.exists('k2'), isFalse);
          await cellar.write('secret', _bytes('new'));
          expect(await cellar.read('secret'), _bytes('new'));
        });

        test('in a store with no mark the stored bytes are handed out, and one '
            'notice names the first key', () async {
          await layCut(left, plain);
          final cellar = await opened(encrypted: false);

          expect(await cellar.read('open'), _bytes('the open'));
          expect(
            await cellar.read('secret'),
            File(body('secret')).readAsBytesSync(),
          );
          await cellar.head('open');
          await cellar.head('secret');
          final told = [
            for (final notice in notices)
              if (notice.contains('metadata file')) notice,
          ];
          expect(told, hasLength(1));
          expect(told.single, contains('"open"'));
        });

        test('an age stamp leaves the damage to be seen', () async {
          await layCut(left, plain);
          final backend = FileSystemBackend('$base/p/app/main');
          addTearDown(backend.dispose);
          final etag = (await backend.head('secret'))!.etag!;

          await backend.capabilities.ageStamps!.stamp(
            'secret',
            agedFrom: DateTime.utc(2026),
            ifMatch: etag,
          );

          expect(File('${body('secret')}.meta.json').readAsStringSync(), left);
        });
      });
    }

    test('a streamed object whose metadata file is cut reads through the '
        'layer', () async {
      final long = Uint8List.fromList([
        for (var i = 0; i < 200000; i++) i & 0xFF,
      ]);
      // As 1.0.0 streamed it, before this build opens the store.
      final body = BytesBuilder();
      await FakeEncryptor()
          .encryptStream(Stream.value(long), 'key')
          .forEach(body.add);
      await layCut('', body.takeBytes(), encrypted: true);
      final cellar = await opened(encrypted: true);

      expect(await cellar.read('secret'), long);
      expect((await cellar.head('secret'))!.size, long.length);
      expect(
        await cellar.readRange('secret', start: 150000, length: 9),
        long.sublist(150000, 150009),
      );
    });
  });
}
