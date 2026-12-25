/// The conformance suite for an encryptor: every encryptor of this tree, and a
/// broken one for each promise. Platform-blind.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/testing.dart';
import 'package:test/test.dart';

import '../../tool/compat/api_2/encryptor.dart';
import '../../tool/compat/core/test_encryptor.dart' show testEncryptionKey;
import '../harness/fake_encryptor.dart';
import '../harness/reshaping_encryptor.dart';
import '../harness/timeouts.dart';

/// The names of the checks, as the suite gives them for each form.
String _frames(String form) =>
    '$form frames an empty plaintext as a header and one final chunk that '
    'holds only its MAC';
String _roundTrip(String form) =>
    '$form makes a ciphertext whose length tells the plaintext size, and gives '
    'the plaintext back';
String _cutToHeader(String form) =>
    '$form makes a ciphertext that is refused when it was cut to its header';
String _cutAtEdge(String form) =>
    '$form makes a ciphertext that is refused when it was cut at a chunk edge';
String _editedHeader(String form) =>
    '$form makes a ciphertext that is refused when a byte of its header was '
    'changed';
String _fresh(String form) =>
    '$form makes another header and another ciphertext each time, of the same '
    'bytes';
String _changedChunk(String form) =>
    '$form makes a ciphertext that is refused when a chunk was changed, moved '
    'or taken out';
String _otherObject(String form) =>
    '$form makes a ciphertext whose chunks are refused in another ciphertext '
    'of the same encryption key';
String _otherKey(String form) =>
    '$form makes a ciphertext that is refused with another encryption key';
String _nothingMore(String form) =>
    '$form makes a ciphertext of which decryptStream gives no byte from the '
    'first refused chunk on';
const _sizes = 'headerSize and chunkMacSize are above 0';
const _noHeader = 'bytes that are no header are not taken for one';
const _forms = ['encryptBytes', 'encryptStream'];

/// One promise a [_Broken] encryptor does not keep, with the checks that say so.
enum _Fault {
  headerAloneForEmpty,
  ignoresFinality,
  acceptsAHeaderAlone,
  namesAnotherError,
  claimsNoMac,
  losesAByte,
  throwsAnError,
  ignoresTheHeader,
  repeatsTheNonce,
  ignoresTheKey,
  ignoresTheNonce,
  ignoresThePlace,
  ignoresTheBytes,
  ignoresTheOrder,
  yieldsTooEarly;

  Set<String> get fails => switch (this) {
    headerAloneForEmpty => {for (final form in _forms) _frames(form)},
    ignoresFinality => {for (final form in _forms) _cutAtEdge(form)},
    acceptsAHeaderAlone => {for (final form in _forms) _cutToHeader(form)},
    namesAnotherError => {_noHeader},
    claimsNoMac => {_sizes},
    losesAByte => {for (final form in _forms) _roundTrip(form)},
    ignoresTheKey => {for (final form in _forms) _otherKey(form)},
    ignoresTheNonce => {for (final form in _forms) _otherObject(form)},
    ignoresThePlace ||
    ignoresTheBytes ||
    ignoresTheOrder => {for (final form in _forms) _changedChunk(form)},
    yieldsTooEarly => {for (final form in _forms) _nothingMore(form)},
    repeatsTheNonce => {for (final form in _forms) _fresh(form)},
    ignoresTheHeader => {for (final form in _forms) _editedHeader(form)},
    throwsAnError => {
      for (final form in _forms) ...[_cutToHeader(form), _cutAtEdge(form)],
    },
  };
}

/// A [FakeEncryptor] that breaks [fault].
final class _Broken extends FakeEncryptor {
  _Broken(this.fault) : super(streamChunkSize: 64);

  final _Fault fault;

  @override
  int get chunkMacSize => fault == _Fault.claimsNoMac ? 0 : super.chunkMacSize;

  @override
  Future<Uint8List> encryptBytes(
    Uint8List plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  }) async {
    final whole = await super.encryptBytes(plaintext, key);
    return fault == _Fault.headerAloneForEmpty && plaintext.isEmpty
        ? Uint8List.sublistView(whole, 0, headerSize)
        : whole;
  }

  @override
  Stream<List<int>> encryptStream(
    Stream<List<int>> plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  }) async* {
    if (fault != _Fault.headerAloneForEmpty) {
      yield* super.encryptStream(plaintext, key);
      return;
    }
    final all = BytesBuilder();
    await plaintext.forEach(all.add);
    yield await encryptBytes(all.takeBytes(), key);
  }

  @override
  Uint8List newNonce() =>
      fault == _Fault.repeatsTheNonce ? Uint8List(16) : super.newNonce();

  @override
  Uint8List macOf({
    required Object key,
    required Uint8List header,
    required int index,
    required bool last,
    required Uint8List body,
  }) => super.macOf(
    key: fault == _Fault.ignoresTheKey ? '' : key,
    header: switch (fault) {
      // Only the 16 bytes of its nonce are covered.
      _Fault.ignoresTheHeader => Uint8List.sublistView(header, 16),
      _Fault.ignoresTheNonce => Uint8List.sublistView(header, 0, 16),
      _ => header,
    },
    index: fault == _Fault.ignoresThePlace ? 0 : index,
    last: fault != _Fault.ignoresFinality && last,
    body: switch (fault) {
      _Fault.ignoresTheBytes => Uint8List(0),
      _Fault.ignoresTheOrder => Uint8List.fromList(body)..sort(),
      _ => body,
    },
  );

  @override
  Stream<List<int>> decryptStream(
    Stream<List<int>> ciphertext,
    Object key,
  ) async* {
    final all = BytesBuilder();
    await ciphertext.forEach(all.add);
    final cipher = all.takeBytes();
    // Hands the bytes out before it has checked them.
    if (fault == _Fault.yieldsTooEarly) yield cipher;
    yield await decryptBytes(cipher, key);
  }

  @override
  Future<Uint8List> decryptChunk(
    Uint8List chunkWithMac,
    Object key,
    Uint8List nonce,
    int chunkIndex, {
    required bool isFinalChunk,
  }) async {
    Future<Uint8List> as({required bool last}) => super.decryptChunk(
      chunkWithMac,
      key,
      nonce,
      chunkIndex,
      isFinalChunk: last,
    );
    if (fault == _Fault.throwsAnError) {
      try {
        return await as(last: isFinalChunk);
      } on ChunkVerificationError {
        throw const FormatException('the chunk does not verify');
      }
    }
    final plain = await as(last: isFinalChunk);
    return fault == _Fault.losesAByte && plain.length > 1
        ? Uint8List.sublistView(plain, 1)
        : plain;
  }

  @override
  Future<Uint8List> decryptBytes(Uint8List ciphertext, Object key) async =>
      fault == _Fault.acceptsAHeaderAlone && ciphertext.length == headerSize
      ? Uint8List(0)
      : await super.decryptBytes(ciphertext, key);

  @override
  EncryptionHeader parseHeader(Uint8List headerBytes) {
    if (fault != _Fault.namesAnotherError) {
      return super.parseHeader(headerBytes);
    }
    try {
      return super.parseHeader(headerBytes);
    } on InvalidHeaderError {
      throw const FormatException('no header');
    }
  }
}

Set<String> _failedOf(ConformanceReport report) => {
  for (final result in report.failures) result.name,
};

void runObjectEncryptorBattery() {
  group('the encryptor contract', () {
    final encryptors = <String, ObjectEncryptor Function()>{
      'the fake of the tests': FakeEncryptor.new,
      'the fake of the tests in small chunks': () =>
          FakeEncryptor(streamChunkSize: 7),
      'the fake that cuts its stream anew': () =>
          ReshapingEncryptor(shape: EncryptedStreamShape.headerSplit),
    };
    for (final MapEntry(key: name, value: create) in encryptors.entries) {
      for (final check in ObjectEncryptorConformance(
        create: create,
        encryptionKey: 'key',
        otherEncryptionKey: 'other',
      ).checks) {
        test('$name: ${check.name}', check.run, timeout: t(30));
      }
    }

    test('the encryptor of the compat runs keeps every promise but those its '
        '1.0.0 bytes cannot keep', () async {
      final report = await const ObjectEncryptorConformance(
        create: TestObjectEncryptorV2.new,
        encryptionKey: testEncryptionKey,
        otherEncryptionKey: 'other',
      ).run();
      expect(_failedOf(report), {
        for (final form in _forms) ...[
          _cutAtEdge(form),
          _editedHeader(form),
          _fresh(form),
          _changedChunk(form),
          _otherObject(form),
          _otherKey(form),
        ],
      });
    }, timeout: t(30));

    for (final fault in _Fault.values) {
      test(
        'an encryptor with ${fault.name} fails its checks by name',
        () async {
          final report = await ObjectEncryptorConformance(
            create: () => _Broken(fault),
            encryptionKey: 'key',
            otherEncryptionKey: 'other',
          ).run();
          expect(_failedOf(report), containsAll(fault.fails));
          expect(report.passed, isFalse);
        },
        timeout: t(30),
      );
    }
  });
}
