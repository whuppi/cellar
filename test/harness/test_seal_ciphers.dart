/// Ciphers for tests, over a pure-Dart library that cellar does not
/// ship, and ciphers that each break one promise of [SealCipher].
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

/// Cipher 1.
final SealCipher testAes256Gcm = _LibraryCipher(
  1,
  12,
  (key, nonce, plaintext, data) => DartAesGcm.with256bits().encryptSync(
    plaintext,
    secretKeyData: key,
    nonce: nonce,
    aad: data,
  ),
  (key, box, data) =>
      DartAesGcm.with256bits().decryptSync(box, secretKeyData: key, aad: data),
);

/// Cipher 2.
final SealCipher testChaCha20Poly1305 = _chaCha20(2);

/// ChaCha20-Poly1305 under a number of an application's own.
final SealCipher testOwnCipher = _chaCha20(200);

/// Cipher 3.
final SealCipher testXChaCha20Poly1305 = _LibraryCipher(
  3,
  24,
  (key, nonce, plaintext, data) => const DartXchacha20.poly1305Aead()
      .encryptSync(plaintext, secretKey: key, nonce: nonce, aad: data),
  (key, box, data) => const DartXchacha20.poly1305Aead().decryptSync(
    box,
    secretKey: key,
    aad: data,
  ),
);

/// A cipher that answers at once and about as fast as a native one, for a test
/// of what cellar does around a cipher. It keeps every promise for a small
/// input, which is what an open checks, and a chunk of 64 KiB or more is only
/// changed byte by byte, with a tag of zeros. NOT secure.
final SealCipher quickCipher = _Quick();

/// The ciphers that keep every promise.
final List<SealCipher> goodCiphers = [
  testAes256Gcm,
  testChaCha20Poly1305,
  testXChaCha20Poly1305,
  testOwnCipher,
];

/// One cipher for each broken promise, by what it does.
final Map<String, SealCipher> brokenCiphers = {
  'ignores the associated data': _Changed(data: (data) => Uint8List(0)),
  'ignores the nonce': _Changed(nonce: (nonce) => Uint8List(12)),
  // Its open expects the tag first too, so it agrees with itself: only the
  // known answers of a number that cellar names can tell.
  'puts the tag first': _Changed(
    id: 2,
    sealed: (sealed) => Uint8List.fromList([
      ...sealed.skip(sealed.length - 16),
      ...sealed.take(sealed.length - 16),
    ]),
    toOpen: (sealed) =>
        Uint8List.fromList([...sealed.skip(16), ...sealed.take(16)]),
  ),
  'draws its own nonce': _Changed(
    nonce: (nonce) => Uint8List.fromList([
      for (var i = 0; i < 12; i++) Random.secure().nextInt(256),
    ]),
  ),
  'returns a tag of 12 bytes': _Changed(
    sealed: (sealed) => Uint8List.sublistView(sealed, 0, sealed.length - 4),
  ),
  "keeps the caller's list of the key": _KeepsTheList(),
  'ignores the last byte of the nonce': _Changed(
    nonce: (nonce) => Uint8List.fromList(nonce)..last = 0,
  ),
  'ignores byte 7 of the nonce': _Changed(
    nonce: (nonce) => Uint8List.fromList(nonce)..[7] = 0,
  ),
  'ignores the last byte of the key': _Changed(
    key: (key) => Uint8List.fromList(key)..last = 0,
  ),
  'checks 8 bytes of the tag': _ShortCheck(),
  'opens in place': _OpensInPlace(),
  'changes the nonce it is given': _Changed(
    nonce: (nonce) {
      final used = Uint8List.fromList(nonce);
      nonce[11] ^= 1;
      return used;
    },
  ),
  'changes the key it is given': _Changed(
    key: (key) {
      final used = Uint8List.fromList(key);
      key.fillRange(0, key.length, 0);
      return used;
    },
  ),
};

_LibraryCipher _chaCha20(int id) => _LibraryCipher(
  id,
  12,
  (key, nonce, plaintext, data) => const DartChacha20.poly1305Aead()
      .encryptSync(plaintext, secretKey: key, nonce: nonce, aad: data),
  (key, box, data) => const DartChacha20.poly1305Aead().decryptSync(
    box,
    secretKey: key,
    aad: data,
  ),
);

final class _LibraryKey implements CipherKey {
  _LibraryKey(this.data);

  final SecretKeyData data;

  @override
  void dispose() {}
}

final class _LibraryCipher implements SealCipher {
  const _LibraryCipher(this.id, this.nonceLength, this._seal, this._open);

  @override
  final int id;

  @override
  final int nonceLength;

  final SecretBox Function(SecretKeyData, Uint8List, Uint8List, Uint8List)
  _seal;
  final List<int> Function(SecretKeyData, SecretBox, Uint8List) _open;

  @override
  CipherKey importKey(Uint8List keyBytes) {
    if (keyBytes.length != 32) {
      throw ArgumentError.value(keyBytes.length, 'keyBytes', 'is 32 bytes');
    }
    return _LibraryKey(SecretKeyData(Uint8List.fromList(keyBytes)));
  }

  @override
  Uint8List seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) {
    _checkNonce(nonce);
    final box = _seal(
      (cipherKey as _LibraryKey).data,
      nonce,
      plaintext,
      associatedData,
    );
    return Uint8List.fromList([...box.cipherText, ...box.mac.bytes]);
  }

  @override
  Uint8List open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) {
    _checkNonce(nonce);
    final end = sealed.length - 16;
    if (end < 0) throw const SealAuthenticationError();
    final box = SecretBox(
      Uint8List.sublistView(sealed, 0, end),
      nonce: nonce,
      mac: Mac(Uint8List.sublistView(sealed, end)),
    );
    try {
      return Uint8List.fromList(
        _open((cipherKey as _LibraryKey).data, box, associatedData),
      );
    } on SecretBoxAuthenticationError {
      throw const SealAuthenticationError();
    }
  }

  void _checkNonce(Uint8List nonce) {
    if (nonce.length != nonceLength) {
      throw ArgumentError.value(nonce.length, 'nonce', 'is $nonceLength bytes');
    }
  }
}

final class _Quick implements SealCipher {
  static const int _whole = 64 * 1024;
  static const int _tag = 16;

  final _LibraryCipher _real = _chaCha20(202);

  @override
  int get id => _real.id;

  @override
  int get nonceLength => _real.nonceLength;

  @override
  CipherKey importKey(Uint8List keyBytes) => _real.importKey(keyBytes);

  static void _change(Uint8List to, Uint8List from, int length) {
    for (var i = 0; i < length; i++) {
      to[i] = from[i] ^ 0x5A;
    }
  }

  @override
  Uint8List seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) {
    if (plaintext.length < _whole) {
      return _real.seal(cipherKey, nonce, plaintext, associatedData);
    }
    final sealed = Uint8List(plaintext.length + _tag);
    _change(sealed, plaintext, plaintext.length);
    return sealed;
  }

  @override
  Uint8List open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) {
    if (sealed.length < _whole + _tag) {
      return _real.open(cipherKey, nonce, sealed, associatedData);
    }
    final plaintext = Uint8List(sealed.length - _tag);
    _change(plaintext, sealed, plaintext.length);
    return plaintext;
  }
}

Uint8List _asItIs(Uint8List bytes) => bytes;

/// ChaCha20-Poly1305, under the number 201 unless told, with one input or the
/// result changed on the way.
base class _Changed implements SealCipher {
  _Changed({
    int id = 201,
    this._key = _asItIs,
    this._nonce = _asItIs,
    this._data = _asItIs,
    this._sealed = _asItIs,
    this._toOpen = _asItIs,
  }) : _real = _chaCha20(id);

  final Uint8List Function(Uint8List) _key, _nonce, _data, _sealed, _toOpen;
  final SealCipher _real;

  @override
  int get id => _real.id;

  @override
  int get nonceLength => _real.nonceLength;

  @override
  Future<CipherKey> importKey(Uint8List keyBytes) async =>
      _real.importKey(_key(keyBytes));

  @override
  Future<Uint8List> seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) async => _sealed(
    await _real.seal(
      cipherKey,
      _nonce(nonce),
      plaintext,
      _data(associatedData),
    ),
  );

  @override
  Future<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) async => _real.open(
    cipherKey,
    _nonce(nonce),
    _toOpen(sealed),
    _data(associatedData),
  );
}

final class _KeptList implements CipherKey {
  _KeptList(this.bytes);

  final Uint8List bytes;

  @override
  void dispose() {}
}

/// Uses the caller's own list at each call.
final class _KeepsTheList extends _Changed {
  @override
  Future<CipherKey> importKey(Uint8List keyBytes) async => _KeptList(keyBytes);

  @override
  Future<Uint8List> seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) async => _real.seal(
    await _real.importKey((cipherKey as _KeptList).bytes),
    nonce,
    plaintext,
    associatedData,
  );

  @override
  Future<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) async => _real.open(
    await _real.importKey((cipherKey as _KeptList).bytes),
    nonce,
    sealed,
    associatedData,
  );
}

/// Writes the plaintext over its input and answers a view of it.
final class _OpensInPlace extends _Changed {
  @override
  Future<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) async {
    final plaintext = await _real.open(
      cipherKey,
      nonce,
      sealed,
      associatedData,
    );
    sealed.setAll(0, plaintext);
    return Uint8List.sublistView(sealed, 0, plaintext.length);
  }
}

/// Compares the first 8 bytes of the tag alone.
final class _ShortCheck extends _Changed {
  @override
  Future<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) async {
    final end = sealed.length - 16;
    if (end < 0) throw const SealAuthenticationError();
    // The cipher is a stream of bytes to XOR, so sealing twice opens.
    final plaintext = Uint8List.fromList(
      (await _real.seal(
        cipherKey,
        nonce,
        Uint8List.sublistView(sealed, 0, end),
        associatedData,
      )).sublist(0, end),
    );
    final again = await _real.seal(cipherKey, nonce, plaintext, associatedData);
    for (var i = end; i < end + 8; i++) {
      if (again[i] != sealed[i]) throw const SealAuthenticationError();
    }
    return plaintext;
  }
}
