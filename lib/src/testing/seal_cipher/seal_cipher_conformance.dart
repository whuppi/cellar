import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/decorators/encrypted/sealed/seal_known_answers.dart';
import 'package:cellar/src/decorators/encrypted/sealed/cipher_self_test.dart';
import 'package:cellar/src/encryption/seal_cipher.dart';
import 'package:cellar/src/testing/seal_cipher/seal_cipher_known_answers.dart';
import 'package:cellar/src/testing/seal_cipher/seal_vectors_law.dart';
import 'package:cellar/src/testing/kit/bytes_by.dart';
import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/report.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:crypto/crypto.dart';

/// The `SealCipher` contract, for a cipher of the application's own.
///
/// Run it before the cipher seals an object that matters: a cipher that breaks
/// a promise here writes objects that cannot be read, or reads objects that
/// were changed. The checks need no backend and store nothing.
///
/// A cipher numbered 1, 2 or 3 is also held to published bytes: the answers of
/// the document that defines it, and cellar's test vectors, which are whole
/// sealed bodies, the end mark of a very long one and sealed data keys. So a
/// package that brings such a cipher needs one call to test it, here with the
/// names of `package:test`:
///
/// ```dart
/// for (final check in SealCipherConformance(create: () => myCipher).checks) {
///   test(check.name, check.run);
/// }
/// ```
///
/// For a cipher of an application's own the checks of published bytes end as
/// not applicable.
///
/// The checks cannot see where a cipher puts its tag: for ciphers 1 to 3 the
/// known answers hold the order "ciphertext, then tag", and for an
/// application's own cipher a sealed chunk is the cipher's output, exactly 16
/// bytes longer than its plaintext and opened by the same cipher, whose inner
/// layout is the cipher's own.
///
/// They cannot prove that a cipher is secure.
final class SealCipherConformance {
  /// The checks over the ciphers [create] makes, one for each check.
  const SealCipherConformance({
    required this.create,
    this.checkTimeout = const Duration(seconds: 30),
    this.timeFactor = 1,
  });

  /// How long one check may run before it fails, on the reference
  /// machine: the one cellar's own tests are timed on.
  final Duration checkTimeout;

  /// Multiplies [checkTimeout], for a machine slower than the reference machine.
  final double timeFactor;

  /// The cipher of one check.
  final FutureOr<SealCipher> Function() create;

  /// Every check, in order.
  List<ContractCheck> get checks => collectChecks(
    (suite) => sealCipherChecks(suite, create),
    bound: checkTimeout * timeFactor,
  );

  /// Runs every check and reports; asserts nothing.
  Future<ConformanceReport> run() => reportOf('cipher', checks);
}

/// The length of the tag of every cipher.
const _tagLength = 16;

/// The plaintext bytes of a chunk of the seal format, by its default.
const _chunkSize = 65536;

/// [length] bytes that differ from place to place, and from another [seed]'s.
Uint8List _bytes(int length, int seed) {
  final bytes = Uint8List(length);
  for (var i = 0; i < length; i++) {
    bytes[i] = (i * 31 + (i >> 8) + seed) & 0xFF;
  }
  return bytes;
}

/// A copy of [bytes] with one bit of the byte at [index] changed.
Uint8List _flipped(Uint8List bytes, int index) =>
    Uint8List.fromList(bytes)..[index] ^= 1;

/// The same bytes as [bytes], as a view into a larger buffer.
Uint8List _viewOf(Uint8List bytes) {
  final larger = Uint8List(bytes.length + 12)
    ..fillRange(0, bytes.length + 12, 0xA5)
    ..setAll(5, bytes);
  return Uint8List.sublistView(larger, 5, 5 + bytes.length);
}

/// Declares every check of the cipher contract on [s].
void sealCipherChecks(Suite s, FutureOr<SealCipher> Function() create) {
  late SealCipher cipher;
  late Uint8List nonce;

  s.setUp(() async {
    cipher = await create();
    nonce = _bytes(cipher.nonceLength, 7);
  });

  final keyBytes = _bytes(32, 1);
  final plain = _bytes(33, 3);
  final data = _bytes(5, 11);
  final nothing = Uint8List(0);

  /// The key of [bytes], disposed when the check ends. The cipher gets a list
  /// of its own, so it cannot hold one that a check reads.
  Future<CipherKey> imported([Uint8List? bytes]) async {
    final key = await cipher.importKey(Uint8List.fromList(bytes ?? keyBytes));
    s.addCleanup(key.dispose);
    return key;
  }

  /// `open` refuses, with a [SealAuthenticationError] and nothing else.
  Future<void> expectRefused(
    CipherKey key,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
    String what,
  ) async {
    final Uint8List got;
    try {
      got = await cipher.open(key, nonce, sealed, associatedData);
    } on SealAuthenticationError {
      return;
    } on Object catch (error) {
      fail(
        'open of $what threw a ${error.runtimeType} ($error), and must throw '
        'a SealAuthenticationError',
      );
    }
    fail('open of $what was accepted, and gave ${got.length} bytes');
  }

  /// [call] ends with an [ArgumentError].
  Future<void> expectArgumentError(
    FutureOr<Object?> Function() call,
    String what,
  ) async {
    try {
      await call();
    } on ArgumentError {
      return;
    } on Object catch (error) {
      fail(
        '$what threw a ${error.runtimeType} ($error), and must throw an '
        'ArgumentError',
      );
    }
    fail('$what was accepted, and must throw an ArgumentError');
  }

  s.check('id and nonceLength are ones that cellar takes', () {
    final id = cipher.id;
    expect(
      (id >= 1 && id <= 3) || (id >= 128 && id <= 255),
      true,
      reason:
          'id is $id; it is 1, 2 or 3, or 128 to 255 for a cipher of your own',
    );
    expect(cipher.nonceLength, switch (id) {
      1 || 2 => 12,
      3 => 24,
      _ => anyOf([12, 24]),
    }, reason: 'nonceLength of cipher $id');
  });

  s.check('seal answers exactly 16 bytes more than the plaintext, and open '
      'gives the plaintext back', () async {
    final key = await imported();
    for (final size in [
      0,
      1,
      15,
      16,
      17,
      4095,
      4096,
      _chunkSize - 1,
      _chunkSize,
      _chunkSize + 1,
    ]) {
      final text = _bytes(size, 3);
      for (final associatedData in [nothing, data]) {
        final what =
            '$size bytes with ${associatedData.length} bytes of associated '
            'data';
        final sealed = await cipher.seal(key, nonce, text, associatedData);
        expect(sealed, hasLength(size + _tagLength), reason: 'seal of $what');
        // A text of one byte can be its own ciphertext by chance.
        if (size >= 15) {
          expect(
            sealed.sublist(0, size),
            isNot(equals(text)),
            reason: 'the ciphertext of $what',
          );
        }
        expect(
          await cipher.open(key, nonce, sealed, associatedData),
          equals(text),
          reason: 'open of $what',
        );
      }
    }
  });

  s.check('an empty plaintext with no associated data is a tag, which another '
      'nonce or a changed bit refuses', () async {
    final key = await imported();
    final sealed = await cipher.seal(key, nonce, nothing, nothing);
    expect(sealed, hasLength(_tagLength), reason: 'seal of nothing');
    expect(
      await cipher.open(key, nonce, sealed, nothing),
      hasLength(0),
      reason: 'open of nothing',
    );
    for (var at = 0; at < sealed.length; at++) {
      await expectRefused(
        key,
        nonce,
        _flipped(sealed, at),
        nothing,
        'nothing, with byte $at of the tag changed,',
      );
    }
    await expectRefused(
      key,
      _flipped(nonce, nonce.length - 1),
      sealed,
      nothing,
      'nothing under another nonce',
    );
  });

  s.check('the same call gives the same bytes', () async {
    final sealed = await cipher.seal(await imported(), nonce, plain, data);
    final key = await imported();
    for (final time in ['first', 'second']) {
      expect(
        await cipher.seal(key, nonce, plain, data),
        equals(sealed),
        reason: 'the $time seal under another key of the same bytes',
      );
    }
  });

  s.group('open refuses', () {
    late CipherKey key;
    late Uint8List sealed;

    s.setUp(() async {
      key = await imported();
      sealed = await cipher.seal(key, nonce, plain, data);
    });

    s.check('a ciphertext with a bit of any byte changed', () async {
      for (var at = 0; at < plain.length; at++) {
        await expectRefused(
          key,
          nonce,
          _flipped(sealed, at),
          data,
          'a ciphertext with byte $at changed',
        );
      }
    });

    s.check('a tag with a bit of any byte changed', () async {
      for (var at = 0; at < _tagLength; at++) {
        await expectRefused(
          key,
          nonce,
          _flipped(sealed, plain.length + at),
          data,
          'a tag with byte $at changed',
        );
      }
    });

    s.check('a nonce with a bit of any byte changed', () async {
      for (var at = 0; at < nonce.length; at++) {
        await expectRefused(
          key,
          _flipped(nonce, at),
          sealed,
          data,
          'a ciphertext under a nonce with byte $at changed',
        );
      }
    });

    s.check(
      'associated data that was changed, cut, made longer or left out',
      () async {
        for (final MapEntry(key: what, value: other) in {
          for (var at = 0; at < data.length; at++)
            'with byte $at changed': _flipped(data, at),
          'cut by one byte': data.sublist(0, data.length - 1),
          'longer by one byte': Uint8List.fromList([...data, 0]),
          'left out': nothing,
        }.entries) {
          await expectRefused(
            key,
            nonce,
            sealed,
            other,
            'a ciphertext, its associated data $what,',
          );
        }
      },
    );

    s.check('a key with a bit of any byte changed', () async {
      for (var at = 0; at < keyBytes.length; at++) {
        await expectRefused(
          await imported(_flipped(keyBytes, at)),
          nonce,
          sealed,
          data,
          'a ciphertext under a key with byte $at changed',
        );
      }
    });

    s.check('a ciphertext that was cut or made longer', () async {
      for (final MapEntry(key: what, value: other) in {
        for (var length = 0; length < _tagLength; length++)
          '$length bytes, less than a tag,': sealed.sublist(0, length),
        'a tag alone': sealed.sublist(plain.length),
        'a ciphertext without its first byte': sealed.sublist(1),
        'a ciphertext without its last byte': sealed.sublist(
          0,
          sealed.length - 1,
        ),
        'a ciphertext with a byte added': Uint8List.fromList([...sealed, 0]),
      }.entries) {
        await expectRefused(key, nonce, other, data, what);
      }
    });
  });

  s.check('importKey copies the bytes it is given', () async {
    final given = Uint8List.fromList(keyBytes);
    final key = await cipher.importKey(given);
    s.addCleanup(key.dispose);
    final before = await cipher.seal(key, nonce, plain, data);
    await cipher.open(key, nonce, before, data);
    expect(
      given,
      equals(keyBytes),
      reason: 'the bytes of the key after an import, a seal and an open',
    );
    given.fillRange(0, given.length, 0);
    expect(
      await cipher.seal(key, nonce, plain, data),
      equals(before),
      reason: 'seal after the caller overwrote the bytes of the key',
    );
    expect(
      await cipher.open(key, nonce, before, data),
      equals(plain),
      reason: 'open after the caller overwrote the bytes of the key',
    );
  });

  s.check('seal and open neither change nor keep a list they are given, and '
      'answer a list that shares no memory with an input or with another '
      'answer', () async {
    final key = await imported();
    final givenNonce = Uint8List.fromList(nonce);
    final givenPlain = Uint8List.fromList(plain);
    final givenData = Uint8List.fromList(data);
    void expectInputs(String when) {
      expect(givenNonce, equals(nonce), reason: 'the nonce after $when');
      expect(givenPlain, equals(plain), reason: 'the plaintext after $when');
      expect(givenData, equals(data), reason: 'the data after $when');
    }

    final sealed = await cipher.seal(key, givenNonce, givenPlain, givenData);
    expectInputs('a seal');
    final kept = Uint8List.fromList(sealed);
    final other = await cipher.seal(
      key,
      _flipped(nonce, 0),
      _bytes(plain.length, 90),
      data,
    );
    expect(sealed, equals(kept), reason: 'a ciphertext after another seal');
    final keptOther = Uint8List.fromList(other);

    final opened = await cipher.open(key, givenNonce, sealed, givenData);
    expectInputs('an open');
    expect(sealed, equals(kept), reason: 'the ciphertext after open');
    final again = await cipher.open(
      key,
      _flipped(nonce, 0),
      Uint8List.fromList(keptOther),
      data,
    );
    expect(opened, equals(plain), reason: 'a plaintext after another open');

    // A list that shares memory shows the bytes written to the other one.
    other.fillRange(0, other.length, 0);
    again.fillRange(0, again.length, 0);
    expect(sealed, equals(kept), reason: 'a ciphertext, another one cleared');
    expect(opened, equals(plain), reason: 'a plaintext, another one cleared');
    givenPlain.fillRange(0, givenPlain.length, 0);
    expect(sealed, equals(kept), reason: 'a ciphertext, its text cleared');
    sealed.fillRange(0, sealed.length, 0);
    expect(opened, equals(plain), reason: 'a plaintext, its source cleared');
    opened.fillRange(0, opened.length, 0);
    expect(givenNonce, equals(nonce), reason: 'the nonce, the answers cleared');
    expect(givenData, equals(data), reason: 'the data, the answers cleared');

    // The same lists with other bytes, as a caller that reuses a buffer has.
    givenNonce.setAll(0, _flipped(nonce, 0));
    givenPlain.setAll(0, _bytes(plain.length, 90));
    givenData.setAll(0, _flipped(data, 0));
    final fresh = await cipher.seal(
      key,
      Uint8List.fromList(givenNonce),
      Uint8List.fromList(givenPlain),
      Uint8List.fromList(givenData),
    );
    expect(
      await cipher.seal(key, givenNonce, givenPlain, givenData),
      equals(fresh),
      reason: 'seal of lists it was given before, with other bytes in them',
    );
    sealed.setAll(0, fresh);
    expect(
      await cipher.open(key, givenNonce, sealed, givenData),
      equals(givenPlain),
      reason: 'open of lists it was given before, with other bytes in them',
    );
  });

  s.check('an input that is a view into a larger buffer gives what a copy of '
      'it gives', () async {
    final key = await imported();
    final sealed = await cipher.seal(key, nonce, plain, data);
    final viewed = await cipher.importKey(_viewOf(keyBytes));
    s.addCleanup(viewed.dispose);
    for (final MapEntry(key: name, value: (k, n, p, a)) in {
      'key': (viewed, nonce, plain, data),
      'nonce': (key, _viewOf(nonce), plain, data),
      'plaintext': (key, nonce, _viewOf(plain), data),
      'associated data': (key, nonce, plain, _viewOf(data)),
    }.entries) {
      expect(
        await cipher.seal(k, n, p, a),
        equals(sealed),
        reason: 'seal with a view as the $name',
      );
    }
    for (final MapEntry(key: name, value: (n, c, a)) in {
      'nonce': (_viewOf(nonce), sealed, data),
      'ciphertext': (nonce, _viewOf(sealed), data),
      'associated data': (nonce, sealed, _viewOf(data)),
    }.entries) {
      expect(
        await cipher.open(key, n, c, a),
        equals(plain),
        reason: 'open with a view as the $name',
      );
    }
  });

  s.check('a key that is not 32 bytes and a nonce of another length are an '
      'ArgumentError', () async {
    for (final length in [0, 16, 24, 31, 33, 64]) {
      await expectArgumentError(
        () => cipher.importKey(_bytes(length, 1)),
        'importKey of $length bytes',
      );
    }
    final key = await imported();
    final sealed = await cipher.seal(key, nonce, plain, data);
    for (final length in [
      0,
      cipher.nonceLength - 1,
      cipher.nonceLength + 1,
      2 * cipher.nonceLength,
    ]) {
      final wrong = _bytes(length, 7);
      await expectArgumentError(
        () => cipher.seal(key, wrong, plain, data),
        'seal with a nonce of $length bytes',
      );
      await expectArgumentError(
        () => cipher.open(key, wrong, sealed, data),
        'open with a nonce of $length bytes',
      );
    }
  });

  s.check('two streams of chunks under two keys, in turn and all at once, are '
      'what each is alone', () async {
    const chunks = 8;
    final keys = [await imported(), await imported(_bytes(32, 2))];
    Uint8List nonceOf(int chunk) => Uint8List.fromList(nonce)..[1] = chunk;
    Uint8List textOf(int stream, int chunk) =>
        _bytes(200 + 50 * chunk, 100 * stream + chunk);
    FutureOr<Uint8List> sealOf(int stream, int chunk) =>
        cipher.seal(keys[stream], nonceOf(chunk), textOf(stream, chunk), data);

    final alone = [
      for (var stream = 0; stream < 2; stream++)
        [
          for (var chunk = 0; chunk < chunks; chunk++)
            await sealOf(stream, chunk),
        ],
    ];
    FutureOr<Uint8List> openOf(int stream, int chunk) =>
        cipher.open(keys[stream], nonceOf(chunk), alone[stream][chunk], data);

    for (var chunk = 0; chunk < chunks; chunk++) {
      for (var stream = 0; stream < 2; stream++) {
        expect(
          await sealOf(stream, chunk),
          equals(alone[stream][chunk]),
          reason: 'seal of chunk $chunk of stream $stream, in turn',
        );
        expect(
          await openOf(1 - stream, chunk),
          equals(textOf(1 - stream, chunk)),
          reason: 'open of chunk $chunk of stream ${1 - stream}, in turn',
        );
      }
    }

    // Every call begins before the first answer is waited for.
    final sealing = [
      for (var chunk = 0; chunk < chunks; chunk++)
        for (var stream = 0; stream < 2; stream++)
          Future.sync(() => sealOf(stream, chunk)),
    ];
    final opening = [
      for (var chunk = 0; chunk < chunks; chunk++)
        for (var stream = 0; stream < 2; stream++)
          Future.sync(() => openOf(stream, chunk)),
    ];
    final answers = await Future.wait([...sealing, ...opening]);
    for (var at = 0; at < 2 * chunks; at++) {
      final chunk = at >> 1;
      final stream = at & 1;
      expect(
        answers[at],
        equals(alone[stream][chunk]),
        reason: 'seal of chunk $chunk of stream $stream, all at once',
      );
      expect(
        answers[2 * chunks + at],
        equals(textOf(stream, chunk)),
        reason: 'open of chunk $chunk of stream $stream, all at once',
      );
    }
  });

  s.check('dispose of a key takes a second call, and another key of the same '
      'bytes goes on working', () async {
    final gone = await cipher.importKey(Uint8List.fromList(keyBytes));
    final kept = await imported();
    final sealed = await cipher.seal(gone, nonce, plain, data);
    gone
      ..dispose()
      ..dispose();
    expect(
      await cipher.open(kept, nonce, sealed, data),
      equals(plain),
      reason: 'open under another key of the same bytes',
    );
  });

  s.check('a cipher that cellar numbers gives the published answers', () async {
    final answers = [
      for (final answer in sealCipherKnownAnswers)
        if (answer.cipherId == cipher.id) answer,
    ];
    if (answers.isEmpty) {
      s.notApplicable('cipher ${cipher.id} is not one that cellar numbers');
    }
    for (final answer in answers) {
      final key = await imported(bytesOfHex(answer.key));
      final answerNonce = bytesOfHex(answer.nonce);
      final associatedData = bytesOfHex(answer.associatedData);
      final sealed = bytesOfHex(answer.sealed);
      final text = bytesOfHex(answer.plaintext);
      expect(
        await cipher.seal(key, answerNonce, text, associatedData),
        equals(sealed),
        reason: 'seal of ${answer.source}',
      );
      expect(
        await cipher.open(key, answerNonce, sealed, associatedData),
        equals(text),
        reason: 'open of ${answer.source}',
      );
    }
    // The published texts are short; a full chunk shows the rest of a cipher.
    final chunk = sealChunkAnswers[cipher.id]!;
    final text = bytesBy(4096, (i) => i % 251);
    expect(
      '${sha256.convert(await cipher.seal(await imported(bytesOfHex(chunk.key)), Uint8List(cipher.nonceLength), text, nothing))}',
      chunk.sha256,
      reason: "the SHA-256 of a chunk of 4,096 bytes in cellar's seal format",
    );
  });

  sealVectorsLaw(s, () => cipher);

  s.check(
    'the cipher passes the test that cellar runs when it opens',
    () => selfTestCipher(cipher),
  );
}
