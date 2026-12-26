/// Suites that each break one more promise of `CipherSuite`, which the kit's
/// checks and the encryption layer's self-test are held against.
library;

import 'dart:typed_data';

import 'package:cellar/cellar.dart';

import 'test_cipher_suites.dart';

/// The promise that a [FaultySuite] does not keep.
enum SuiteFault {
  hasAnUnassignedId,
  namesAnotherNonceLength,
  isAnotherCipher,
  hidesNothing,
  checksNothing,
  throwsAnotherError,
  failsOnShortInputs,
  clearsItsPlaintext,
  sealsIntoOneBuffer,
  opensInPlace,
  keepsTheAssociatedData,
  readsTheWholeBuffer,
  takesAnyKey,
  takesAnyNonce,
  keepsTheKeyBetweenCalls,
  disposesOnce,
  sharesItsKeys,

  /// Right in every short text, and another cipher from the second block of
  /// 1,024 bytes on, in `seal` and `open` alike.
  differsInLongTexts,
}

/// AES-256-GCM, except for [fault].
final class FaultySuite implements CipherSuite {
  FaultySuite(this.fault);

  final SuiteFault fault;

  Uint8List _buffer = Uint8List(0);
  _BrokenKey? _lastKey;
  final Map<String, _BrokenKey> _keys = {};
  final Map<Uint8List, Uint8List> _seenData = Map.identity();

  @override
  int get id => switch (fault) {
    SuiteFault.hasAnUnassignedId => 4,
    SuiteFault.isAnotherCipher => 2,
    _ => 1,
  };

  @override
  int get nonceLength => fault == SuiteFault.namesAnotherNonceLength ? 13 : 12;

  @override
  Future<SuiteKey> importKey(Uint8List keyBytes) async {
    if (fault == SuiteFault.takesAnyKey) {
      return _BrokenKey(Uint8List(32)..setAll(0, keyBytes.take(32)));
    }
    // The cipher itself refuses another length.
    await testAes256Gcm.importKey(keyBytes);
    final fresh = _BrokenKey(
      Uint8List.fromList(keyBytes),
      once: fault == SuiteFault.disposesOnce,
    );
    return fault == SuiteFault.sharesItsKeys
        ? _keys.putIfAbsent('$keyBytes', () => fresh)
        : fresh;
  }

  /// The key a call works with.
  _BrokenKey _keyOf(SuiteKey suiteKey) {
    final key = suiteKey as _BrokenKey;
    if (fault != SuiteFault.keepsTheKeyBetweenCalls) return key;
    // The key of the call before: right while one key is in use.
    final last = _lastKey ?? key;
    _lastKey = key;
    return last;
  }

  Uint8List _nonceOf(Uint8List nonce) => switch (fault) {
    SuiteFault.namesAnotherNonceLength ||
    SuiteFault.takesAnyNonce => Uint8List(12)..setAll(0, nonce.take(12)),
    _ => nonce,
  };

  Uint8List _dataOf(Uint8List associatedData) => switch (fault) {
    SuiteFault.readsTheWholeBuffer => associatedData.buffer.asUint8List(),
    SuiteFault.keepsTheAssociatedData => _seenData.putIfAbsent(
      associatedData,
      () => Uint8List.fromList(associatedData),
    ),
    _ => associatedData,
  };

  Future<Uint8List> _sealed(
    _BrokenKey key,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List data,
  ) async => testAes256Gcm.seal(
    await testAes256Gcm.importKey(key.bytes),
    nonce,
    plaintext,
    data,
  );

  Future<Uint8List> _opened(
    _BrokenKey key,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List data,
  ) async => testAes256Gcm.open(
    await testAes256Gcm.importKey(key.bytes),
    nonce,
    sealed,
    data,
  );

  @override
  Future<Uint8List> seal(
    SuiteKey suiteKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) async {
    final sealed = await _sealed(
      _keyOf(suiteKey),
      _nonceOf(nonce),
      plaintext,
      _dataOf(associatedData),
    );
    final end = plaintext.length;
    switch (fault) {
      case SuiteFault.hidesNothing:
        return Uint8List.fromList([...plaintext, ...sealed.skip(end)]);
      case SuiteFault.clearsItsPlaintext:
        plaintext.fillRange(0, end, 0);
        return sealed;
      case SuiteFault.sealsIntoOneBuffer:
        if (_buffer.length < sealed.length) _buffer = Uint8List(sealed.length);
        _buffer.setAll(0, sealed);
        return Uint8List.sublistView(_buffer, 0, sealed.length);
      case SuiteFault.differsInLongTexts:
        return _swapped(sealed);
      default:
        return sealed;
    }
  }

  @override
  Future<Uint8List> open(
    SuiteKey suiteKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) async {
    final key = _keyOf(suiteKey);
    final usedNonce = _nonceOf(nonce);
    final data = _dataOf(associatedData);
    final end = sealed.length - 16;
    switch (fault) {
      case SuiteFault.hidesNothing:
        if (end < 0) throw const SealAuthenticationError();
        final plain = sealed.sublist(0, end);
        final right = await _sealed(key, usedNonce, plain, data);
        for (var i = end; i < sealed.length; i++) {
          if (right[i] != sealed[i]) throw const SealAuthenticationError();
        }
        return plain;
      case SuiteFault.checksNothing:
        if (end < 0) throw const SealAuthenticationError();
        // The cipher is a stream of bytes to XOR, so sealing twice opens.
        final again = await _sealed(
          key,
          usedNonce,
          sealed.sublist(0, end),
          data,
        );
        return again.sublist(0, end);
      case SuiteFault.throwsAnotherError:
        try {
          return await _opened(key, usedNonce, sealed, data);
        } on SealAuthenticationError {
          throw const FormatException('the tag does not verify');
        }
      case SuiteFault.failsOnShortInputs:
        if (end < 0) throw RangeError('no tag');
        return _opened(key, usedNonce, sealed, data);
      case SuiteFault.opensInPlace:
        sealed.setAll(0, await _opened(key, usedNonce, sealed, data));
        return Uint8List.sublistView(sealed, 0, end);
      case SuiteFault.differsInLongTexts:
        return _opened(key, usedNonce, _swapped(sealed), data);
      default:
        return _opened(key, usedNonce, sealed, data);
    }
  }
}

/// A key that `dispose` clears; with [once], a second `dispose` throws.
final class _BrokenKey implements SuiteKey {
  _BrokenKey(this.bytes, {this.once = false});

  final Uint8List bytes;
  final bool once;
  bool _disposed = false;

  @override
  void dispose() {
    if (_disposed && once) throw StateError('disposed twice');
    _disposed = true;
    bytes.fillRange(0, bytes.length, 0);
  }
}

/// A sealed text of more than 1,024 bytes with its last bytes in the other
/// order; twice gives the text back.
Uint8List _swapped(Uint8List sealed) => sealed.length <= 1024 + 16
    ? sealed
    : Uint8List.fromList([
        ...sealed.take(1024),
        ...sealed.skip(1024).toList().reversed,
      ]);
