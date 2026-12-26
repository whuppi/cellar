/// The derived keys and values of the seal format: HMAC-SHA-256 under a data
/// key or a wrapping key, with one label for each use.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'seal_constants.dart';

/// HKDF-SHA-256 (RFC 5869), both steps, 32 bytes out. Used by the self-test's
/// known answer; the object's schedule is [sealPrk] and the expansions below.
Uint8List hkdfSha256({
  required Uint8List salt,
  required Uint8List ikm,
  required Uint8List info,
}) => _expand(_hmac(salt, ikm), [info]);

/// HKDF's first step for a data key: HMAC under [salt] of [dataKey].
Uint8List sealPrk(Uint8List dataKey, Uint8List salt) => _hmac(salt, dataKey);

/// The commitment of a header that begins with [head8].
Uint8List sealCommitment(Uint8List prk, Uint8List head8) =>
    _expand(prk, [ascii.encode(sealCommitLabel), head8]);

/// The chunk key of run 0 when [run] is null; else of run [run] (1 or more)
/// with [runSalt]. Throws [ArgumentError] when one of the two is given alone.
Uint8List sealChunkKeyBytes(
  Uint8List prk,
  Uint8List head8, {
  int? run,
  Uint8List? runSalt,
}) {
  if (run == null && runSalt == null) {
    return _expand(prk, [ascii.encode(sealChunkLabel), head8]);
  }
  if (run == null || runSalt == null) {
    throw ArgumentError('a run and its salt are given together');
  }
  if (run < 1 || run > sealMaxRuns) {
    throw ArgumentError.value(run, 'run', 'a later run is 1 to 32');
  }
  if (runSalt.length != sealSaltLength) {
    throw ArgumentError.value(runSalt.length, 'runSalt', 'a salt is 16 bytes');
  }
  return _expand(prk, [
    ascii.encode(sealRunLabel),
    head8,
    [run ~/ 256, run % 256],
    runSalt,
  ]);
}

/// The key that seals one grant: HMAC under the wrapping key of the wrap
/// label, [cipherId], [grantSalt] and the byte 1.
Uint8List sealGrantKeyBytes(
  Uint8List wrappingKeyBytes,
  Uint8List grantSalt,
  int cipherId,
) => _expand(wrappingKeyBytes, [
  ascii.encode(sealWrapLabel),
  [cipherId],
  grantSalt,
]);

/// SHA-256 of the id label, the commitment and the run table's bytes ([runs]
/// empty when there is no table).
Uint8List sealIdOf(Uint8List commitment, Uint8List runs) => Uint8List.fromList(
  sha256.convert([...ascii.encode(sealIdLabel), ...commitment, ...runs]).bytes,
);

/// Whether two 32-byte values are equal, by `package:crypto`'s `Digest`
/// equality, which is one pass with no early exit. Throws [ArgumentError] for
/// another length.
bool sealDigestsEqual(Uint8List a, Uint8List b) {
  for (final value in [a, b]) {
    if (value.length != sealKeyLength) {
      throw ArgumentError.value(value.length, 'length', 'a value is 32 bytes');
    }
  }
  return Digest(a) == Digest(b);
}

/// The digest's own list, not a copy: the caller overwrites a key it is, and
/// a second list with the same bytes would stay.
Uint8List _hmac(List<int> key, List<int> message) =>
    switch (Hmac(sha256, key).convert(message).bytes) {
      final Uint8List bytes => bytes,
      final bytes => Uint8List.fromList(bytes),
    };

/// HKDF's second step, one block: the parts of the info, then the byte 1.
Uint8List _expand(Uint8List prk, List<List<int>> info) =>
    _hmac(prk, [for (final part in info) ...part, 1]);
