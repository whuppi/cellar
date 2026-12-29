/// What a sealed read leaves in memory: every chunk it opened is overwritten once
/// it is copied to its place, and so is the answer when a later chunk fails.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/foundation/growing_bytes.dart';
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/in_memory_backend.dart';
import '../harness/test_encryption.dart';
import '../harness/test_seal_ciphers.dart';
import '../harness/timeouts.dart';

/// Registers the checks of the whole read and of a range.
void runPlaintextLeftBattery() {
  group('a read that fails at a later chunk leaves no plaintext behind', () {
    for (final range in [false, true]) {
      test(range ? 'readRange' : 'read', () async {
        const chunk = 64 * 1024;
        final cipher = _FailsLater();
        final backend = encryptedOver(
          InMemoryBackend(),
          encryption: testEncryption(cipher: cipher, chunkSize: chunk),
        );
        addTearDown(backend.dispose);
        final body = bytesBy(8 * chunk, (i) => i * 7 + 3);
        await backend.write('a', body);
        final parts = <Uint8List>[];
        debugGrowingPart = parts.add;
        addTearDown(() => debugGrowingPart = null);
        Future<Uint8List> read() => range
            ? backend.readRange('a', start: 0, length: body.length)
            : backend.read('a');

        cipher.opened.clear();
        expect(await read(), body);
        expect(cipher.opened, hasLength(greaterThanOrEqualTo(8)));
        for (final opened in cipher.opened) {
          expect(opened.every((byte) => byte == 0), isTrue);
        }

        cipher
          ..opened.clear()
          ..failAt = 5;
        parts.clear();
        await expectLater(read(), throwsA(anything));
        expect(cipher.opened, hasLength(greaterThanOrEqualTo(4)));
        expect(parts, isNotEmpty);
        for (final list in [...cipher.opened, ...parts]) {
          expect(list.every((byte) => byte == 0), isTrue);
        }
      }, timeout: t(30));
    }
  });
}

/// Keeps the list of every whole chunk it opens, and refuses the chunk that
/// comes as number [failAt] since the lists were last cleared.
final class _FailsLater implements SealCipher {
  final List<Uint8List> opened = [];
  int? failAt;

  @override
  int get id => quickCipher.id;

  @override
  int get nonceLength => quickCipher.nonceLength;

  @override
  FutureOr<CipherKey> importKey(Uint8List keyBytes) =>
      quickCipher.importKey(keyBytes);

  @override
  FutureOr<Uint8List> seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) => quickCipher.seal(cipherKey, nonce, plaintext, associatedData);

  @override
  FutureOr<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) async {
    if (sealed.length >= 64 * 1024 && opened.length + 1 == failAt) {
      throw StateError('no such chunk');
    }
    final text = await quickCipher.open(
      cipherKey,
      nonce,
      sealed,
      associatedData,
    );
    if (sealed.length >= 64 * 1024) opened.add(text);
    return text;
  }
}
