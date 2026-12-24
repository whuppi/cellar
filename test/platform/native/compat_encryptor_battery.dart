// vm-only: the test encryptor writes the same bytes through release v1.0.0's
// `FileEncryptor` (run by its own SDK through run_tag.sh) and through today's
// `ObjectEncryptor`, for the same plaintexts and key. Tagged `cross-version`, so
// `make test-cross-version` runs it.
library;

import 'package:test/test.dart';

import '../../../tool/compat/api_2/encryptor.dart';
import '../../../tool/compat/core/test_encryptor.dart';
import '../../../tool/compat/native/cross_version.dart';
import '../../harness/timeouts.dart';

/// Today's encryptor's check: the same JSON shape the release's runner prints.
Future<Map<String, Object?>> _todayCheck() async {
  const encryptor = TestObjectEncryptorV2();
  final entries = <Map<String, Object?>>[];
  for (final plain in testEncryptorCheckInputs()) {
    final whole = await encryptor.encryptBytes(plain, testEncryptionKey);
    final streamed = await encryptor
        .encryptStream(Stream.value(plain), testEncryptionKey)
        .expand((piece) => piece)
        .toList();
    final back = await encryptor.decryptBytes(whole, testEncryptionKey);
    entries.add({
      'bytes': testHex(whole),
      'stream': testHex(streamed),
      'roundtrip': testHex(back) == testHex(plain),
    });
  }
  return {'check': entries};
}

void registerCompatEncryptorTests() {
  test(
    'the test encryptor writes the same bytes through 1.0.0 FileEncryptor and '
    'today ObjectEncryptor',
    () async {
      final today = await _todayCheck();
      final release = await runTagEncryptCheck(tag: 'v1.0.0');
      expect(
        release,
        today,
        reason: 'the release and today write different bytes for the same plaintext',
      );
      final entries = [
        for (final e in (today['check']! as List<Object?>))
          e! as Map<String, Object?>,
      ];
      expect(entries, hasLength(testEncryptorCheckInputs().length));
      // The empty plaintext is the header and one empty chunk's MAC: 32 + 4 bytes.
      expect(entries.first['bytes'], hasLength(72));
      for (final e in entries) {
        expect(
          e['stream'],
          e['bytes'],
          reason: 'stream and whole bytes differ',
        );
        expect(e['roundtrip'], isTrue, reason: 'a ciphertext does not decrypt');
      }
    },
    tags: 'cross-version',
    timeout: t(60),
  );
}
