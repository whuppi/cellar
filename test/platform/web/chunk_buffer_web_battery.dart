import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_frame.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_stream.dart';
import 'package:cellar/src/foundation/chunk_buffer/chunk_buffer.dart';
import 'package:test/test.dart';

import '../../harness/bytes_by.dart';
import '../../harness/test_seal_ciphers.dart';
import '../../harness/timeouts.dart';

/// Whether JavaScript reads [bytes] where they are. A copy does not see a byte
/// that is written afterwards. Compiled to JavaScript every list passes; only
/// WebAssembly can fail this.
bool _needsNoCopy(Uint8List bytes) {
  final seen = bytes.toJS.toDart;
  final first = bytes[0];
  bytes[0] = first ^ 1;
  final shared = seen[0] == bytes[0];
  bytes[0] = first;
  return shared;
}

/// Notes, for each text and each chunk it is given, whether it needs a copy.
final class _WatchingCipher implements SealCipher {
  final List<bool> sealed = [];
  final List<bool> opened = [];

  @override
  int get id => testAes256Gcm.id;

  @override
  int get nonceLength => testAes256Gcm.nonceLength;

  @override
  FutureOr<CipherKey> importKey(Uint8List keyBytes) =>
      testAes256Gcm.importKey(keyBytes);

  @override
  FutureOr<Uint8List> seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) {
    if (plaintext.isNotEmpty) sealed.add(_needsNoCopy(plaintext));
    return testAes256Gcm.seal(cipherKey, nonce, plaintext, associatedData);
  }

  @override
  FutureOr<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) {
    opened.add(_needsNoCopy(sealed));
    return testAes256Gcm.open(cipherKey, nonce, sealed, associatedData);
  }
}

/// In a browser the codec hands a cipher lists that the browser made, so
/// WebCrypto reads them without the copy that WebAssembly makes of any other.
void registerChunkBufferWebBattery() {
  group('the chunk buffer in a browser', () {
    test('JavaScript reads a new buffer, and a view of it, where it is', () {
      final buffer = newChunkBuffer(64);
      expect(_needsNoCopy(buffer), isTrue);
      expect(_needsNoCopy(Uint8List.sublistView(buffer, 16, 32)), isTrue);
    }, timeout: t(10));

    test('it is told apart from a list of Dart\'s, where there are two', () {
      final own = Uint8List(64);
      expect(isPlatformMade(newChunkBuffer(64)), isTrue);
      expect(isPlatformMade(own), _needsNoCopy(own));
      expect(
        isPlatformMade(Uint8List.sublistView(own, 8, 9)),
        isPlatformMade(own),
      );
    }, timeout: t(10));

    test('sealStream and openBody hand the cipher no list that needs a '
        'copy', () async {
      final cipher = _WatchingCipher();
      final key = await cipher.importKey(Uint8List(32));
      final text = bytesBy(9000, (i) => i % 251);
      final body = BytesBuilder();
      await sealStream(
        Stream.value(text),
        cipher: cipher,
        chunkKey: key,
        chunkExponent: 12,
      ).forEach(body.add);
      final sealed = body.takeBytes();
      final plain = BytesBuilder();
      await openBody(
        Stream.value(sealed),
        cipher: cipher,
        keyOf: (_) => key,
        lastKey: key,
        frame: sealFrame(storedLength: sealed.length, chunkExponent: 12)!,
      ).forEach(plain.add);
      expect(plain.takeBytes(), text);
      expect(cipher.sealed, [true, true, true]);
      expect(cipher.opened, [true, true, true, true]);
    }, timeout: t(10));
  });
}
