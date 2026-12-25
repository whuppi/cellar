/// The suites the cipher suite conformance checks run against in this tree: the
/// three that cellar numbers and one of an application's own, in pure Dart. For
/// tests only; cellar ships no cipher.
library;

import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cryptography/cryptography.dart' hide Hash;
import 'package:cryptography/dart.dart';

/// Suite 1, AES-256-GCM.
ReferenceCipherSuite referenceAes256Gcm() =>
    ReferenceCipherSuite(1, DartAesGcm.with256bits());

/// Suite 2, ChaCha20-Poly1305.
ReferenceCipherSuite referenceChaCha20Poly1305() =>
    ReferenceCipherSuite(2, const DartChacha20.poly1305Aead());

/// Suite 3, XChaCha20-Poly1305.
ReferenceCipherSuite referenceXChaCha20Poly1305() =>
    ReferenceCipherSuite(3, DartXchacha20.poly1305Aead());

/// A suite with a number of an application's own.
ReferenceCipherSuite referenceOwnSuite() =>
    ReferenceCipherSuite(200, const DartChacha20.poly1305Aead());

/// A [CipherSuite] over a cipher of `package:cryptography`.
class ReferenceCipherSuite implements CipherSuite {
  ReferenceCipherSuite(this.id, this._cipher);

  final Cipher _cipher;

  @override
  final int id;

  @override
  int get nonceLength => _cipher.nonceLength;

  @override
  Future<SuiteKey> importKey(Uint8List keyBytes) async {
    if (keyBytes.length != 32) {
      throw ArgumentError.value(keyBytes.length, 'keyBytes', 'is not 32 bytes');
    }
    return ReferenceSuiteKey(Uint8List.fromList(keyBytes));
  }

  void _checkNonce(Uint8List nonce) {
    if (nonce.length != nonceLength) {
      throw ArgumentError.value(
        nonce.length,
        'nonce',
        'is not $nonceLength bytes',
      );
    }
  }

  @override
  Future<Uint8List> seal(
    SuiteKey suiteKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) async {
    _checkNonce(nonce);
    final box = await _cipher.encrypt(
      Uint8List.fromList(plaintext),
      secretKey: SecretKeyData((suiteKey as ReferenceSuiteKey).bytes),
      nonce: Uint8List.fromList(nonce),
      aad: Uint8List.fromList(associatedData),
    );
    return Uint8List.fromList([...box.cipherText, ...box.mac.bytes]);
  }

  @override
  Future<Uint8List> open(
    SuiteKey suiteKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) async {
    _checkNonce(nonce);
    if (sealed.length < 16) throw const SealAuthenticationError();
    final end = sealed.length - 16;
    try {
      return Uint8List.fromList(
        await _cipher.decrypt(
          SecretBox(
            sealed.sublist(0, end),
            nonce: Uint8List.fromList(nonce),
            mac: Mac(sealed.sublist(end)),
          ),
          secretKey: SecretKeyData((suiteKey as ReferenceSuiteKey).bytes),
          aad: Uint8List.fromList(associatedData),
        ),
      );
    } on SecretBoxAuthenticationError {
      throw const SealAuthenticationError();
    }
  }
}

/// The key of a [ReferenceCipherSuite].
class ReferenceSuiteKey implements SuiteKey {
  ReferenceSuiteKey(this.bytes);

  /// The 32 bytes the suite works with.
  final Uint8List bytes;

  @override
  void dispose() {}
}
