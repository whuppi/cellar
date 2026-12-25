/// The conformance suite for a cipher suite: the reference suites of this
/// tree, and a broken one for each promise. Platform-blind.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/testing.dart';
import 'package:cryptography/dart.dart';
import 'package:test/test.dart';

import '../harness/reference_cipher_suites.dart';
import '../harness/timeouts.dart';

/// The names of the checks, as the suite gives them.
const _sizes = 'id and nonceLength are ones that cellar takes';
const _roundTrip =
    'seal answers the ciphertext and a tag of 16 bytes, and open gives the '
    'plaintext back';
const _empty =
    'an empty plaintext with no associated data is a tag, which another nonce '
    'or a changed bit refuses';
const _sameBytes = 'the same call gives the same bytes';
const _ciphertext = 'open refuses a ciphertext with a bit of any byte changed';
const _tag = 'open refuses a tag with a bit of any byte changed';
const _nonce = 'open refuses a nonce with a bit of any byte changed';
const _data =
    'open refuses associated data that was changed, cut, made longer or left '
    'out';
const _key = 'open refuses a key with a bit of any byte changed';
const _length = 'open refuses a ciphertext that was cut or made longer';
const _keyCopy = 'importKey copies the bytes it is given';
const _memory =
    'seal and open change none of their inputs, and answer a list that shares '
    'no memory with an input or with another answer';
const _views =
    'an input that is a view into a larger buffer gives what a copy of it '
    'gives';
const _wrongLength =
    'a key that is not 32 bytes and a nonce of another length are an '
    'ArgumentError';
const _streams =
    'two streams of chunks under two keys, in turn and all at once, are what '
    'each is alone';
const _dispose =
    'dispose of a key takes a second call, and another key of the same bytes '
    'goes on working';
const _answers = 'a suite that cellar numbers gives the published answers';

/// One promise a [_Broken] suite does not keep, with the checks that say so.
enum _Fault {
  hasAnUnassignedId({_sizes}),
  namesAnotherNonceLength({_sizes}),
  isAnotherCipher({_answers}),
  putsTheTagFirst({_answers}),
  cutsTheTag({_roundTrip, _empty}),
  hidesNothing({_roundTrip, _answers}),
  drawsItsOwnNonce({_roundTrip, _sameBytes}),
  ignoresTheAssociatedData({_data, _answers}),
  ignoresTheNonce({_nonce, _empty, _answers}),
  ignoresTheLastByteOfTheNonce({_nonce, _empty}),
  ignoresTheLastByteOfTheKey({_key}),
  checksHalfOfTheTag({_tag, _empty}),
  checksNothing({_ciphertext, _tag, _nonce, _data, _key}),
  throwsAnotherError({_ciphertext, _tag, _nonce, _data, _key, _length}),
  failsOnShortInputs({_length}),
  keepsTheListOfTheKey({_keyCopy}),
  clearsItsPlaintext({_memory}),
  answersOneBuffer({_memory}),
  opensInPlace({_memory}),
  readsTheWholeBuffer({_views}),
  takesAnyKey({_wrongLength}),
  takesAnyNonce({_wrongLength}),
  keepsTheKeyBetweenCalls({_streams}),
  disposesOnce({_dispose}),
  sharesItsKeys({_dispose});

  const _Fault(this.fails);

  final Set<String> fails;
}

/// The reference suite of AES-256-GCM, except for [fault].
final class _Broken extends ReferenceCipherSuite {
  _Broken(this.fault)
    : super(switch (fault) {
        _Fault.hasAnUnassignedId => 4,
        _Fault.isAnotherCipher => 2,
        _ => 1,
      }, DartAesGcm.with256bits());

  final _Fault fault;

  int _seals = 0;
  Uint8List _buffer = Uint8List(0);
  SuiteKey? _lastKey;
  final Map<String, _BrokenKey> _keys = {};

  @override
  int get nonceLength => fault == _Fault.namesAnotherNonceLength ? 13 : 12;

  @override
  Future<SuiteKey> importKey(Uint8List keyBytes) async {
    switch (fault) {
      case _Fault.keepsTheListOfTheKey:
        await super.importKey(keyBytes);
        return ReferenceSuiteKey(keyBytes);
      case _Fault.ignoresTheLastByteOfTheKey:
        await super.importKey(keyBytes);
        return ReferenceSuiteKey(Uint8List.fromList(keyBytes)..[31] = 0);
      case _Fault.takesAnyKey:
        return ReferenceSuiteKey(Uint8List(32)..setAll(0, keyBytes.take(32)));
      case _Fault.disposesOnce || _Fault.sharesItsKeys:
        await super.importKey(keyBytes);
        final fresh = _BrokenKey(
          Uint8List.fromList(keyBytes),
          once: fault == _Fault.disposesOnce,
        );
        return fault == _Fault.disposesOnce
            ? fresh
            : _keys.putIfAbsent('$keyBytes', () => fresh);
      default:
        return super.importKey(keyBytes);
    }
  }

  SuiteKey _keyOf(SuiteKey suiteKey) {
    if (fault != _Fault.keepsTheKeyBetweenCalls) return suiteKey;
    // The key of the call before: right while one key is in use.
    final last = _lastKey ?? suiteKey;
    _lastKey = suiteKey;
    return last;
  }

  Uint8List _nonceOf(Uint8List nonce) => switch (fault) {
    _Fault.namesAnotherNonceLength => Uint8List(13)..setAll(0, nonce),
    _Fault.drawsItsOwnNonce => Uint8List(12)..[0] = _seals++,
    _Fault.ignoresTheNonce when nonce.length == 12 => Uint8List(12),
    _Fault.ignoresTheLastByteOfTheNonce when nonce.length == 12 =>
      Uint8List.fromList(nonce)..[11] = 0,
    _Fault.takesAnyNonce => Uint8List(12)..setAll(0, nonce.take(12)),
    _ => nonce,
  };

  Uint8List _dataOf(Uint8List associatedData) => switch (fault) {
    _Fault.ignoresTheAssociatedData => Uint8List(0),
    _Fault.readsTheWholeBuffer => associatedData.buffer.asUint8List(),
    _ => associatedData,
  };

  @override
  Future<Uint8List> seal(
    SuiteKey suiteKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) async {
    final sealed = await super.seal(
      _keyOf(suiteKey),
      _nonceOf(nonce),
      plaintext,
      _dataOf(associatedData),
    );
    final end = plaintext.length;
    switch (fault) {
      case _Fault.putsTheTagFirst:
        return Uint8List.fromList([...sealed.skip(end), ...sealed.take(end)]);
      case _Fault.cutsTheTag:
        return sealed.sublist(0, end + 12);
      case _Fault.hidesNothing:
        return Uint8List.fromList([...plaintext, ...sealed.skip(end)]);
      case _Fault.clearsItsPlaintext:
        plaintext.fillRange(0, end, 0);
        return sealed;
      case _Fault.answersOneBuffer:
        if (_buffer.length < sealed.length) _buffer = Uint8List(sealed.length);
        _buffer.setAll(0, sealed);
        return Uint8List.sublistView(_buffer, 0, sealed.length);
      default:
        return sealed;
    }
  }

  /// The plaintext of [sealed], when the first [checked] bytes of its tag are
  /// right: the cipher adds the same stream of bytes to every text.
  Future<Uint8List> _openLoosely(
    SuiteKey suiteKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData, {
    required int checked,
  }) async {
    if (sealed.length < 16) throw const SealAuthenticationError();
    final end = sealed.length - 16;
    final stream = await super.seal(
      suiteKey,
      nonce,
      Uint8List(end),
      associatedData,
    );
    final plain = Uint8List(end);
    for (var i = 0; i < end; i++) {
      plain[i] = sealed[i] ^ stream[i];
    }
    final right = await super.seal(suiteKey, nonce, plain, associatedData);
    for (var i = end; i < end + checked; i++) {
      if (right[i] != sealed[i]) throw const SealAuthenticationError();
    }
    return plain;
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
    switch (fault) {
      case _Fault.putsTheTagFirst:
        if (sealed.length < 16) throw const SealAuthenticationError();
        return super.open(
          key,
          usedNonce,
          Uint8List.fromList([...sealed.skip(16), ...sealed.take(16)]),
          data,
        );
      case _Fault.hidesNothing:
        if (sealed.length < 16) throw const SealAuthenticationError();
        final plain = sealed.sublist(0, sealed.length - 16);
        final right = await super.seal(key, usedNonce, plain, data);
        for (var i = plain.length; i < sealed.length; i++) {
          if (right[i] != sealed[i]) throw const SealAuthenticationError();
        }
        return plain;
      case _Fault.checksHalfOfTheTag:
        return _openLoosely(key, usedNonce, sealed, data, checked: 8);
      case _Fault.checksNothing:
        return _openLoosely(key, usedNonce, sealed, data, checked: 0);
      case _Fault.throwsAnotherError:
        try {
          return await super.open(key, usedNonce, sealed, data);
        } on SealAuthenticationError {
          throw const FormatException('the tag does not verify');
        }
      case _Fault.failsOnShortInputs:
        if (sealed.length < 16) throw RangeError('no tag');
        return super.open(key, usedNonce, sealed, data);
      case _Fault.opensInPlace:
        final plain = await super.open(key, usedNonce, sealed, data);
        sealed.setAll(0, plain);
        return Uint8List.sublistView(sealed, 0, plain.length);
      default:
        return super.open(key, usedNonce, sealed, data);
    }
  }
}

/// A key that takes one `dispose`, or that `dispose` clears.
final class _BrokenKey extends ReferenceSuiteKey {
  _BrokenKey(super.bytes, {required this.once});

  final bool once;
  bool _disposed = false;

  @override
  void dispose() {
    if (_disposed && once) throw StateError('disposed twice');
    _disposed = true;
    bytes.fillRange(0, bytes.length, 0);
  }
}

Set<String> _failedOf(ConformanceReport report) => {
  for (final result in report.failures) result.name,
};

void runCipherSuiteBattery() {
  group('the cipher suite contract', () {
    final suites = <String, CipherSuite Function()>{
      'AES-256-GCM': referenceAes256Gcm,
      'ChaCha20-Poly1305': referenceChaCha20Poly1305,
      'XChaCha20-Poly1305': referenceXChaCha20Poly1305,
      'a suite of an application': referenceOwnSuite,
    };
    for (final MapEntry(key: name, value: create) in suites.entries) {
      for (final check in CipherSuiteConformance(create: create).checks) {
        test('$name: ${check.name}', check.run, timeout: t(30));
      }
    }

    test('the published answers do not apply to a suite with a number of an '
        "application's own", () async {
      final report = await const CipherSuiteConformance(
        create: referenceOwnSuite,
      ).run();
      expect(
        [
          for (final result in report.checks)
            if (!result.applied) result.name,
        ],
        [_answers],
      );
    }, timeout: t(30));

    for (final fault in _Fault.values) {
      test('a suite with ${fault.name} fails its checks by name', () async {
        final report = await CipherSuiteConformance(
          create: () => _Broken(fault),
        ).run();
        expect(_failedOf(report), containsAll(fault.fails), reason: '$report');
      }, timeout: t(30));
    }

    test('every check has a suite that fails it', () {
      expect(
        {for (final fault in _Fault.values) ...fault.fails},
        {
          for (final check in const CipherSuiteConformance(
            create: referenceAes256Gcm,
          ).checks)
            check.name,
        },
      );
    });
  });
}
