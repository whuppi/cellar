import 'dart:async';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/decorators/encrypted/encrypted_geometry.dart';
import 'package:cellar/src/decorators/encrypted/object_encryptor.dart';
import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/report.dart';
import 'package:cellar/src/testing/kit/suite.dart';

/// The `ObjectEncryptor` contract, for an encryptor of the application's own.
///
/// Run it before the encryptor meets a store: an encryptor that breaks a
/// promise here fails a write at run time, or writes objects that cannot be
/// read. The checks need no backend and store nothing.
///
/// The checks prove that the format and its refusals are right. They cannot
/// prove that a cipher is secure.
final class ObjectEncryptorConformance {
  /// A suite over the encryptors [create] makes, with the encryption keys
  /// [encryptionKey] and [otherEncryptionKey].
  const ObjectEncryptorConformance({
    required this.create,
    required this.encryptionKey,
    required this.otherEncryptionKey,
    this.checkBound = defaultCheckBound,
    this.timeFactor = 1,
  });

  /// How long one check may run before it fails, at a desk.
  final Duration checkBound;

  /// Multiplies [checkBound], for a machine slower than a desk.
  final double timeFactor;

  /// The encryptor of one check.
  final FutureOr<ObjectEncryptor> Function() create;

  /// An encryption key the encryptor accepts, as an `EncryptionKeyResolver`
  /// answers one. Never the key name of an object.
  final Object encryptionKey;

  /// Another encryption key the encryptor accepts. What [encryptionKey]
  /// encrypted must be refused with it.
  final Object otherEncryptionKey;

  /// Every check, in order.
  List<ContractCheck> get checks => collectChecks(
    (suite) =>
        objectEncryptorChecks(suite, create, encryptionKey, otherEncryptionKey),
    bound: checkBound * timeFactor,
  );

  /// Runs every check and reports; asserts nothing.
  Future<ConformanceReport> run() => reportOf('object encryptor', checks);
}

/// Bytes that differ from place to place.
Uint8List _plain(int size) {
  final bytes = Uint8List(size);
  for (var i = 0; i < size; i++) {
    bytes[i] = (i * 31 + (i >> 8)) & 0xFF;
  }
  return bytes;
}

Future<Uint8List> _collected(Stream<List<int>> pieces) async {
  final all = BytesBuilder();
  await pieces.forEach(all.add);
  return all.takeBytes();
}

/// [bytes] in events of [size] bytes, so no event is a whole chunk.
Stream<List<int>> _pieces(Uint8List bytes, int size) async* {
  for (var at = 0; at < bytes.length; at += size) {
    final end = at + size < bytes.length ? at + size : bytes.length;
    yield Uint8List.sublistView(bytes, at, end);
  }
}

/// Declares every check of the encryptor contract on [s].
void objectEncryptorChecks(
  Suite s,
  FutureOr<ObjectEncryptor> Function() create,
  Object key,
  Object otherKey,
) {
  late ObjectEncryptor encryptor;

  s.setUp(() async {
    encryptor = await create();
  });

  /// The ciphertext of [plain], by the two ways cellar asks for one.
  final forms = <String, Future<Uint8List> Function(Uint8List plain)>{
    'encryptBytes': (plain) => encryptor.encryptBytes(plain, key),
    'encryptStream': (plain) =>
        _collected(encryptor.encryptStream(_pieces(plain, 997), key)),
  };

  EncryptionHeader headerOf(Uint8List cipher) => encryptor.parseHeader(
    Uint8List.sublistView(cipher, 0, encryptor.headerSize),
  );

  /// Where chunk [index] of [cipher] begins, its MAC included.
  int chunkAt(Uint8List cipher, int index) =>
      encryptor.headerSize +
      index * (headerOf(cipher).chunkSize + encryptor.chunkMacSize);

  /// Chunk [index] of [cipher] with its MAC.
  Uint8List chunkOf(Uint8List cipher, int index) => Uint8List.sublistView(
    cipher,
    chunkAt(cipher, index),
    min<int>(chunkAt(cipher, index + 1), cipher.length),
  );

  /// The plaintext of [cipher], chunk by chunk, as cellar reads it.
  Future<Uint8List> byChunks(Uint8List cipher) async {
    final header = headerOf(cipher);
    final unit = header.chunkSize + encryptor.chunkMacSize;
    final out = BytesBuilder();
    var at = encryptor.headerSize;
    for (var index = 0; ; index++) {
      final isFinal = at + unit >= cipher.length;
      final end = isFinal ? cipher.length : at + unit;
      out.add(
        await encryptor.decryptChunk(
          Uint8List.sublistView(cipher, at, end),
          key,
          header.nonce,
          index,
          isFinalChunk: isFinal,
        ),
      );
      if (isFinal) return out.takeBytes();
      at = end;
    }
  }

  /// Every way to decrypt a whole ciphertext that [form] made.
  /// `decryptBytes` belongs to `encryptBytes`: the header of a stream may not
  /// know the size.
  Map<String, Future<Uint8List> Function(Uint8List cipher)> readersOf(
    String form, {
    Object? withKey,
  }) => {
    if (form == 'encryptBytes')
      'decryptBytes': (cipher) =>
          encryptor.decryptBytes(cipher, withKey ?? key),
    'decryptStream': (cipher) => _collected(
      encryptor.decryptStream(_pieces(cipher, 9973), withKey ?? key),
    ),
  };

  /// [read] of [cipher] throws a [ChunkVerificationError], which names [chunk].
  /// With [orHeader], an [InvalidHeaderError] is as good.
  Future<void> expectRefused(
    Future<Uint8List> Function(Uint8List cipher) read,
    Uint8List cipher,
    String what, {
    required int chunk,
    bool orHeader = false,
  }) async {
    final Uint8List got;
    try {
      got = await read(cipher);
    } on ChunkVerificationError catch (error) {
      expect(error.chunkIndex, chunk, reason: 'the chunk that $what failed at');
      return;
    } on Object catch (error) {
      if (orHeader && error is InvalidHeaderError) return;
      fail(
        '$what threw a ${error.runtimeType} ($error), and must throw a '
        'ChunkVerificationError',
      );
    }
    fail('$what was accepted, and gave ${got.length} bytes');
  }

  s.check('headerSize and chunkMacSize are above 0', () {
    expect(encryptor.headerSize, greaterThanOrEqualTo(1), reason: 'headerSize');
    expect(
      encryptor.chunkMacSize,
      greaterThanOrEqualTo(1),
      reason: 'chunkMacSize',
    );
  });

  for (final MapEntry(key: form, value: encrypt) in forms.entries) {
    s.group(form, () {
      s.check('frames an empty plaintext as a header and one final chunk that '
          'holds only its MAC', () async {
        final cipher = await encrypt(Uint8List(0));
        expect(
          cipher.length,
          encryptor.headerSize + encryptor.chunkMacSize,
          reason: 'the bytes of an empty plaintext, encrypted',
        );
        expect(await byChunks(cipher), hasLength(0));
      });

      s.check('makes a ciphertext whose length tells the plaintext size, and '
          'gives the plaintext back', () async {
        final chunkSize = headerOf(await encrypt(Uint8List(0))).chunkSize;
        expect(chunkSize, greaterThanOrEqualTo(1), reason: 'chunkSize');
        for (final size in [
          0,
          1,
          chunkSize - 1,
          chunkSize,
          chunkSize + 1,
          2 * chunkSize,
          2 * chunkSize + 5,
        ]) {
          final plain = _plain(size);
          final cipher = await encrypt(plain);
          expect(encryptor.isEncrypted(cipher), true, reason: 'isEncrypted');
          final header = headerOf(cipher);
          expect(header.headerSize, encryptor.headerSize, reason: 'headerSize');
          expect(
            header.chunkSize <= ObjectEncryptor.maxChunkSize,
            true,
            reason: 'chunkSize is ${header.chunkSize}, at most maxChunkSize',
          );
          expect(
            header.originalSize == 0 || header.originalSize == size,
            true,
            reason:
                'originalSize is ${header.originalSize} for $size bytes; it '
                'is the size, or 0 while it is not known',
          );
          expect(
            framedEncryptedGeometry(
              storedSize: cipher.length,
              chunkSize: header.chunkSize,
              headerSize: encryptor.headerSize,
              macSize: encryptor.chunkMacSize,
            )?.originalSize,
            size,
            reason: 'the size that follows from ${cipher.length} bytes',
          );
          expect(
            await byChunks(cipher),
            equals(plain),
            reason: '$size bytes by decryptChunk',
          );
          for (final MapEntry(key: name, value: read) in readersOf(
            form,
          ).entries) {
            expect(
              await read(cipher),
              equals(plain),
              reason: '$size bytes by $name',
            );
          }
        }
      });

      s.check('makes a ciphertext that is refused when it was cut to its '
          'header', () async {
        for (final size in [0, 1]) {
          final cipher = await encrypt(_plain(size));
          final cut = Uint8List.sublistView(cipher, 0, encryptor.headerSize);
          for (final MapEntry(key: name, value: read) in readersOf(
            form,
          ).entries) {
            await expectRefused(
              read,
              cut,
              'by $name, a header alone, of $size bytes,',
              chunk: 0,
            );
          }
        }
      });

      s.check('makes a ciphertext that is refused when it was cut at a chunk '
          'edge', () async {
        final chunkSize = headerOf(await encrypt(Uint8List(0))).chunkSize;
        final cipher = await encrypt(_plain(2 * chunkSize + 5));
        final edge = encryptor.headerSize + chunkSize + encryptor.chunkMacSize;
        final cut = Uint8List.sublistView(cipher, 0, edge);
        for (final MapEntry(key: name, value: read) in {
          'decryptChunk': byChunks,
          ...readersOf(form),
        }.entries) {
          await expectRefused(
            read,
            cut,
            'by $name, a ciphertext cut after its first chunk',
            chunk: 0,
          );
        }
        final header = headerOf(cipher);
        await expectRefused(
          (last) => encryptor.decryptChunk(
            last,
            key,
            header.nonce,
            2,
            isFinalChunk: false,
          ),
          Uint8List.sublistView(
            cipher,
            encryptor.headerSize + 2 * (chunkSize + encryptor.chunkMacSize),
          ),
          'by decryptChunk, the last chunk as one that is not the last',
          chunk: 2,
        );
      });

      s.check('makes another header and another ciphertext each time, of the '
          'same bytes', () async {
        final one = await encrypt(_plain(64));
        final two = await encrypt(_plain(64));
        final size = encryptor.headerSize;
        expect(
          one.sublist(0, size),
          isNot(equals(two.sublist(0, size))),
          reason: 'the headers of two encryptions of the same bytes',
        );
        // Without the MAC: a nonce that only the MAC covers hides nothing.
        final end = size + min<int>(64, headerOf(one).chunkSize);
        expect(
          one.sublist(size, end),
          isNot(equals(two.sublist(size, end))),
          reason: 'the first chunks of two encryptions of the same bytes',
        );
      });

      s.check('makes a ciphertext that is refused when a chunk was changed, '
          'moved or taken out', () async {
        final chunkSize = headerOf(await encrypt(Uint8List(0))).chunkSize;
        final cipher = await encrypt(_plain(3 * chunkSize + 5));
        final one = chunkAt(cipher, 1);
        final two = chunkAt(cipher, 2);
        final three = chunkAt(cipher, 3);
        final chunks = [for (var i = 0; i < 4; i++) chunkOf(cipher, i)];
        Uint8List joined(List<Uint8List> parts) => Uint8List.fromList([
          ...cipher.take(encryptor.headerSize),
          for (final part in parts) ...part,
        ]);
        Uint8List flipped(int at) {
          final bytes = Uint8List.fromList(cipher);
          bytes[at] ^= 1;
          return bytes;
        }

        // Two bytes of chunk 1 that differ, in each other's place.
        final swapped = Uint8List.fromList(cipher);
        for (var at = one + 1; at < one + chunkSize; at++) {
          if (cipher[at] == cipher[one]) continue;
          swapped[one] = cipher[at];
          swapped[at] = cipher[one];
          break;
        }
        final changes = {
          'one bit of a chunk changed': (flipped(one), 1),
          'one bit of a MAC changed': (flipped(two - 1), 1),
          'one bit of the last chunk changed': (flipped(three), 3),
          if (chunkSize > 1) 'two bytes of a chunk swapped': (swapped, 1),
          'two chunks swapped': (
            joined([chunks[0], chunks[2], chunks[1], chunks[3]]),
            1,
          ),
          'a chunk taken out': (joined([chunks[0], chunks[2], chunks[3]]), 1),
          'a chunk there twice': (
            joined([chunks[0], chunks[1], chunks[1], chunks[2], chunks[3]]),
            2,
          ),
        };
        for (final MapEntry(key: what, value: (bytes, chunk))
            in changes.entries) {
          for (final MapEntry(key: name, value: read) in {
            'decryptChunk': byChunks,
            ...readersOf(form),
          }.entries) {
            await expectRefused(
              read,
              bytes,
              'by $name, a ciphertext with $what',
              chunk: chunk,
            );
          }
        }
      });

      s.check('makes a ciphertext whose chunks are refused in another '
          'ciphertext of the same encryption key', () async {
        final one = await encrypt(_plain(64));
        final two = await encrypt(
          Uint8List.fromList([for (final byte in _plain(64)) byte ^ 0xFF]),
        );
        await expectRefused(
          byChunks,
          Uint8List.fromList([
            ...one.take(encryptor.headerSize),
            ...two.skip(encryptor.headerSize),
          ]),
          'by decryptChunk, the chunks of another ciphertext',
          chunk: 0,
        );
      });

      s.check('makes a ciphertext that is refused with another encryption '
          'key', () async {
        final chunkSize = headerOf(await encrypt(Uint8List(0))).chunkSize;
        final cipher = await encrypt(_plain(2 * chunkSize + 5));
        for (final MapEntry(key: name, value: read) in readersOf(
          form,
          withKey: otherKey,
        ).entries) {
          await expectRefused(
            read,
            cipher,
            'by $name, a ciphertext with another encryption key',
            chunk: 0,
          );
        }
        // A range read decrypts the chunks it needs, each on its own.
        for (var index = 0; index < 3; index++) {
          await expectRefused(
            (chunk) => encryptor.decryptChunk(
              chunk,
              otherKey,
              headerOf(cipher).nonce,
              index,
              isFinalChunk: index == 2,
            ),
            chunkOf(cipher, index),
            'by decryptChunk, a chunk with another encryption key',
            chunk: index,
          );
        }
      });

      s.check(
        'makes a ciphertext of which decryptStream gives no byte from the '
        'first refused chunk on',
        () async {
          final chunkSize = headerOf(await encrypt(Uint8List(0))).chunkSize;
          final plain = _plain(2 * chunkSize + 5);
          final cipher = await encrypt(plain);
          cipher[chunkAt(cipher, 1)] ^= 1;
          final got = BytesBuilder();
          var refused = false;
          try {
            await encryptor
                .decryptStream(_pieces(cipher, 997), key)
                .forEach(got.add);
          } on Object {
            refused = true;
          }
          expect(refused, true, reason: 'the stream ends with an error');
          final given = got.takeBytes();
          expect(
            given.length <= chunkSize,
            true,
            reason:
                'it gave ${given.length} bytes before the error, and the '
                'chunk before the changed one ends at $chunkSize',
          );
          expect(given, equals(plain.sublist(0, given.length)));
        },
      );

      s.check('makes a ciphertext that is refused when a byte of its header '
          'was changed', () async {
        final cipher = await encrypt(_plain(100));
        for (var at = 0; at < encryptor.headerSize; at++) {
          final changed = Uint8List.fromList(cipher);
          changed[at] ^= 1;
          for (final MapEntry(key: name, value: read) in {
            'decryptChunk': byChunks,
            ...readersOf(form),
          }.entries) {
            await expectRefused(
              read,
              changed,
              'by $name, a ciphertext with byte $at of its header changed',
              chunk: 0,
              orHeader: true,
            );
          }
        }
      });
    });
  }

  s.check('bytes that are no header are not taken for one', () async {
    final cipher = await encryptor.encryptBytes(Uint8List(0), key);
    final header = Uint8List.sublistView(cipher, 0, encryptor.headerSize);
    final inverted = Uint8List.fromList([for (final b in header) b ^ 0xFF]);
    final cases = {
      'no bytes': Uint8List(0),
      'a header without its last byte': Uint8List.sublistView(
        header,
        0,
        header.length - 1,
      ),
      'a header with every bit turned': inverted,
    };
    for (final MapEntry(key: name, value: bytes) in cases.entries) {
      Object? thrown;
      try {
        encryptor.parseHeader(bytes);
      } on Object catch (error) {
        thrown = error;
      }
      expect(
        thrown is InvalidHeaderError,
        true,
        reason:
            'parseHeader of $name gave ${thrown ?? 'a header'}, and must '
            'throw an InvalidHeaderError',
      );
    }
    expect(encryptor.isEncrypted(Uint8List(0)), false, reason: 'no bytes');
    expect(encryptor.isEncrypted(inverted), false, reason: 'turned bits');
  });
}
