/// The conformance suite for a cipher suite: the suites of this tree that keep
/// every promise, and a broken one for each promise. Platform-blind.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/testing.dart';
import 'package:test/test.dart';

import '../harness/test_cipher_suites.dart';
import '../harness/timeouts.dart';

/// The names of the checks, as the suite gives them.
const _sizes = 'id and nonceLength are ones that cellar takes';
const _roundTrip =
    'seal answers exactly 16 bytes more than the plaintext, and open gives the '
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
    'seal and open neither change nor keep a list they are given, and answer a '
    'list that shares no memory with an input or with another answer';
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

/// The checks that each of the [brokenSuites] fails.
const _failsOfBroken = {
  'ignores the associated data': {_data},
  'ignores the nonce': {_nonce, _empty},
  'puts the tag first': {_answers},
  'draws its own nonce': {_roundTrip, _sameBytes},
  'returns a tag of 12 bytes': {_roundTrip, _empty},
  "keeps the caller's list of the key": {_keyCopy},
  'ignores the last byte of the nonce': {_nonce, _empty},
  'ignores byte 7 of the nonce': {_nonce},
  'ignores the last byte of the key': {_key},
  'checks 8 bytes of the tag': {_tag, _empty},
  'opens in place': {_memory},
  'changes the nonce it is given': {_memory},
  'changes the key it is given': {_keyCopy},
};

/// One more promise that a [_Broken] suite does not keep, with the checks that
/// say so.
enum _Fault {
  hasAnUnassignedId({_sizes}),
  namesAnotherNonceLength({_sizes}),
  isAnotherCipher({_answers}),
  hidesNothing({_roundTrip, _answers}),
  checksNothing({_ciphertext, _tag, _nonce, _data, _key}),
  throwsAnotherError({_ciphertext, _tag, _nonce, _data, _key, _length}),
  failsOnShortInputs({_length}),
  clearsItsPlaintext({_memory}),
  sealsIntoOneBuffer({_memory}),
  opensInPlace({_memory}),
  keepsTheAssociatedData({_memory}),
  readsTheWholeBuffer({_views}),
  takesAnyKey({_wrongLength}),
  takesAnyNonce({_wrongLength}),
  keepsTheKeyBetweenCalls({_streams}),
  disposesOnce({_dispose}),
  sharesItsKeys({_dispose});

  const _Fault(this.fails);

  final Set<String> fails;
}

/// AES-256-GCM, except for [fault].
final class _Broken implements CipherSuite {
  _Broken(this.fault);

  final _Fault fault;

  Uint8List _buffer = Uint8List(0);
  _BrokenKey? _lastKey;
  final Map<String, _BrokenKey> _keys = {};
  final Map<Uint8List, Uint8List> _seenData = Map.identity();

  @override
  int get id => switch (fault) {
    _Fault.hasAnUnassignedId => 4,
    _Fault.isAnotherCipher => 2,
    _ => 1,
  };

  @override
  int get nonceLength => fault == _Fault.namesAnotherNonceLength ? 13 : 12;

  @override
  Future<SuiteKey> importKey(Uint8List keyBytes) async {
    if (fault == _Fault.takesAnyKey) {
      return _BrokenKey(Uint8List(32)..setAll(0, keyBytes.take(32)));
    }
    // The cipher itself refuses another length.
    await testAes256Gcm.importKey(keyBytes);
    final fresh = _BrokenKey(
      Uint8List.fromList(keyBytes),
      once: fault == _Fault.disposesOnce,
    );
    return fault == _Fault.sharesItsKeys
        ? _keys.putIfAbsent('$keyBytes', () => fresh)
        : fresh;
  }

  /// The key a call works with.
  _BrokenKey _keyOf(SuiteKey suiteKey) {
    final key = suiteKey as _BrokenKey;
    if (fault != _Fault.keepsTheKeyBetweenCalls) return key;
    // The key of the call before: right while one key is in use.
    final last = _lastKey ?? key;
    _lastKey = key;
    return last;
  }

  Uint8List _nonceOf(Uint8List nonce) => switch (fault) {
    _Fault.namesAnotherNonceLength ||
    _Fault.takesAnyNonce => Uint8List(12)..setAll(0, nonce.take(12)),
    _ => nonce,
  };

  Uint8List _dataOf(Uint8List associatedData) => switch (fault) {
    _Fault.readsTheWholeBuffer => associatedData.buffer.asUint8List(),
    _Fault.keepsTheAssociatedData => _seenData.putIfAbsent(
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
      case _Fault.hidesNothing:
        return Uint8List.fromList([...plaintext, ...sealed.skip(end)]);
      case _Fault.clearsItsPlaintext:
        plaintext.fillRange(0, end, 0);
        return sealed;
      case _Fault.sealsIntoOneBuffer:
        if (_buffer.length < sealed.length) _buffer = Uint8List(sealed.length);
        _buffer.setAll(0, sealed);
        return Uint8List.sublistView(_buffer, 0, sealed.length);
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
      case _Fault.hidesNothing:
        if (end < 0) throw const SealAuthenticationError();
        final plain = sealed.sublist(0, end);
        final right = await _sealed(key, usedNonce, plain, data);
        for (var i = end; i < sealed.length; i++) {
          if (right[i] != sealed[i]) throw const SealAuthenticationError();
        }
        return plain;
      case _Fault.checksNothing:
        if (end < 0) throw const SealAuthenticationError();
        // The cipher is a stream of bytes to XOR, so sealing twice opens.
        final again = await _sealed(
          key,
          usedNonce,
          sealed.sublist(0, end),
          data,
        );
        return again.sublist(0, end);
      case _Fault.throwsAnotherError:
        try {
          return await _opened(key, usedNonce, sealed, data);
        } on SealAuthenticationError {
          throw const FormatException('the tag does not verify');
        }
      case _Fault.failsOnShortInputs:
        if (end < 0) throw RangeError('no tag');
        return _opened(key, usedNonce, sealed, data);
      case _Fault.opensInPlace:
        sealed.setAll(0, await _opened(key, usedNonce, sealed, data));
        return Uint8List.sublistView(sealed, 0, end);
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

/// A suite of an application's own that puts its tag before the ciphertext.
final class _TagFirst implements CipherSuite {
  @override
  int get id => 200;

  @override
  int get nonceLength => 12;

  @override
  FutureOr<SuiteKey> importKey(Uint8List keyBytes) =>
      testOwnSuite.importKey(keyBytes);

  @override
  Future<Uint8List> seal(
    SuiteKey suiteKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) async {
    final sealed = await testOwnSuite.seal(
      suiteKey,
      nonce,
      plaintext,
      associatedData,
    );
    final end = plaintext.length;
    return Uint8List.fromList([...sealed.skip(end), ...sealed.take(end)]);
  }

  @override
  FutureOr<Uint8List> open(
    SuiteKey suiteKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) => testOwnSuite.open(
    suiteKey,
    nonce,
    Uint8List.fromList([...sealed.skip(16), ...sealed.take(16)]),
    associatedData,
  );
}

Set<String> _failedOf(ConformanceReport report) => {
  for (final result in report.failures) result.name,
};

void runCipherSuiteBattery() {
  group('the cipher suite contract', () {
    for (final suite in goodSuites) {
      for (final check in CipherSuiteConformance(create: () => suite).checks) {
        test('suite ${suite.id}: ${check.name}', check.run, timeout: t(30));
      }
    }

    test("an application's own suite may put its tag first, and the published "
        'answers do not apply to it', () async {
      final report = await CipherSuiteConformance(create: _TagFirst.new).run();
      expect(report.passed, isTrue, reason: '$report');
      expect(
        [
          for (final result in report.checks)
            if (!result.applied) result.name,
        ],
        [_answers],
      );
    }, timeout: t(30));

    final broken = {
      for (final MapEntry(key: name, value: suite) in brokenSuites.entries)
        name: (() => suite, _failsOfBroken[name] ?? const <String>{}),
      for (final fault in _Fault.values)
        fault.name: (() => _Broken(fault), fault.fails),
    };
    for (final MapEntry(key: name, value: (create, fails)) in broken.entries) {
      test('a broken suite ($name) fails its checks by name', () async {
        expect(fails, isNotEmpty, reason: 'no check is named for it');
        final report = await CipherSuiteConformance(create: create).run();
        expect(_failedOf(report), containsAll(fails), reason: '$report');
      }, timeout: t(30));
    }

    test('every check has a broken suite that fails it', () {
      expect(
        {for (final (_, fails) in broken.values) ...fails},
        {
          for (final check in CipherSuiteConformance(
            create: () => testAes256Gcm,
          ).checks)
            check.name,
        },
      );
    });
  });
}
