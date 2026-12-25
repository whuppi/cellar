/// The length test of a ciphertext: which stored sizes a plaintext of a named
/// size can have.
library;

import 'dart:typed_data';

import 'package:cellar/src/decorators/encrypted/encrypted_geometry.dart';
import 'package:test/test.dart';

import '../harness/fake_encryptor.dart';

void runEncryptedGeometryBattery() {
  group('mayFrame', () {
    bool fits(int stored, int original, {int header = 32, int mac = 4}) =>
        mayFrame(
          storedSize: stored,
          originalSize: original,
          headerSize: header,
          macSize: mac,
        );

    test('takes every ciphertext an encryptor makes', () async {
      for (final chunk in [1, 7, 64]) {
        final encryptor = FakeEncryptor(streamChunkSize: chunk);
        for (final size in [0, 1, 6, 7, 8, 63, 64, 65, 200]) {
          final sealed = BytesBuilder();
          await encryptor
              .encryptStream(Stream.value(Uint8List(size)), 'key')
              .forEach(sealed.add);
          expect(
            fits(
              sealed.length,
              size,
              header: encryptor.headerSize,
              mac: encryptor.chunkMacSize,
            ),
            isTrue,
            reason: '$size bytes in chunks of $chunk',
          );
        }
      }
    });

    test('takes a header alone for an empty plaintext, and for no other', () {
      expect(fits(32, 0), isTrue);
      expect(fits(36, 0), isTrue);
      expect(fits(40, 0), isFalse);
      expect(fits(32 + 15, 15), isFalse);
    });

    test('refuses a length no chunks and MACs add up to', () {
      expect(fits(15, 15), isFalse);
      expect(fits(14, 15), isFalse);
      expect(fits(16, 15), isFalse, reason: 'one byte appended');
      expect(fits(15 + 32 + 4, 15), isTrue);
      expect(fits(15 + 32 + 5, 15), isFalse);
      expect(fits(15 + 32 + 4 * 15, 15), isTrue, reason: 'one byte a chunk');
      expect(fits(15 + 32 + 4 * 16, 15), isFalse, reason: 'an empty chunk');
    });
  });
}
