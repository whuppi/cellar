/// What a cipher must show before an object is read or written with it.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/encryption/seal_cipher.dart';
import 'package:crypto/crypto.dart';

import 'seal_constants.dart';
import 'seal_keys.dart';
import 'seal_known_answers.dart';

/// Checks how [cipher] behaves, its known answers when cellar names it, and the
/// hash the format uses. Throws a [StateError] that names the cipher and the
/// first check it failed.
Future<void> selfTestCipher(SealCipher cipher) async {
  _testHash();
  try {
    _expect(sealCipherIsAssigned(cipher.id), 'its number is not assigned');
    _expect(
      cipher.nonceLength == 12 || cipher.nonceLength == 24,
      'its nonce length is not 12 or 24',
    );
    final named = sealNonceLengthOf(cipher.id);
    _expect(
      named == null || named == cipher.nonceLength,
      'its nonce length is not the one of its number',
    );
    await _testLists(cipher);
    await _testBehaviour(cipher);
    await _testKeyIsCopied(cipher);
    await _testCallsStandAlone(cipher);
    await _testKeysStandAlone(cipher);
    await _testKnownAnswers(cipher);
  } on _Failed catch (failed) {
    throw _failure(cipher, failed.what);
  } catch (error) {
    throw _failure(cipher, 'it threw $error');
  }
}

StateError _failure(SealCipher cipher, String what) =>
    StateError('cipher ${cipher.id} failed its self-test: $what');

final class _Failed implements Exception {
  const _Failed(this.what);

  final String what;
}

void _expect(bool holds, String what) {
  if (!holds) throw _Failed(what);
}

Uint8List _bytes(int length, int first) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (first + i) % 256]);

/// A copy of [bytes] with one bit of the byte at [index] flipped.
Uint8List _flipped(Uint8List bytes, int index) =>
    Uint8List.fromList(bytes)..[index] ^= 1;

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Calls [body] with [keyBytes] imported, and disposes the key after it.
Future<void> _withKey(
  SealCipher cipher,
  Uint8List keyBytes,
  Future<void> Function(CipherKey key) body,
) async {
  final key = await cipher.importKey(keyBytes);
  try {
    await body(key);
  } finally {
    key.dispose();
  }
}

/// The cipher answers in lists of its own, and leaves the ones it is given as
/// they are.
Future<void> _testLists(SealCipher cipher) async {
  final keyBytes = _bytes(sealKeyLength, 1);
  final nonce = _bytes(cipher.nonceLength, 65);
  final plaintext = _bytes(33, 97);
  final data = _bytes(5, 161);
  await _withKey(cipher, keyBytes, (key) async {
    final given = Uint8List.fromList(plaintext);
    final sealed = await cipher.seal(key, nonce, given, data);
    final result = Uint8List.fromList(sealed);
    final input = Uint8List.fromList(sealed);
    final opened = await cipher.open(key, nonce, input, data);
    final unchanged =
        _same(keyBytes, _bytes(sealKeyLength, 1)) &&
        _same(nonce, _bytes(cipher.nonceLength, 65)) &&
        _same(data, _bytes(5, 161)) &&
        _same(given, plaintext) &&
        _same(input, result);
    given.fillRange(0, given.length, 0);
    input.fillRange(0, input.length, 0);
    _expect(
      _same(sealed, result) && _same(opened, plaintext),
      'an answer shares memory with its input',
    );
    _expect(unchanged, 'it changes a list it is given');
  });
}

Future<void> _testBehaviour(SealCipher cipher) async {
  final keyBytes = _bytes(sealKeyLength, 1);
  final nonce = _bytes(cipher.nonceLength, 65);
  final plaintext = _bytes(33, 97);
  final data = _bytes(5, 161);
  final empty = Uint8List(0);

  Future<void> refuses(
    CipherKey key,
    String what, {
    Uint8List? useNonce,
    required Uint8List sealed,
    Uint8List? useData,
  }) async {
    try {
      await cipher.open(key, useNonce ?? nonce, sealed, useData ?? data);
    } on SealAuthenticationError {
      return;
    }
    throw _Failed('it opens $what');
  }

  late final Uint8List sealed;
  await _withKey(cipher, keyBytes, (key) async {
    sealed = await cipher.seal(key, nonce, plaintext, data);
    _expect(
      sealed.length == plaintext.length + sealTagLength,
      'a result is not 16 bytes longer than its plaintext',
    );
    _expect(
      !_same(Uint8List.sublistView(sealed, 0, plaintext.length), plaintext),
      'its ciphertext is the plaintext',
    );
    _expect(
      _same(await cipher.open(key, nonce, sealed, data), plaintext),
      'what it sealed opens to other bytes',
    );
    _expect(
      _same(await cipher.seal(key, nonce, plaintext, data), sealed),
      'the same call gives other bytes the second time',
    );
    for (var i = 0; i < nonce.length; i++) {
      await refuses(
        key,
        'under a nonce with another byte $i',
        useNonce: _flipped(nonce, i),
        sealed: sealed,
      );
    }
    for (var i = plaintext.length; i < sealed.length; i++) {
      await refuses(
        key,
        'with another byte ${i - plaintext.length} of the tag',
        sealed: _flipped(sealed, i),
      );
    }
    await refuses(key, 'a changed ciphertext', sealed: _flipped(sealed, 7));
    await refuses(
      key,
      'with other associated data',
      sealed: sealed,
      useData: _flipped(data, 4),
    );
    for (final length in [0, sealTagLength - 1]) {
      await refuses(
        key,
        'an input of $length bytes',
        sealed: Uint8List(length),
      );
    }

    final sealedEmpty = await cipher.seal(key, nonce, empty, empty);
    _expect(
      sealedEmpty.length == sealTagLength,
      'an empty plaintext does not seal to 16 bytes',
    );
    _expect(
      (await cipher.open(key, nonce, sealedEmpty, empty)).isEmpty,
      'a sealed empty plaintext does not open to nothing',
    );
    await refuses(
      key,
      'a changed empty plaintext',
      sealed: _flipped(sealedEmpty, 0),
      useData: empty,
    );
    await refuses(
      key,
      'an empty plaintext under another nonce',
      useNonce: _flipped(nonce, nonce.length - 1),
      sealed: sealedEmpty,
      useData: empty,
    );
  });
  for (var i = 0; i < sealKeyLength; i++) {
    await _withKey(
      cipher,
      _flipped(keyBytes, i),
      (key) => refuses(key, 'under a key with another byte $i', sealed: sealed),
    );
  }
}

Future<void> _testKeyIsCopied(SealCipher cipher) async {
  final keyBytes = _bytes(sealKeyLength, 1);
  final nonce = _bytes(cipher.nonceLength, 65);
  final plaintext = _bytes(33, 97);
  await _withKey(cipher, keyBytes, (key) async {
    final before = await cipher.seal(key, nonce, plaintext, Uint8List(0));
    keyBytes.fillRange(0, keyBytes.length, 0);
    _expect(
      _same(await cipher.seal(key, nonce, plaintext, Uint8List(0)), before),
      'its key changes with the list it was imported from',
    );
  });
}

/// The same bytes as [bytes], as a view into a larger buffer.
Uint8List _viewOf(Uint8List bytes) {
  final larger = Uint8List(bytes.length + 12)
    ..fillRange(0, bytes.length + 12, 0xA5)
    ..setAll(5, bytes);
  return Uint8List.sublistView(larger, 5, 5 + bytes.length);
}

/// An answer stays as it is through the next call, a list is read anew by
/// every call, and of a view into a buffer only its own bytes are read.
Future<void> _testCallsStandAlone(SealCipher cipher) async {
  final nonce = _bytes(cipher.nonceLength, 65);
  final plaintext = _bytes(33, 97);
  final data = _bytes(5, 161);
  await _withKey(cipher, _bytes(sealKeyLength, 1), (key) async {
    final sealed = await cipher.seal(key, nonce, plaintext, data);
    final kept = Uint8List.fromList(sealed);
    final otherPlaintext = _bytes(33, 5);
    final other = await cipher.seal(key, nonce, otherPlaintext, data);
    _expect(_same(sealed, kept), 'an answer shares memory with the next one');
    final opened = await cipher.open(key, nonce, kept, data);
    await cipher.open(key, nonce, other, data);
    _expect(
      _same(opened, plaintext),
      'an answer shares memory with the next one',
    );

    _expect(
      _same(
            await cipher.seal(
              key,
              _viewOf(nonce),
              _viewOf(plaintext),
              _viewOf(data),
            ),
            kept,
          ) &&
          _same(
            await cipher.open(
              key,
              _viewOf(nonce),
              _viewOf(kept),
              _viewOf(data),
            ),
            plaintext,
          ),
      'it reads past a view into a larger buffer',
    );

    final fresh = await cipher.seal(
      key,
      _flipped(nonce, 0),
      otherPlaintext,
      _flipped(data, 0),
    );
    nonce[0] ^= 1;
    plaintext.setAll(0, otherPlaintext);
    data[0] ^= 1;
    _expect(
      _same(await cipher.seal(key, nonce, plaintext, data), fresh),
      'it keeps a list it was given before',
    );
  });
}

/// A key goes on working after another one of the same bytes is disposed.
Future<void> _testKeysStandAlone(SealCipher cipher) async {
  // Bytes no other step imports: a cipher that shares its keys gives a disposed
  // one again, and two of those agree with each other.
  final keyBytes = _bytes(sealKeyLength, 129);
  final nonce = _bytes(cipher.nonceLength, 65);
  final plaintext = _bytes(33, 97);
  final empty = Uint8List(0);
  await _withKey(cipher, keyBytes, (key) async {
    late final Uint8List sealed;
    await _withKey(cipher, keyBytes, (gone) async {
      sealed = await cipher.seal(gone, nonce, plaintext, empty);
    });
    _expect(
      _same(await cipher.seal(key, nonce, plaintext, empty), sealed),
      'its key stops working when another key of the same bytes is disposed',
    );
  });
}

Future<void> _testKnownAnswers(SealCipher cipher) async {
  for (final answer in sealKnownAnswers) {
    if (answer.cipherId != cipher.id) continue;
    await _withKey(cipher, _unhex(answer.key), (key) async {
      final sealed = await cipher.seal(
        key,
        _unhex(answer.nonce),
        _unhex(answer.plaintext),
        _unhex(answer.associatedData),
      );
      _expect(
        _same(sealed, _unhex(answer.sealed)),
        'another answer than ${answer.source}',
      );
    });
  }
  final chunkAnswer = sealChunkAnswers[cipher.id];
  if (chunkAnswer == null) return;
  final chunk = Uint8List.fromList([for (var i = 0; i < 4096; i++) i % 251]);
  await _withKey(cipher, _unhex(chunkAnswer.key), (key) async {
    final sealed = await cipher.seal(
      key,
      Uint8List(cipher.nonceLength),
      chunk,
      Uint8List(0),
    );
    _expect(
      sha256.convert(sealed).toString() == chunkAnswer.sha256,
      'another chunk than the vectors of the seal format',
    );
  });
}

void _testHash() {
  final mac = Hmac(
    sha256,
    ascii.encode(hmacAnswer.key),
  ).convert(ascii.encode(hmacAnswer.data));
  final derived = hkdfSha256(
    salt: _unhex(hkdfAnswer.salt),
    ikm: _unhex(hkdfAnswer.ikm),
    info: _unhex(hkdfAnswer.info),
  );
  if (mac.toString() != hmacAnswer.mac ||
      !_same(derived, _unhex(hkdfAnswer.output))) {
    throw StateError('the hash of the seal format failed its self-test');
  }
}

Uint8List _unhex(String text) => Uint8List.fromList([
  for (var i = 0; i < text.length; i += 2)
    int.parse(text.substring(i, i + 2), radix: 16),
]);
