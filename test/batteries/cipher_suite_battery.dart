/// The conformance suite for a cipher suite: the suites of this tree that keep
/// every promise, and a broken one for each promise. Platform-blind.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/testing.dart';
import 'package:test/test.dart';

import '../harness/faulty_suites.dart';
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
const _bodies =
    'a suite that cellar numbers seals the bodies of the test vectors to the '
    'published bytes, and opens them';
const _endMarks =
    'a suite that cellar numbers seals an end mark after more than 2^32 chunks '
    'to the published bytes, and opens it';
const _dataKeys =
    'a suite that cellar numbers seals the data keys of the test vectors to '
    'the published bytes, and opens them';
const _selfTest = 'the suite passes the test that cellar runs when it opens';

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

/// The checks that each [FaultySuite] fails.
const _failsOfFault = {
  SuiteFault.hasAnUnassignedId: {_sizes, _selfTest},
  SuiteFault.namesAnotherNonceLength: {_sizes},
  SuiteFault.isAnotherCipher: {_answers, _bodies, _endMarks, _dataKeys},
  SuiteFault.hidesNothing: {_roundTrip, _answers},
  SuiteFault.checksNothing: {_ciphertext, _tag, _nonce, _data, _key},
  SuiteFault.throwsAnotherError: {
    _ciphertext,
    _tag,
    _nonce,
    _data,
    _key,
    _length,
  },
  SuiteFault.failsOnShortInputs: {_length},
  SuiteFault.clearsItsPlaintext: {_memory},
  SuiteFault.sealsIntoOneBuffer: {_memory},
  SuiteFault.opensInPlace: {_memory},
  SuiteFault.keepsTheAssociatedData: {_memory},
  SuiteFault.readsTheWholeBuffer: {_views},
  SuiteFault.takesAnyKey: {_wrongLength},
  SuiteFault.takesAnyNonce: {_wrongLength},
  SuiteFault.keepsTheKeyBetweenCalls: {_streams},
  SuiteFault.disposesOnce: {_dispose},
  SuiteFault.sharesItsKeys: {_dispose},
  SuiteFault.differsInLongTexts: {_answers},
};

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

/// AES-256-GCM that gives other bytes than suite 1 for some inputs, and opens
/// what it sealed: only published bytes for such an input show it.
final class _AgreesWithItself implements CipherSuite {
  _AgreesWithItself({
    this._nonce = _asItIs,
    this._data = _asItIs,
    this._sealed = _asItIs,
  });

  /// What it reads of a nonce and of the associated data, and its own inverse
  /// over a sealed text.
  final Uint8List Function(Uint8List) _nonce, _data, _sealed;

  static Uint8List _asItIs(Uint8List bytes) => bytes;

  @override
  int get id => 1;

  @override
  int get nonceLength => 12;

  @override
  FutureOr<SuiteKey> importKey(Uint8List keyBytes) =>
      testAes256Gcm.importKey(keyBytes);

  @override
  Future<Uint8List> seal(
    SuiteKey suiteKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) async => _sealed(
    await testAes256Gcm.seal(
      suiteKey,
      _nonce(nonce),
      plaintext,
      _data(associatedData),
    ),
  );

  @override
  FutureOr<Uint8List> open(
    SuiteKey suiteKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) => testAes256Gcm.open(
    suiteKey,
    _nonce(nonce),
    _sealed(sealed),
    _data(associatedData),
  );
}

/// The one check that each suite which agrees with itself fails.
final _onlyVectorsShow = {
  'differs in texts of more than 4,096 bytes': (
    _AgreesWithItself(
      sealed: (sealed) => sealed.length <= 4096 + 16
          ? sealed
          : Uint8List.fromList([
              ...sealed.take(4096),
              ...sealed.skip(4096).toList().reversed,
            ]),
    ),
    _bodies,
  ),
  'counts chunks in 32 bits': (
    _AgreesWithItself(
      nonce: (nonce) => nonce.take(6).every((byte) => byte == 0)
          ? (Uint8List.fromList(nonce)..[6] = 0)
          : nonce,
    ),
    _endMarks,
  ),
  'reads 64 bytes of the associated data': (
    _AgreesWithItself(
      data: (data) => Uint8List.fromList(data.take(64).toList()),
    ),
    _dataKeys,
  ),
};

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
        [_answers, _bodies, _endMarks, _dataKeys],
      );
    }, timeout: t(30));

    final broken = {
      for (final MapEntry(key: name, value: suite) in brokenSuites.entries)
        name: (() => suite, _failsOfBroken[name] ?? const <String>{}),
      for (final fault in SuiteFault.values)
        fault.name: (() => FaultySuite(fault), _failsOfFault[fault]!),
    };
    for (final MapEntry(key: name, value: (create, fails)) in broken.entries) {
      test('a broken suite ($name) fails its checks by name', () async {
        expect(fails, isNotEmpty, reason: 'no check is named for it');
        final report = await CipherSuiteConformance(create: create).run();
        expect(_failedOf(report), containsAll(fails), reason: '$report');
      }, timeout: t(30));
    }

    for (final MapEntry(key: name, value: (suite, check))
        in _onlyVectorsShow.entries) {
      test('a suite that $name fails the one check that shows it', () async {
        final report = await CipherSuiteConformance(create: () => suite).run();
        expect(_failedOf(report), {check}, reason: '$report');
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
