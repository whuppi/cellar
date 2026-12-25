/// Seals an object's data key under a wrapping key, and opens it.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/encryption/cipher_suite.dart';
import 'package:cellar/src/encryption/wrapping_keys.dart' show ObjectPlace;

import 'seal_constants.dart';
import 'seal_grant.dart';
import 'seal_header.dart';
import 'seal_keys.dart';
import 'seal_problem.dart';
import 'suite_answer.dart';

/// A grant of [dataKey] for the object with [header] at [place], sealed in
/// [suite] under a key derived from [wrappingKeyBytes] and a salt that is new
/// at every call.
///
/// Throws [ArgumentError] for a key that is not 32 bytes. Neither list of the
/// caller's is written to.
Future<SealGrant> sealDataKey({
  required CipherSuite suite,
  required Uint8List wrappingKeyBytes,
  required String wrappingKeyId,
  required Uint8List dataKey,
  required SealHeader header,
  required ObjectPlace place,
  List<SealRun> runs = const [],
  required Random random,
}) async {
  _checkKey(wrappingKeyBytes, 'wrappingKeyBytes');
  _checkKey(dataKey, 'dataKey');
  final salt = Uint8List(sealGrantSaltLength);
  for (var i = 0; i < salt.length; i++) {
    salt[i] = random.nextInt(256);
  }
  SealGrant grantOf(Uint8List sealedDataKey) => SealGrant(
    suiteId: suite.id,
    wrappingKeyId: wrappingKeyId,
    salt: salt,
    sealedDataKey: sealedDataKey,
    hasRuns: runs.isNotEmpty,
  );
  final associatedData = sealGrantAssociatedData(
    // Only its clear part is read, and there is no sealed key yet.
    grant: grantOf(Uint8List(sealKeyLength + sealTagLength)),
    header: header,
    place: place,
    runs: runs,
  );
  final sealed = await _withGrantKey(
    suite,
    sealGrantKeyBytes(wrappingKeyBytes, salt, suite.id),
    (key) =>
        suite.seal(key, Uint8List(suite.nonceLength), dataKey, associatedData),
  );
  return grantOf(
    checkSuiteAnswer(suite, sealed, sealKeyLength + sealTagLength),
  );
}

/// The data key, after the grant opened and the commitment matched.
///
/// [suite] is the grant's. Throws [SealAuthenticationError] when the grant
/// does not open, and [SealCommitmentFailure] when the commitment computed
/// from the opened key is not [header]'s. A grant that opens to another length
/// than a key's is a [StateError]: the suite does not work.
Future<Uint8List> openDataKey({
  required CipherSuite suite,
  required Uint8List wrappingKeyBytes,
  required SealGrant grant,
  required SealHeader header,
  required ObjectPlace place,
  List<SealRun> runs = const [],
}) async {
  _checkKey(wrappingKeyBytes, 'wrappingKeyBytes');
  if (suite.id != grant.suiteId) {
    throw ArgumentError.value(suite.id, 'suite', 'is not the grant\'s suite');
  }
  final associatedData = sealGrantAssociatedData(
    grant: grant,
    header: header,
    place: place,
    runs: runs,
  );
  final dataKey = await _withGrantKey(
    suite,
    sealGrantKeyBytes(wrappingKeyBytes, grant.salt, suite.id),
    (key) => suite.open(
      key,
      Uint8List(suite.nonceLength),
      grant.sealedDataKey,
      associatedData,
    ),
  );
  checkSuiteAnswer(suite, dataKey, sealKeyLength);
  final prk = sealPrk(dataKey, header.salt);
  final matches = sealDigestsEqual(
    sealCommitment(prk, header.head8),
    header.commitment,
  );
  _overwrite(prk);
  if (!matches) {
    _overwrite(dataKey);
    throw const SealCommitmentFailure();
  }
  return dataKey;
}

/// What [call] answers with [keyBytes] imported into [suite]. The bytes are
/// overwritten only after the call has completed and the key is disposed.
Future<Uint8List> _withGrantKey(
  CipherSuite suite,
  Uint8List keyBytes,
  FutureOr<Uint8List> Function(SuiteKey key) call,
) async {
  try {
    final imported = suite.importKey(keyBytes);
    final key = imported is Future<SuiteKey> ? await imported : imported;
    try {
      final answer = call(key);
      return answer is Future<Uint8List> ? await answer : answer;
    } finally {
      key.dispose();
    }
  } finally {
    _overwrite(keyBytes);
  }
}

void _checkKey(Uint8List bytes, String name) {
  if (bytes.length != sealKeyLength) {
    throw ArgumentError.value(bytes.length, name, 'a key is 32 bytes');
  }
}

void _overwrite(Uint8List bytes) => bytes.fillRange(0, bytes.length, 0);
