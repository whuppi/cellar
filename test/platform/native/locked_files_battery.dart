/// A bucket on the filesystem that holds encrypted objects, opened without
/// encryption: what a handle of such an object is.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../harness/fake_encryptor.dart';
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
        buckets: const {'main': BucketConfig()},
        defaultBucket: 'main',
        encryption: encrypted
            ? CellarEncryption(
                encryptor: FakeEncryptor(),
                keyResolver: const FixedKeyResolver('key'),
              )
            : null,
        onNotice: notices.add,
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
  });
}
