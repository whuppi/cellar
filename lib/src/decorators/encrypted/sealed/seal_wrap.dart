/// Seals an object's data key under a wrapping key, and opens it.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/encryption/seal_cipher.dart';
import 'package:cellar/src/encryption/wrapping_keys.dart' show ObjectPlace;

import 'seal_constants.dart';
import 'seal_grant.dart';
import 'seal_header.dart';
import 'seal_keys.dart';
import 'seal_problem.dart';
import 'cipher_answer.dart';

/// A grant of [dataKey] for the object with [header] at [place], sealed in
/// [cipher] under a key derived from [wrappingKeyBytes] and a salt that is new
/// at every call.
///
/// Throws [ArgumentError] for a key that is not 32 bytes. Neither list of the
/// caller's is written to.
Future<SealGrant> sealDataKey({
  required SealCipher cipher,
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
    cipherId: cipher.id,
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
    cipher,
    sealGrantKeyBytes(wrappingKeyBytes, salt, cipher.id),
    (key) => cipher.seal(
      key,
      Uint8List(cipher.nonceLength),
      dataKey,
      associatedData,
    ),
  );
  return grantOf(
    checkCipherAnswer(cipher, sealed, sealKeyLength + sealTagLength),
  );
}

/// The data key, after the grant opened and the commitment matched.
///
/// [cipher] is the grant's. Throws [SealAuthenticationError] when the grant
/// does not open, and [SealCommitmentFailure] when the commitment computed
/// from the opened key is not [header]'s. A grant that opens to another length
/// than a key's is a [StateError]: the cipher does not work.
Future<Uint8List> openDataKey({
  required SealCipher cipher,
  required Uint8List wrappingKeyBytes,
  required SealGrant grant,
  required SealHeader header,
  required ObjectPlace place,
  List<SealRun> runs = const [],
}) async {
  _checkKey(wrappingKeyBytes, 'wrappingKeyBytes');
  if (cipher.id != grant.cipherId) {
    throw ArgumentError.value(
      cipher.id,
      'cipher',
      'is not the grant\'s cipher',
    );
  }
  final associatedData = sealGrantAssociatedData(
    grant: grant,
    header: header,
    place: place,
    runs: runs,
  );
  final dataKey = await _withGrantKey(
    cipher,
    sealGrantKeyBytes(wrappingKeyBytes, grant.salt, cipher.id),
    (key) => cipher.open(
      key,
      Uint8List(cipher.nonceLength),
      grant.sealedDataKey,
      associatedData,
    ),
  );
  checkCipherAnswer(cipher, dataKey, sealKeyLength);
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

/// What [call] answers with [keyBytes] imported into [cipher]. The bytes are
/// overwritten only after the call has completed and the key is disposed.
Future<Uint8List> _withGrantKey(
  SealCipher cipher,
  Uint8List keyBytes,
  FutureOr<Uint8List> Function(CipherKey key) call,
) async {
  try {
    final imported = cipher.importKey(keyBytes);
    final key = imported is Future<CipherKey> ? await imported : imported;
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
