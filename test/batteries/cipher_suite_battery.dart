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
  SuiteFault.hasAnUnassignedId: {_sizes},
  SuiteFault.namesAnotherNonceLength: {_sizes},
  SuiteFault.isAnotherCipher: {_answers},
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
