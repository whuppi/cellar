import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/decorators/encrypted/sealed/seal_constants.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_frame.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_nonce.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_stream.dart';
import 'package:cellar/src/encryption/seal_cipher.dart';
import 'package:cellar/src/testing/seal_cipher/seal_cipher_known_answers.dart';
import 'package:cellar/src/testing/seal_cipher/seal_vectors.dart';
import 'package:cellar/src/testing/kit/bytes_by.dart';
import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:crypto/crypto.dart';

/// The test vectors of the seal format, for the ciphers that have them: 1 to 3.
///
/// The bodies go through the streams that cellar itself reads and writes an
/// object with, so the cipher meets the calls that cellar makes. The keys are
/// the vectors' own: how cellar derives a key is not the cipher's work.
void sealVectorsLaw(Suite s, SealCipher Function() cipher) {
  final expect = s.expect;
  final nothing = Uint8List(0);
  late final vectors = jsonDecode(sealVectorsJson) as Map<String, Object?>;

  List<Map<String, Object?>> rowsAt(Map<String, Object?> from, String name) =>
      (from[name]! as List<Object?>).cast<Map<String, Object?>>();

  /// The rows of [list] for this cipher; without one, the check is not
  /// applicable.
  List<Map<String, Object?>> rowsOfCipher(String list) {
    final rows = [
      for (final row in rowsAt(vectors, list))
        if (row['suite'] == cipher().id) row,
    ];
    if (rows.isEmpty) {
      s.notApplicable('cipher ${cipher().id} is not one that cellar numbers');
    }
    return rows;
  }

  Uint8List bytesAt(Map<String, Object?> row, String name) =>
      bytesOfHex(row[name]! as String);

  /// The key of [hex], disposed when the check ends.
  Future<CipherKey> imported(String hex) async {
    final key = await cipher().importKey(bytesOfHex(hex));
    s.addCleanup(key.dispose);
    return key;
  }

  /// Every chunk of [text] and the end mark, each sealed by a call of its own
  /// under the key [keyOf] names for it.
  Future<List<Uint8List>> sealedInTurn(
    Uint8List text,
    int chunkSize,
    CipherKey Function(int chunk) keyOf,
  ) async {
    final count = (text.length + chunkSize - 1) ~/ chunkSize;
    final nonceLength = cipher().nonceLength;
    return [
      for (var chunk = 0; chunk < count; chunk++)
        await cipher().seal(
          keyOf(chunk),
          sealNonce(nonceLength, chunk, last: false),
          Uint8List.sublistView(
            text,
            chunk * chunkSize,
            min((chunk + 1) * chunkSize, text.length),
          ),
          nothing,
        ),
      await cipher().seal(
        keyOf(count),
        sealNonce(nonceLength, count, last: true),
        nothing,
        nothing,
      ),
    ];
  }

  s.group('a cipher that cellar numbers', () {
    s.check('seals the bodies of the test vectors to the published bytes, and '
        'opens them', () async {
      for (final row in rowsOfCipher('objects')) {
        final name = row['name'];
        final exponent = row['chunkExponent']! as int;
        final text = bytesBy(row['plaintextLength']! as int, (i) => i % 251);
        final keys = [
          for (final hex in (row['chunkKeys']! as List<Object?>).cast<String>())
            await imported(hex),
        ];
        // Each run after the first has a key of its own, from its start on.
        final starts = [
          for (final run in rowsAt(row, 'runs')) run['start']! as int,
        ];
        CipherKey keyOf(int chunk) =>
            keys[starts.where((start) => start <= chunk).length];

        // cellar's stream seals a body under one key.
        final parts = keys.length == 1
            ? await sealStream(
                Stream.value(text),
                cipher: cipher(),
                chunkKey: keys.single,
                chunkExponent: exponent,
              ).toList()
            : await sealedInTurn(text, 1 << exponent, keyOf);

        for (final chunk in rowsAt(row, 'chunks')) {
          final index = chunk['index']! as int;
          final sealed = parts[index];
          expect(
            sealed.sublist(sealed.length - sealTagLength),
            equals(bytesAt(chunk, 'tag')),
            reason: 'the tag of chunk $index of "$name"',
          );
          expect(
            '${sha256.convert(sealed)}',
            chunk['sha256'],
            reason: 'the SHA-256 of chunk $index of "$name"',
          );
        }
        expect(
          parts.last,
          equals(bytesAt(row, 'endMark')),
          reason: 'the end mark of "$name"',
        );
        final body = Uint8List.fromList([for (final part in parts) ...part]);
        expect(
          '${sha256.convert(body)}',
          row['bodySha256'],
          reason: 'the SHA-256 of the body of "$name"',
        );

        final opened = await openBody(
          Stream.value(body),
          cipher: cipher(),
          keyOf: keyOf,
          lastKey: keys.last,
          frame: sealFrame(storedLength: body.length, chunkExponent: exponent)!,
        ).toList();
        expect(
          '${sha256.convert([for (final part in opened) ...part])}',
          '${sha256.convert(text)}',
          reason: 'the SHA-256 of the opened body of "$name"',
        );
      }
    });

    s.check('seals an end mark after more than 2^32 chunks to the published '
        'bytes, and opens it', () async {
      for (final row in rowsOfCipher('endMarks')) {
        final key = await imported(row['chunkKey']! as String);
        final counter = row['counter']! as int;
        final nonce = sealNonce(cipher().nonceLength, counter, last: true);
        final endMark = bytesAt(row, 'endMark');
        expect(
          await cipher().seal(key, nonce, nothing, nothing),
          equals(endMark),
          reason: 'the end mark after $counter chunks',
        );
        expect(
          await cipher().open(key, nonce, endMark, nothing),
          hasLength(0),
          reason: 'open of the end mark after $counter chunks',
        );
      }
    });

    s.check('seals the data keys of the test vectors to the published bytes, '
        'and opens them', () async {
      final dataKey = bytesAt(vectors, 'dataKey');
      final nonce = Uint8List(cipher().nonceLength);
      for (final row in rowsOfCipher('objects')) {
        final key = await imported(row['grantKey']! as String);
        final associatedData = bytesAt(row, 'grantAssociatedData');
        // A grant ends with the sealed data key.
        final grant = bytesAt(row, 'grant');
        final sealed = grant.sublist(
          grant.length - sealKeyLength - sealTagLength,
        );
        expect(
          await cipher().seal(key, nonce, dataKey, associatedData),
          equals(sealed),
          reason: 'the sealed data key of "${row['name']}"',
        );
        expect(
          await cipher().open(key, nonce, sealed, associatedData),
          equals(dataKey),
          reason: 'open of the data key of "${row['name']}"',
        );
      }
    });
  });
}
