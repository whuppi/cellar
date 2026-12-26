/// What a sealed object is in a store, pinned: the text of its seal entry for
/// the data key and the salts of the format's vectors, and the whole record that
/// holds it, as each store writes one. A change of a byte here is a change of a
/// stored format. Platform-blind: a runner gives the store, a way to its raw
/// record, and the text that record has.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_grant.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_header.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_keys.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_stream.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_wrap.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/rules/reserved_metadata.dart' show metaSeal;
import 'package:test/test.dart';

import '../harness/forwarding_part_store.dart';
import '../harness/sha256.dart';
import '../harness/test_seal_ciphers.dart';
import '../harness/timeouts.dart';

/// A store under test: its backend, its raw record of a key as text, and what
/// releases it.
typedef SealedDisk = ({
  StorageBackend store,
  Future<String> Function(String key) record,
  Future<void> Function() close,
});

/// The entry of the object below: layout 1, the header, and the grant, each
/// field in base64url without padding.
const String _pinnedEntry =
    '1.'
    'Y2xyUwEBDACgoaKjpKWmp6ipqqusra6vv5VZQyjrDs170zdjRLEFsfj0MbEkMbHjNdaEra1FVR0'
    '.'
    'AQEBAmsxwMHCw8TFxsfIycrLzM3Oz9DR0tPU1dbX2Nna29zd3t8t78h5hyCVSQuRS4ClUuqPhIT_'
    'xOp-vB4y3hxisH8zuoKhsbWfmcqI7o7RI7TiWDA';

/// The header in that entry: the mark, version 1, cipher 1, exponent 12, no
/// flag, the salt, the commitment.
const String _pinnedHeader =
    '636c7253'
    '01'
    '01'
    '0c'
    '00'
    'a0a1a2a3a4a5a6a7a8a9aaabacadaeaf'
    'bf95594328eb0ecd7bd3376344b105b1f8f431b12431b1e335d684adad45551d';

/// The SHA-256 of the body: 4,097 bytes in two chunks, and the end mark.
const String _pinnedBody =
    '69e777ae3e57b5a3624d92d422b5692cf183e4b3ef9ef6bbfb0cd7be243e5978';

/// The CRC-32 of the body, which a store with checksums keeps beside it.
const String _pinnedCrc = 'b0c664b2';

const String _bucket = 'photos';
const String _key = 'user/u1/a.jpg';
const String _contentType = 'image/jpeg';
const Map<String, String> _metadata = {'album': 'x'};

Uint8List _run(int first, int length) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) first + i]);

final Uint8List _wrappingKey = _run(0x40, 32);
final Uint8List _plaintext = Uint8List.fromList([
  for (var i = 0; i < 4097; i++) i % 251,
]);

String _hex(Uint8List bytes) =>
    [for (final byte in bytes) byte.toRadixString(16).padLeft(2, '0')].join();

/// A source of bytes that begins at a value and counts up.
final class _Counted implements Random {
  _Counted(this._next);

  int _next;

  @override
  int nextInt(int max) => _next++ % max;

  @override
  bool nextBool() => throw UnsupportedError('nextBool');

  @override
  double nextDouble() => throw UnsupportedError('nextDouble');
}

/// The body of [_plaintext] sealed under [dataKey] for an object with [header],
/// as the format's writing section says.
Future<Uint8List> _bodyFor(Uint8List dataKey, SealHeader header) async {
  final prk = sealPrk(dataKey, header.salt);
  final chunkKey = await testAes256Gcm.importKey(
    sealChunkKeyBytes(prk, header.head8),
  );
  final out = BytesBuilder(copy: false);
  await sealStream(
    Stream.value(_plaintext),
    cipher: testAes256Gcm,
    chunkKey: chunkKey,
    chunkExponent: header.chunkExponent,
  ).forEach(out.add);
  return out.takeBytes();
}

/// The object of the vectors, made by the codec: its entry and its body.
Future<({String entry, Uint8List body})> _vectorObject() async {
  final dataKey = _run(0, 32);
  final salt = _run(0xa0, 16);
  final head8 = sealHead8(cipherId: 1, chunkExponent: 12);
  final header = SealHeader(
    cipherId: 1,
    chunkExponent: 12,
    salt: salt,
    commitment: sealCommitment(sealPrk(dataKey, salt), head8),
  );
  final grant = await sealDataKey(
    cipher: testAes256Gcm,
    wrappingKeyBytes: _wrappingKey,
    wrappingKeyId: 'k1',
    dataKey: dataKey,
    header: header,
    place: const ObjectPlace(bucket: _bucket, key: _key),
    random: _Counted(0xc0),
  );
  return (
    entry: SealEntry(header: header, grant: grant).encode(),
    body: await _bodyFor(dataKey, header),
  );
}

/// [record] with each value that is new at every write replaced by its name, a
/// token's length beside it. Every other character stays, so the text pins the
/// fields, their order and their spelling. A value of another form stays too, and
/// fails the comparison.
String maskedRecord(String record) => record
    .replaceAllMapped(
      RegExp('"rev":"r([0-9a-f]+)"'),
      (match) => '"rev":"<rev ${match[1]!.length}>"',
    )
    .replaceAllMapped(
      RegExp('"(generation|lease)":"([0-9a-f]+)"'),
      (match) => '"${match[1]}":"<token ${match[2]!.length}>"',
    )
    .replaceAllMapped(
      RegExp(r'"(modified|writtenAt)":\d{13,16}\b'),
      (match) => '"${match[1]}":<time>',
    );

/// The pins over the store [open] makes, whose record of the object has the text
/// [pinned], with `<seal>` where the entry stands and `<crc>` where the store
/// keeps the checksum of the body. [stamped] is what a rewrite of cellar's own
/// names makes of a record beside the names, where a store changes more.
void runSealedOnDiskBattery(
  String label,
  Future<SealedDisk> Function() open, {
  required String pinned,
  String Function(String record)? stamped,
}) {
  group('frozen: what a sealed object is on disk — $label', () {
    late SealedDisk disk;

    setUp(() async => disk = await open());
    tearDown(() => disk.close());

    test('the record of the object of the vectors, byte for byte', () async {
      final (:entry, :body) = await _vectorObject();
      expect(entry, _pinnedEntry);
      expect(sha256Hex(body), _pinnedBody);

      await disk.store.writeStream(
        _key,
        Stream.value(body),
        const WriteOptions(
          contentType: _contentType,
          metadata: {..._metadata, metaSeal: _pinnedEntry},
        ),
      );

      expect(
        maskedRecord(await disk.record(_key)),
        pinned
            .replaceAll('<seal>', _pinnedEntry)
            .replaceAll('<crc>', _pinnedCrc),
      );
      expect(sha256Hex(await disk.store.read(_key)), _pinnedBody);
    }, timeout: t(20));

    test('an object the layer writes has that record, but for its entry, and '
        'the body its entry stands for', () async {
      final wrappingKeys = WrappingKeys.single(WrappingKey('k1', _wrappingKey));
      final layer = EncryptedBackend(
        inner: disk.store,
        bucket: _bucket,
        encryption: CellarEncryption(
          cipher: testAes256Gcm,
          wrappingKeys: wrappingKeys,
          chunkSize: 4096,
        ),
      );
      await layer.write(
        _key,
        _plaintext,
        const WriteOptions(contentType: _contentType, metadata: _metadata),
      );

      final stored = (await disk.store.head(_key))!.metadata;
      final text = stored[metaSeal]!;
      expect(text, hasLength(_pinnedEntry.length));
      expect(
        maskedRecord(await disk.record(_key)),
        pinned
            .replaceAll('<seal>', text)
            .replaceAll(
              '<crc>',
              Crc32.text(Crc32.of(await disk.store.read(_key))),
            ),
      );

      final entry = SealEntry.of(stored)!;
      expect(entry.encode(), text);
      expect(_hex(entry.header.bytes).substring(0, 16), '636c725301010c00');
      final dataKey = await openDataKey(
        cipher: testAes256Gcm,
        wrappingKeyBytes: _wrappingKey,
        grant: entry.grant,
        header: entry.header,
        place: const ObjectPlace(bucket: _bucket, key: _key),
      );
      expect(
        await disk.store.read(_key),
        await _bodyFor(dataKey, entry.header),
      );
    }, timeout: t(20));

    test('a copy onto its own key changes the grant in that record, and no '
        'other character of it', () async {
      final (:entry, :body) = await _vectorObject();
      await disk.store.writeStream(
        _key,
        Stream.value(body),
        WriteOptions(
          contentType: _contentType,
          metadata: {..._metadata, metaSeal: entry},
        ),
      );
      final before = await disk.record(_key);
      final etag = (await disk.store.head(_key))!.etag;

      final newKey = _run(0x70, 32);
      final layer = EncryptedBackend(
        inner: disk.store,
        bucket: _bucket,
        encryption: CellarEncryption(
          cipher: testAes256Gcm,
          wrappingKeys: WrappingKeys.ring(
            current: WrappingKey('k2', newKey),
            retired: [WrappingKey('k1', _wrappingKey)],
          ),
        ),
      );
      await layer.copy(_key, _key);

      final stored = (await disk.store.head(_key))!;
      final text = stored.metadata[metaSeal]!;
      // Nothing is masked: the rev, the times and the generation stay too.
      expect(
        await disk.record(_key),
        (stamped?.call(before) ?? before).replaceAll(entry, text),
      );
      expect(stored.etag, etag);
      expect(sha256Hex(await disk.store.read(_key)), _pinnedBody);

      final [layout, header, grant] = text.split('.');
      final [layoutBefore, headerBefore, grantBefore] = entry.split('.');
      expect(layout, layoutBefore);
      expect(header, headerBefore);
      expect(grant, hasLength(grantBefore.length));
      expect(grant, isNot(grantBefore));

      final was = SealEntry.of({metaSeal: entry})!;
      final now = SealEntry.of(stored.metadata)!;
      expect(
        sealIdOf(now.header.commitment, now.runsBytes),
        sealIdOf(was.header.commitment, was.runsBytes),
      );
      expect(now.grant.wrappingKeyId, 'k2');
      expect(now.grant.cipherId, was.grant.cipherId);
      expect(now.grant.hasRuns, isFalse);
      expect(now.grant.salt, isNot(was.grant.salt));

      Future<Uint8List> opened(Uint8List key, ObjectPlace place) => openDataKey(
        cipher: testAes256Gcm,
        wrappingKeyBytes: key,
        grant: now.grant,
        header: now.header,
        place: place,
      );
      const here = ObjectPlace(bucket: _bucket, key: _key);
      expect(await opened(newKey, here), _run(0, 32));
      for (final (key, place) in [
        (_wrappingKey, here),
        (newKey, const ObjectPlace(bucket: _bucket, key: 'user/u1/b.jpg')),
        (newKey, const ObjectPlace(bucket: 'photo', key: _key)),
      ]) {
        await expectLater(
          opened(key, place),
          throwsA(isA<SealAuthenticationError>()),
        );
      }
      expect(await layer.read(_key), _plaintext);
    }, timeout: t(20));

    test('the layer opens the object of the vectors', () async {
      final (:entry, :body) = await _vectorObject();
      await disk.store.write(
        _key,
        body,
        WriteOptions(metadata: {metaSeal: entry}),
      );
      final layer = EncryptedBackend(
        inner: disk.store,
        bucket: _bucket,
        encryption: CellarEncryption.withKey(
          testAes256Gcm,
          _wrappingKey,
          wrappingKeyId: 'k1',
        ),
      );
      expect(await layer.read(_key), _plaintext);
    }, timeout: t(20));
  });
}

/// The record of a sealed object in a part store.
const String sealedPartRecord =
    '{"v":1,"rev":"<rev 24>","generation":"<token 32>",'
    '"partCount":2,"partSize":4096,"size":4145,"contentType":"image/jpeg",'
    '"metadata":{"album":"x","cellar.enc.seal":"<seal>"},"writtenAt":<time>}';

/// A part store in memory whose records are read as their text.
Future<SealedDisk> openSealedParts() async {
  final parts = ForwardingPartStore.memory();
  final engine = PartStoreBackend(store: parts, partSize: 4096);
  return (
    store: engine,
    record: (String key) async =>
        utf8.decode((await parts.readRecord(key))!.value),
    close: engine.dispose,
  );
}

/// The pins of the entry alone.
void runSealEntryPins() {
  test('frozen: the header in the pinned seal entry, byte for byte', () {
    final entry = SealEntry.of(const {metaSeal: _pinnedEntry})!;
    expect(_hex(entry.header.bytes), _pinnedHeader);
    expect(
      _hex(entry.grant.encode()),
      startsWith('01010102${_hex(utf8.encode('k1'))}'),
    );
    expect(entry.runs, isEmpty);
    expect(entry.encode(), _pinnedEntry);
  });
}
