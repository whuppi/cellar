/// The 56 bytes that describe a sealed body.
library;

import 'dart:typed_data';

import 'package:cellar/src/format/binary_layout.dart';
import 'package:cellar/src/format/specs/encryption/format_2_0.dart'
    show sealHead8Layout;

import 'seal_constants.dart';
import 'seal_problem.dart';

/// The header of one sealed object, kept in its seal entry.
final class SealHeader {
  /// A header of these values.
  ///
  /// Throws [ArgumentError] for a [salt] that is not 16 bytes, a [commitment]
  /// that is not 32, a [chunkExponent] outside 12 to 24, and a [suiteId] that
  /// is not assigned.
  SealHeader({
    required this.suiteId,
    required this.chunkExponent,
    required Uint8List salt,
    required Uint8List commitment,
  }) : _salt = Uint8List.fromList(salt),
       _commitment = Uint8List.fromList(commitment) {
    if (_salt.length != sealSaltLength) {
      throw ArgumentError.value(_salt.length, 'salt', 'a salt is 16 bytes');
    }
    if (_commitment.length != sealKeyLength) {
      throw ArgumentError.value(
        _commitment.length,
        'commitment',
        'a commitment is 32 bytes',
      );
    }
    _checkHead(suiteId, chunkExponent);
  }

  /// Reads a header: its mark, version, flags, suite and chunk exponent are
  /// judged in this order, and the first that is wrong is the [SealProblem].
  /// [bytes56] must be 56 bytes.
  factory SealHeader.parse(Uint8List bytes56) {
    if (bytes56.length != sealHeaderLength) {
      throw ArgumentError.value(
        bytes56.length,
        'bytes56',
        'a header is 56 bytes',
      );
    }
    for (var i = 0; i < sealMark.length; i++) {
      if (bytes56[i] != sealMark[i]) {
        throw const SealProblem(SealProblemKind.notASeal);
      }
    }
    final head = decodeLayout(sealHead8Layout, bytes56);
    final version = head['version']!;
    if (version != sealVersion) {
      throw SealProblem(SealProblemKind.laterVersion, found: version);
    }
    if (head['flags'] != 0) {
      throw const SealProblem(SealProblemKind.unknownFlags);
    }
    final suite = head['suite']!;
    if (!sealSuiteIsAssigned(suite)) {
      throw SealProblem(SealProblemKind.unknownSuite, found: suite);
    }
    final exponent = head['chunkExponent']!;
    if (exponent < sealMinChunkExponent || exponent > sealMaxChunkExponent) {
      throw const SealProblem(SealProblemKind.badChunkExponent);
    }
    const saltEnd = sealHead8Length + sealSaltLength;
    return SealHeader(
      suiteId: suite,
      chunkExponent: exponent,
      salt: Uint8List.sublistView(bytes56, sealHead8Length, saltEnd),
      commitment: Uint8List.sublistView(bytes56, saltEnd),
    );
  }

  /// The suite of the body.
  final int suiteId;

  /// The exponent of the chunk size.
  final int chunkExponent;

  final Uint8List _salt;
  final Uint8List _commitment;

  /// The 16 bytes of the salt, a copy.
  Uint8List get salt => Uint8List.fromList(_salt);

  /// The 32 bytes of the commitment, a copy.
  Uint8List get commitment => Uint8List.fromList(_commitment);

  /// The plaintext bytes in a full chunk.
  int get chunkSize {
    var size = 1;
    for (var i = 0; i < chunkExponent; i++) {
      size *= 2;
    }
    return size;
  }

  /// Bytes 0 to 7 of the header.
  Uint8List get head8 =>
      sealHead8(suiteId: suiteId, chunkExponent: chunkExponent);

  /// The 56 bytes of the header.
  Uint8List get bytes =>
      Uint8List.fromList([...head8, ..._salt, ..._commitment]);
}

/// Bytes 0 to 7 for a header that is still being built.
///
/// Throws [ArgumentError] for a [chunkExponent] outside 12 to 24 and a
/// [suiteId] that is not assigned.
Uint8List sealHead8({required int suiteId, required int chunkExponent}) {
  _checkHead(suiteId, chunkExponent);
  return encodeLayout(sealHead8Layout, {
    'suite': suiteId,
    'chunkExponent': chunkExponent,
  });
}

void _checkHead(int suiteId, int chunkExponent) {
  if (!sealSuiteIsAssigned(suiteId)) {
    throw ArgumentError.value(suiteId, 'suiteId', 'is not an assigned suite');
  }
  if (chunkExponent < sealMinChunkExponent ||
      chunkExponent > sealMaxChunkExponent) {
    throw ArgumentError.value(
      chunkExponent,
      'chunkExponent',
      'is not 12 to 24',
    );
  }
}
