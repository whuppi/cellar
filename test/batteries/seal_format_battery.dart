/// The seal format with no storage: the codec, the stream and the self-test of
/// a cipher, against vectors a second program wrote. Platform-blind.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_constants.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_frame.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_grant.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_header.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_keys.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_nonce.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_problem.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_stream.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_wrap.dart';
import 'package:cellar/src/decorators/encrypted/sealed/cipher_self_test.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/testing/seal_cipher/seal_vectors.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:test/test.dart';

import '../harness/faulty_ciphers.dart';
import '../harness/test_seal_ciphers.dart';
import '../harness/timeouts.dart';
import '../vectors/seal_1.dart';

typedef _Json = Map<String, Object?>;

final _Json _vectors = jsonDecode(sealVectorsJson) as _Json;
final _Json _refusals = jsonDecode(sealRefusalsJson) as _Json;
final _Json _resumes = jsonDecode(sealResumesJson) as _Json;

final Map<int, SealCipher> _ciphers = {
  for (final cipher in goodCiphers) cipher.id: cipher,
};

final Uint8List _dataKey = _unhex(_vectors['dataKey']! as String);
final Uint8List _wrappingKey = _unhex(_vectors['wrappingKey']! as String);
const _place = ObjectPlace(bucket: 'photos', key: 'user/u1/a.jpg');

List<_Json> _rows(_Json file, String name) =>
    (file[name]! as List<Object?>).cast<_Json>();

String _hex(List<int> bytes) =>
    [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();

Uint8List _unhex(String text) => Uint8List.fromList([
  for (var i = 0; i < text.length; i += 2)
    int.parse(text.substring(i, i + 2), radix: 16),
]);

Uint8List _plaintext(int length) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) i % 251]);

Uint8List _flipped(Uint8List bytes, int index) =>
    Uint8List.fromList(bytes)..[index] ^= 1;

/// Answers the bytes it was given, in order: the salt of a vector's grant.
final class _FixedRandom implements Random {
  _FixedRandom(this._bytes);

  final List<int> _bytes;
  int _next = 0;

  @override
  int nextInt(int max) => _bytes[_next++];

  @override
  bool nextBool() => throw UnimplementedError();

  @override
  double nextDouble() => throw UnimplementedError();
}

List<SealRun> _runsOf(Object? rows) => [
  for (final row in (rows! as List<Object?>).cast<_Json>())
    SealRun(start: row['start']! as int, salt: _unhex(row['salt']! as String)),
];

/// The header of a new object with the data key of the vectors.
SealHeader _header({
  int cipher = 1,
  int exponent = 12,
  Uint8List? salt,
  Uint8List? dataKey,
}) {
  final salted = salt ?? _unhex('a0a1a2a3a4a5a6a7a8a9aaabacadaeaf');
  final prk = sealPrk(dataKey ?? _dataKey, salted);
  return SealHeader(
    cipherId: cipher,
    chunkExponent: exponent,
    salt: salted,
    commitment: sealCommitment(
      prk,
      sealHead8(cipherId: cipher, chunkExponent: exponent),
    ),
  );
}

/// The imported chunk key of each run of an object.
Future<List<CipherKey>> _keysOf(
  SealHeader header,
  List<SealRun> runs, {
  Uint8List? dataKey,
}) async {
  final prk = sealPrk(dataKey ?? _dataKey, header.salt);
  final cipher = _ciphers[header.cipherId]!;
  return [
    await cipher.importKey(sealChunkKeyBytes(prk, header.head8)),
    for (final (i, run) in runs.indexed)
      await cipher.importKey(
        sealChunkKeyBytes(prk, header.head8, run: i + 1, runSalt: run.salt),
      ),
  ];
}

Uint8List _joined(List<List<int>> parts) =>
    Uint8List.fromList([for (final part in parts) ...part]);

/// The events of a sealed body of [plaintext] at exponent 12, in cipher 2.
Future<List<Uint8List>> _sealedEvents(Stream<List<int>> plaintext) async =>
    sealStream(
      plaintext,
      cipher: testChaCha20Poly1305,
      chunkKey: (await _keysOf(_header(cipher: 2), const [])).single,
      chunkExponent: 12,
    ).toList();

/// Opens [body] as run 0 of cipher 2: the plaintext released, and the error the
/// stream ended with.
Future<(Uint8List, Object?)> _opened(
  Uint8List body, {
  SealFrame? frame,
  SealCipher? cipher,
}) async {
  final key = (await _keysOf(_header(cipher: 2), const [])).single;
  final released = <int>[];
  Object? failure;
  try {
    await for (final part in openBody(
      Stream.value(body),
      cipher: cipher ?? testChaCha20Poly1305,
      keyOf: (_) => key,
      lastKey: key,
      frame: frame ?? sealFrame(storedLength: body.length, chunkExponent: 12)!,
    )) {
      released.addAll(part);
    }
  } catch (error) {
    failure = error;
  }
  return (Uint8List.fromList(released), failure);
}

Matcher _problem(SealProblemKind kind, {int? found}) => isA<SealProblem>()
    .having((p) => p.kind, 'kind', kind)
    .having((p) => p.found, 'found', found);

final Matcher _isEndFailure = isA<SealEndFailure>();

Matcher _isChunkFailure(int index) =>
    isA<SealChunkFailure>().having((f) => f.index, 'index', index);

/// The outcome of a read of [row], as the refusals file writes it: the whole
/// object, or the range that is its byte 0.
Future<_Json> _read(_Json row, {required bool whole}) async {
  final SealEntry? entry;
  try {
    entry = SealEntry.of((row['metadata']! as _Json).cast<String, String>());
  } on SealProblem catch (problem) {
    return {
      'outcome': problem.kind.name,
      if (problem.found != null) 'found': problem.found,
    };
  }
  if (entry == null) return {'outcome': 'notSealed'};
  final frame = sealFrame(
    storedLength: row['storedLength']! as int,
    chunkExponent: entry.header.chunkExponent,
  );
  if (frame == null ||
      (entry.runs.isNotEmpty && entry.runs.last.start > frame.chunkCount)) {
    return {'outcome': 'frame'};
  }
  final cipher = _ciphers[entry.header.cipherId]!;
  final List<CipherKey> keys;
  try {
    final dataKey = await openDataKey(
      cipher: _ciphers[entry.grant.cipherId]!,
      wrappingKeyBytes: _wrappingKey,
      grant: entry.grant,
      header: entry.header,
      place: ObjectPlace(
        bucket: row['bucket']! as String,
        key: row['key']! as String,
      ),
      runs: entry.runs,
    );
    keys = await _keysOf(entry.header, entry.runs, dataKey: dataKey);
  } on SealAuthenticationError {
    return {'outcome': 'grant'};
  } on SealCommitmentFailure {
    return {'outcome': 'commitment'};
  } on ArgumentError {
    return {'outcome': 'illFormedPlace'};
  }
  final base = (_refusals['bases']! as _Json)[row['base']]! as _Json;
  final body = base64.decode((row['body'] ?? base['body'])! as String);
  try {
    if (whole) {
      await openBody(
        Stream.value(body),
        cipher: cipher,
        keyOf: (index) => keys[entry!.runOf(index)],
        lastKey: keys.last,
        frame: frame,
      ).drain<void>();
    } else {
      final chunks = frame.chunkCount;
      if (chunks > 0) {
        final span = frame.chunkSpan(frame.chunkOf(0));
        await openChunk(
          cipher: cipher,
          chunkKey: keys[entry.runOf(0)],
          index: 0,
          sealed: Uint8List.sublistView(
            body,
            span.offset,
            span.offset + span.length,
          ),
        );
      }
      // A range that touches the last chunk proves the end too.
      if (chunks <= 1) {
        await openEndMark(
          cipher: cipher,
          chunkKey: keys.last,
          chunkCount: chunks,
          sealed: Uint8List.sublistView(
            body,
            frame.endMarkOffset,
            frame.storedLength,
          ),
        );
      }
    }
  } on SealChunkFailure catch (failure) {
    return {'outcome': 'chunk', 'index': failure.index};
  } on SealEndFailure {
    return {'outcome': 'end'};
  }
  return {'outcome': 'opens'};
}

/// The table a write that continues at [start] stores, or null when it is a
/// new write: the writer's third and fourth rule.
List<SealRun>? _resumed(List<SealRun> table, int start, Uint8List salt) {
  if (start == 0) return null;
  final next = [
    for (final run in table)
      if (run.start < start) run,
    SealRun(start: start, salt: salt),
  ];
  return next.length > sealMaxRuns ? null : next;
}

/// Cipher 2, where every call that opens throws a [StateError].
final class _FailingCipher implements SealCipher {
  @override
  int get id => 2;

  @override
  int get nonceLength => 12;

  @override
  FutureOr<CipherKey> importKey(Uint8List keyBytes) =>
      testChaCha20Poly1305.importKey(keyBytes);

  @override
  FutureOr<Uint8List> seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) => testChaCha20Poly1305.seal(cipherKey, nonce, plaintext, associatedData);

  @override
  FutureOr<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) => throw StateError('the module is gone');
}

/// Cipher 2, which records the list and a copy of every key it imports.
final class _RecordingCipher implements SealCipher {
  final List<Uint8List> given = [];
  final List<Uint8List> copies = [];

  @override
  int get id => 2;

  @override
  int get nonceLength => 12;

  @override
  Future<CipherKey> importKey(Uint8List keyBytes) async {
    given.add(keyBytes);
    copies.add(Uint8List.fromList(keyBytes));
    return testChaCha20Poly1305.importKey(copies.last);
  }

  @override
  Future<Uint8List> seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) async {
    expect(given.last, copies.last, reason: 'overwritten before the call');
    await null;
    expect(given.last, copies.last, reason: 'overwritten during the call');
    return testChaCha20Poly1305.seal(
      cipherKey,
      nonce,
      plaintext,
      associatedData,
    );
  }

  @override
  Future<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) async {
    await null;
    expect(given.last, copies.last, reason: 'overwritten during the call');
    return testChaCha20Poly1305.open(cipherKey, nonce, sealed, associatedData);
  }
}

void runSealFormatBattery() {
  group('seal format', () {
    _vectorTests();
    _frameTests();
    _streamTests();
    _entryTests();
    _wrapTests();
    _cipherTests();
  });
}

void _vectorTests() {
  for (final row in _rows(_vectors, 'objects')) {
    test('vector: ${row['name']}', () async {
      final cipher = _ciphers[row['suite']! as int]!;
      final exponent = row['chunkExponent']! as int;
      final length = row['plaintextLength']! as int;
      final runs = _runsOf(row['runs']);
      final salt = _unhex(row['headerSalt']! as String);

      final head = sealHead8(cipherId: cipher.id, chunkExponent: exponent);
      final prk = sealPrk(_dataKey, salt);
      final commitment = sealCommitment(prk, head);
      expect(_hex(prk), row['prk']);
      expect(_hex(commitment), row['commitment']);
      final header = SealHeader(
        cipherId: cipher.id,
        chunkExponent: exponent,
        salt: salt,
        commitment: commitment,
      );
      expect(_hex(header.bytes), row['header']);
      expect([
        _hex(sealChunkKeyBytes(prk, head)),
        for (final (i, run) in runs.indexed)
          _hex(sealChunkKeyBytes(prk, head, run: i + 1, runSalt: run.salt)),
      ], row['chunkKeys']);

      final grantSalt = _unhex(_vectors['grantSalt']! as String);
      final grant = await sealDataKey(
        cipher: cipher,
        wrappingKeyBytes: _wrappingKey,
        wrappingKeyId: _vectors['wrappingKeyId']! as String,
        dataKey: _dataKey,
        header: header,
        place: _place,
        runs: runs,
        random: _FixedRandom(grantSalt),
      );
      expect(
        _hex(sealGrantKeyBytes(_wrappingKey, grantSalt, cipher.id)),
        row['grantKey'],
      );
      expect(
        _hex(
          sealGrantAssociatedData(
            grant: grant,
            header: header,
            place: _place,
            runs: runs,
          ),
        ),
        row['grantAssociatedData'],
      );
      expect(_hex(grant.encode()), row['grant']);
      final entry = SealEntry(header: header, grant: grant, runs: runs);
      expect(_hex(entry.runsBytes), row['runTable']);
      expect(entry.encode(), row['entry']);
      expect(_hex(sealIdOf(commitment, entry.runsBytes)), row['sealId']);

      // The body: sealStream writes run 0 alone, so a body with more runs is
      // put together here, chunk by chunk.
      final keys = await _keysOf(header, runs);
      final plaintext = _plaintext(length);
      final events = runs.isEmpty
          ? await sealStream(
              Stream.value(plaintext),
              cipher: cipher,
              chunkKey: keys.single,
              chunkExponent: exponent,
            ).toList()
          : [
              for (var i = 0; i * header.chunkSize < length; i++)
                await cipher.seal(
                  keys[entry.runOf(i)],
                  sealNonce(cipher.nonceLength, i, last: false),
                  Uint8List.sublistView(
                    plaintext,
                    i * header.chunkSize,
                    min((i + 1) * header.chunkSize, length),
                  ),
                  Uint8List(0),
                ),
              await cipher.seal(
                keys.last,
                sealNonce(
                  cipher.nonceLength,
                  (length + header.chunkSize - 1) ~/ header.chunkSize,
                  last: true,
                ),
                Uint8List(0),
                Uint8List(0),
              ),
            ];
      for (final chunk in _rows(row, 'chunks')) {
        final index = chunk['index']! as int;
        final sealed = events[index];
        expect(
          _hex(sealNonce(cipher.nonceLength, index, last: false)),
          chunk['nonce'],
        );
        expect(_hex(sealed.sublist(0, 16)), chunk['first16']);
        expect(_hex(sealed.sublist(sealed.length - 16)), chunk['tag']);
        expect(sha256.convert(sealed).toString(), chunk['sha256']);
      }
      expect(_hex(events.last), row['endMark']);
      final body = _joined(events);
      expect(body.length, row['storedLength']);
      expect(
        sealStoredLength(plaintextLength: length, chunkExponent: exponent),
        row['storedLength'],
      );
      expect(sha256.convert(body).toString(), row['bodySha256']);

      // And back.
      final read = SealEntry.of({'cellar.enc.seal': row['entry']! as String})!;
      expect(
        await openDataKey(
          cipher: cipher,
          wrappingKeyBytes: _wrappingKey,
          grant: read.grant,
          header: read.header,
          place: _place,
          runs: read.runs,
        ),
        _dataKey,
      );
      final opened = await openBody(
        Stream.value(body),
        cipher: cipher,
        keyOf: (index) => keys[read.runOf(index)],
        lastKey: keys.last,
        frame: sealFrame(storedLength: body.length, chunkExponent: exponent)!,
      ).toList();
      expect(sha256.convert(_joined(opened)), sha256.convert(plaintext));
      expect(opened.length, events.length - 1);
    }, timeout: t(60));
  }

  test('vector: a table with a start above 2^32', () {
    for (final row in _rows(_vectors, 'tables')) {
      final runs = _runsOf(row['runs']);
      expect(_hex(encodeSealRuns(runs)), row['runTable']);
      final read = parseSealRuns(_unhex(row['runTable']! as String));
      expect([for (final run in read) run.start], [4294967301]);
      expect(read.single.salt, runs.single.salt);
    }
  });

  test('vector: the longest entry', () async {
    final row = _vectors['longestEntry']! as _Json;
    final runs = _runsOf(row['runs']);
    final grantSalt = _unhex(_vectors['grantSalt']! as String);
    final header = SealHeader.parse(_unhex(row['header']! as String));
    final grant = await sealDataKey(
      cipher: _ciphers[row['grantSuite']! as int]!,
      wrappingKeyBytes: _wrappingKey,
      wrappingKeyId: row['wrappingKeyId']! as String,
      dataKey: _dataKey,
      header: header,
      place: _place,
      runs: runs,
      random: _FixedRandom(grantSalt),
    );
    expect(_hex(grant.encode()), row['grant']);
    expect(
      _hex(sealGrantKeyBytes(_wrappingKey, grantSalt, 3)),
      row['grantKey'],
    );
    expect(
      _hex(
        sealGrantAssociatedData(
          grant: grant,
          header: header,
          place: _place,
          runs: runs,
        ),
      ),
      row['grantAssociatedData'],
    );
    final entry = SealEntry(header: header, grant: grant, runs: runs);
    expect(_hex(entry.runsBytes), row['runTable']);
    expect(entry.encode(), row['entry']);
    final read = SealEntry.of({'cellar.enc.seal': entry.encode()})!;
    expect(read.encode(), row['entry']);
    expect(read.runs, hasLength(sealMaxRuns));
  });

  test('vector: the grants of one data key, each for its own place', () async {
    final rows = _rows(_vectors, 'grants');
    for (final row in rows) {
      Uint8List bytes(String name) => _unhex(row[name]! as String);
      final place = ObjectPlace(
        bucket: row['bucket']! as String,
        key: row['key']! as String,
      );
      final header = SealHeader.parse(bytes('header'));
      final grant = await sealDataKey(
        cipher: _ciphers[row['suite']! as int]!,
        wrappingKeyBytes: bytes('wrappingKey'),
        wrappingKeyId: row['wrappingKeyId']! as String,
        dataKey: _dataKey,
        header: header,
        place: place,
        random: _FixedRandom(bytes('grantSalt')),
      );
      expect(_hex(grant.encode()), row['grant'], reason: '${row['name']}');
      expect(
        _hex(
          sealGrantAssociatedData(
            grant: grant,
            header: header,
            place: place,
            runs: const [],
          ),
        ),
        row['grantAssociatedData'],
      );
      final entry = SealEntry(header: header, grant: grant);
      expect(entry.encode(), row['entry']);
      expect(_hex(sealIdOf(header.commitment, entry.runsBytes)), row['sealId']);
      expect(
        await openDataKey(
          cipher: _ciphers[row['suite']! as int]!,
          wrappingKeyBytes: bytes('wrappingKey'),
          grant: SealEntry.of({'cellar.enc.seal': row['entry']! as String})!
              .grant,
          header: header,
          place: place,
        ),
        _dataKey,
      );
    }
    expect({for (final row in rows) row['sealId']}, hasLength(1));
    expect({for (final row in rows) row['entry']}, hasLength(rows.length));
  });

  test('vector: the hints a carry keeps', () {
    for (final row in _rows(_vectors, 'hints')) {
      final metadata = (row['metadata']! as _Json).cast<String, String>();
      expect(
        carriedSealHints(metadata).keys.toList(),
        row['kept'],
        reason: '${row['name']}',
      );
    }
  });

  test('vector: the nonces', () {
    for (final row in _rows(_vectors, 'nonces')) {
      expect(
        _hex(
          sealNonce(
            row['nonceLength']! as int,
            row['counter']! as int,
            last: row['last']! as bool,
          ),
        ),
        row['nonce'],
        reason: '$row',
      );
    }
  });

  test('vector: an end mark at a counter above 2^32', () async {
    for (final row in _rows(_vectors, 'endMarks')) {
      final cipher = _ciphers[row['suite']! as int]!;
      final counter = row['counter']! as int;
      final key = await cipher.importKey(_unhex(row['chunkKey']! as String));
      final nonce = sealNonce(cipher.nonceLength, counter, last: true);
      final mark = await cipher.seal(key, nonce, Uint8List(0), Uint8List(0));
      expect(_hex(mark), row['endMark']);
      await openEndMark(
        cipher: cipher,
        chunkKey: key,
        chunkCount: counter,
        sealed: mark,
      );
    }
  });

  test('vector: the frames', () {
    for (final row in _rows(_vectors, 'frames')) {
      final frame = sealFrame(
        storedLength: row['storedLength']! as int,
        chunkExponent: row['chunkExponent']! as int,
      );
      expect(frame?.plaintextLength, row['plaintextLength'], reason: '$row');
      expect(frame?.chunkCount, row['chunkCount'], reason: '$row');
    }
  });

  for (final row in _rows(_refusals, 'codec')) {
    test('refusal: ${row['name']}', () async {
      expect(await _read(row, whole: true), row['wholeRead']);
      expect(await _read(row, whole: false), row['rangeRead']);
    }, timeout: t(30));
  }

  test('a record with only a hint is not sealed, for the codec', () {
    for (final row in _rows(_refusals, 'layer')) {
      final metadata = (row['metadata'] as _Json?)?.cast<String, String>();
      if (metadata == null || !metadata.containsKey('cellar.enc.hint.x')) {
        continue;
      }
      expect(SealEntry.of(metadata), isNull, reason: '${row['name']}');
    }
  });

  test('resumes: the table each row says, or a new write', () {
    for (final row in _rows(_resumes, 'rows')) {
      final result = _resumed(
        _runsOf(row['table']),
        row['start']! as int,
        _unhex(row['salt']! as String),
      );
      final stated = row['result'];
      if (stated is String) {
        expect(result, isNull, reason: '${row['name']}');
      } else {
        expect(
          _hex(encodeSealRuns(result!)),
          _hex(encodeSealRuns(_runsOf(stated))),
          reason: '${row['name']}',
        );
      }
    }
  });
}

void _frameTests() {
  test('a frame exists for exactly the lengths a sealed body has', () {
    final plaintextOf = {
      for (var n = 0; n <= 12288; n++)
        sealStoredLength(plaintextLength: n, chunkExponent: 12): n,
    };
    for (var length = 0; length <= 3 * 4112 + 40; length++) {
      final frame = sealFrame(storedLength: length, chunkExponent: 12);
      final n = plaintextOf[length];
      if (length >
          sealStoredLength(plaintextLength: 12288, chunkExponent: 12)) {
        // A fourth chunk: beyond the lengths of the map.
        expect(frame?.plaintextLength ?? 12289, greaterThan(12288));
        continue;
      }
      expect(frame?.plaintextLength, n, reason: '$length');
      if (frame == null) continue;
      expect(frame.storedLength, length);
      var offset = 0;
      for (var i = 0; i < frame.chunkCount; i++) {
        final span = frame.chunkSpan(i);
        expect(span.offset, offset);
        offset += span.length;
      }
      expect(offset, frame.endMarkOffset);
    }
  }, timeout: t(30));

  test('the largest plaintext has a frame, and one byte more has none', () {
    const most = 281474976710656;
    final stored = sealStoredLength(plaintextLength: most, chunkExponent: 24);
    expect(stored, 281475245146128);
    final frame = sealFrame(storedLength: stored, chunkExponent: 24)!;
    expect(frame.plaintextLength, most);
    expect(frame.chunkCount, 16777216);
    expect(frame.chunkSpan(16777215), (
      offset: 281475228368880,
      length: 16777232,
    ));
    expect(frame.chunkOf(most - 1), 16777215);
    final above = sealStoredLength(
      plaintextLength: most + 1,
      chunkExponent: 24,
    );
    expect(above, stored + 17);
    expect(sealFrame(storedLength: above, chunkExponent: 24), isNull);
  });

  test('a stored length above 2^49 has no frame', () {
    for (var exponent = 12; exponent <= 24; exponent++) {
      expect(
        sealFrame(storedLength: 562949953421313, chunkExponent: exponent),
        isNull,
      );
    }
  });

  test('a nonce is the counter in eleven bytes and the last-segment byte', () {
    expect(
      _hex(sealNonce(12, 5, last: false)),
      '0000000000000000000005'
      '00',
    );
    expect(
      _hex(sealNonce(24, 5, last: false)),
      '000000000000000000000000'
      '0000000000000000000005'
      '00',
    );
    expect(() => sealNonce(16, 5, last: false), throwsArgumentError);
    expect(() => sealNonce(12, -1, last: false), throwsArgumentError);
  });
}

void _streamTests() {
  test('the events of the source do not change the body', () async {
    final plaintext = _plaintext(10000);
    final whole = _joined(await _sealedEvents(Stream.value(plaintext)));
    for (final size in [1, 7, 4096, 5000]) {
      final events = [
        for (var i = 0; i < plaintext.length; i += size)
          plaintext.sublist(i, min(i + size, plaintext.length)),
      ];
      for (final shape in [
        events,
        [
          <int>[],
          for (final event in events) ...[event, <int>[]],
        ],
      ]) {
        final body = _joined(await _sealedEvents(Stream.fromIterable(shape)));
        expect(_hex(body), _hex(whole), reason: 'events of $size');
      }
    }
  }, timeout: t(30));

  test('a full chunk is emitted before the source goes on', () async {
    final source = StreamController<List<int>>();
    addTearDown(source.close);
    final key = (await _keysOf(_header(cipher: 2), const [])).single;
    final sealed = StreamIterator(
      sealStream(
        source.stream,
        cipher: testChaCha20Poly1305,
        chunkKey: key,
        chunkExponent: 12,
      ),
    );
    source.add(_plaintext(4096));
    expect(await sealed.moveNext(), isTrue);
    expect(sealed.current, hasLength(4112));
    unawaited(source.close());
    expect(await sealed.moveNext(), isTrue);
    expect(sealed.current, hasLength(16));
    expect(await sealed.moveNext(), isFalse);
  });

  test(
    'an empty source gives the end mark alone, which opens to nothing',
    () async {
      for (final source in [
        const Stream<List<int>>.empty(),
        Stream<List<int>>.value(const []),
      ]) {
        final body = _joined(await _sealedEvents(source));
        expect(body, hasLength(16));
        final (released, failure) = await _opened(body);
        expect(released, isEmpty);
        expect(failure, isNull);
      }
    },
  );

  test('sealStream is listened to once', () async {
    final stream = sealStream(
      const Stream.empty(),
      cipher: testChaCha20Poly1305,
      chunkKey: (await _keysOf(_header(cipher: 2), const [])).single,
      chunkExponent: 12,
    );
    await stream.drain<void>();
    expect(() => stream.listen(null), throwsStateError);
  });

  test('a paused listener pauses the source, and a cancel reaches a silent '
      'one', () async {
    final source = StreamController<List<int>>();
    addTearDown(source.close);
    final key = (await _keysOf(_header(cipher: 2), const [])).single;
    final cipher = _LastListCipher();
    late final StreamSubscription<Uint8List> listener;
    final first = Completer<void>();
    final second = Completer<void>();
    var events = 0;
    listener =
        sealStream(
          source.stream,
          cipher: cipher,
          chunkKey: key,
          chunkExponent: 12,
        ).listen((_) {
          events++;
          listener.pause();
          (first.isCompleted ? second : first).complete();
        });
    source.add(_plaintext(3 * 4096));
    await first.future;
    await eventLoopTurn();
    expect(events, 1);
    expect(cipher.seals, 1, reason: 'the second chunk is not sealed yet');
    expect(source.isPaused, isTrue);
    listener.resume();
    await second.future;
    await eventLoopTurn();
    expect(events, 2);
    expect(cipher.seals, 2);
    await listener.cancel();
    expect(source.hasListener, isFalse);

    final silent = StreamController<List<int>>();
    addTearDown(silent.close);
    final waiting = sealStream(
      silent.stream,
      cipher: testChaCha20Poly1305,
      chunkKey: key,
      chunkExponent: 12,
    ).listen(null);
    await eventLoopTurn();
    await waiting.cancel();
    expect(silent.hasListener, isFalse);
  });

  test('a plaintext above 2^48 bytes is refused, and one of 2^48 is '
      'read', () async {
    Future<void> seal(List<List<int>> events) async => sealStream(
      Stream.fromIterable(events),
      cipher: testChaCha20Poly1305,
      chunkKey: (await _keysOf(_header(cipher: 2), const [])).single,
      chunkExponent: 12,
    ).drain<void>();
    final refused = throwsA(
      isA<StateError>().having(
        (e) => e.message,
        'message',
        'plaintext above the seal format limit',
      ),
    );
    await expectLater(seal([_LongList(281474976710657)]), refused);
    await expectLater(
      seal([
        [1],
        _LongList(281474976710656),
      ]),
      refused,
      reason: 'the bytes before it count',
    );
    await expectLater(
      seal([_LongList(281474976710656)]),
      throwsA(isA<_WasRead>()),
    );
  });

  test('an error of the source ends the body with it', () async {
    final source = StreamController<List<int>>()
      ..add(_plaintext(5000))
      ..addError(const FormatException('broken'));
    addTearDown(source.close);
    final events = <Uint8List>[];
    Object? failure;
    try {
      await for (final event in sealStream(
        source.stream,
        cipher: testChaCha20Poly1305,
        chunkKey: (await _keysOf(_header(cipher: 2), const [])).single,
        chunkExponent: 12,
      )) {
        events.add(event);
      }
    } catch (error) {
      failure = error;
    }
    expect(failure, isA<FormatException>());
    expect(events, hasLength(1), reason: 'the full chunk, and no end mark');
    expect(source.hasListener, isFalse);
  });

  test('the plaintext the stream held is zeros when it is done', () async {
    final cipher = _LastListCipher();
    await sealStream(
      Stream.value(_plaintext(100)),
      cipher: cipher,
      chunkKey: (await _keysOf(_header(cipher: 2), const [])).single,
      chunkExponent: 12,
    ).drain<void>();
    expect(cipher.plaintext, everyElement(0));
    expect(cipher.plaintext, hasLength(100));
  });

  test('a body that is not the one sealed never ends cleanly', () async {
    final events = await _sealedEvents(Stream.value(_plaintext(9000)));
    final body = _joined(events);
    final plaintext = _plaintext(9000);
    final [first, second, third, end] = events;

    final (whole, failure) = await _opened(body);
    expect(failure, isNull);
    expect(whole, plaintext);

    for (final (name, changed, released, matcher) in [
      (
        'cut at a chunk edge',
        _joined([first, second]),
        4096,
        _isChunkFailure(1),
      ),
      ('cut inside a chunk', body.sublist(0, 6000), 4096, _isChunkFailure(1)),
      (
        'a byte added',
        _joined([
          body,
          [0],
        ]),
        8192,
        _isChunkFailure(2),
      ),
      (
        'two chunks swapped',
        _joined([second, first, third, end]),
        0,
        _isChunkFailure(0),
      ),
      (
        'the last chunk gone',
        _joined([first, second, end]),
        8192,
        _isEndFailure,
      ),
    ]) {
      final (got, error) = await _opened(changed);
      expect(error, matcher, reason: name);
      expect(got, plaintext.sublist(0, released), reason: name);
    }
    expect(sealFrame(storedLength: 0, chunkExponent: 12), isNull);
    final (none, cut) = await _opened(
      Uint8List(0),
      frame: sealFrame(storedLength: body.length, chunkExponent: 12),
    );
    expect(none, isEmpty);
    expect(cut, _isEndFailure);
  });

  test('a source one byte longer or shorter than its frame fails at the '
      'end', () async {
    final body = _joined(await _sealedEvents(Stream.value(_plaintext(5000))));
    final frame = sealFrame(storedLength: body.length, chunkExponent: 12)!;
    final (_, longer) = await _opened(
      _joined([
        body,
        [0],
      ]),
      frame: frame,
    );
    expect(longer, _isEndFailure);
    final (_, shorter) = await _opened(
      body.sublist(0, body.length - 1),
      frame: frame,
    );
    expect(shorter, _isEndFailure);
    final (released, inside) = await _opened(
      body.sublist(0, body.length - 17),
      frame: frame,
    );
    expect(inside, _isEndFailure);
    expect(released, hasLength(4096), reason: 'no byte of the last chunk');
  });

  test('each chunk opens under the key of its run alone', () async {
    final bases = _refusals['bases']! as _Json;
    final base = bases['runs A']! as _Json;
    final body = base64.decode(base['body']! as String);
    final entry = SealEntry.of({'cellar.enc.seal': base['entry']! as String})!;
    final keys = await _keysOf(entry.header, entry.runs);
    final frame = sealFrame(storedLength: body.length, chunkExponent: 12)!;
    Future<Uint8List> open(List<CipherKey> keys) async => _joined(
      await openBody(
        Stream.value(body),
        cipher: testAes256Gcm,
        keyOf: (index) => keys[entry.runOf(index)],
        lastKey: keys.last,
        frame: frame,
      ).toList(),
    );
    expect(await open(keys), _plaintext(8193));
    await expectLater(
      open([keys[0], keys[2], keys[1]]),
      throwsA(_isChunkFailure(1)),
    );
  }, timeout: t(30));

  test('the end mark is under the key of the last run, also of one with no '
      'chunk', () async {
    for (final cipher in [
      testAes256Gcm,
      testChaCha20Poly1305,
      testXChaCha20Poly1305,
    ]) {
      final row = _rows(
        _vectors,
        'objects',
      ).singleWhere((row) => row['name'] == 'suite ${cipher.id}, runs B');
      final entry = SealEntry.of({'cellar.enc.seal': row['entry']! as String})!;
      final keys = await _keysOf(entry.header, entry.runs);
      final mark = _unhex(row['endMark']! as String);
      Future<void> open(CipherKey key) => openEndMark(
        cipher: cipher,
        chunkKey: key,
        chunkCount: 2,
        sealed: mark,
      );
      await open(keys[1]);
      await expectLater(open(keys[0]), throwsA(_isEndFailure));
    }
  });

  test("a cipher's own failure reaches the caller as it is", () async {
    final cipher = _FailingCipher();
    final body = _joined(await _sealedEvents(Stream.value(_plaintext(10))));
    final key = (await _keysOf(_header(cipher: 2), const [])).single;
    await expectLater(
      openChunk(cipher: cipher, chunkKey: key, index: 0, sealed: body),
      throwsStateError,
    );
    await expectLater(
      openEndMark(cipher: cipher, chunkKey: key, chunkCount: 0, sealed: body),
      throwsStateError,
    );
    final (_, failure) = await _opened(body, cipher: cipher);
    expect(failure, isStateError);
    final header = _header(cipher: 2);
    final grant = await _sealed(testChaCha20Poly1305, header);
    await expectLater(
      openDataKey(
        cipher: cipher,
        wrappingKeyBytes: _wrappingKey,
        grant: grant,
        header: header,
        place: _place,
      ),
      throwsStateError,
    );
  });
}

/// Thrown by a [_LongList] whose bytes are asked for.
final class _WasRead implements Exception {}

/// A list with a length and no bytes.
final class _LongList extends ListBase<int> {
  _LongList(this._length);

  final int _length;

  @override
  int get length => _length;

  @override
  set length(int value) => throw UnsupportedError('fixed');

  @override
  int operator [](int index) => throw _WasRead();

  @override
  void operator []=(int index, int value) => throw UnsupportedError('fixed');
}

/// Cipher 2, which counts its seals and keeps the last list of plaintext that
/// was not empty.
final class _LastListCipher extends _RecordingCipher {
  Uint8List plaintext = Uint8List(0);
  int seals = 0;

  @override
  Future<Uint8List> seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) async {
    seals++;
    if (plaintext.isNotEmpty) this.plaintext = plaintext;
    return testChaCha20Poly1305.seal(
      cipherKey,
      nonce,
      plaintext,
      associatedData,
    );
  }
}

void _entryTests() {
  test('a header names the first thing that is wrong: mark, version, flags, '
      'cipher, exponent', () {
    final bytes = _header().bytes;
    bytes
      ..[0] = 0
      ..[4] = 2
      ..[7] = 1
      ..[5] = 9
      ..[6] = 99;
    void next(Matcher problem) =>
        expect(() => SealHeader.parse(bytes), throwsA(problem));
    next(_problem(SealProblemKind.notASeal));
    bytes[0] = 0x63;
    next(_problem(SealProblemKind.laterVersion, found: 2));
    bytes[4] = 1;
    next(_problem(SealProblemKind.unknownFlags));
    bytes[7] = 0;
    next(_problem(SealProblemKind.unknownSuite, found: 9));
    bytes[5] = 1;
    next(_problem(SealProblemKind.badChunkExponent));
    for (final exponent in [11, 25]) {
      bytes[6] = exponent;
      next(_problem(SealProblemKind.badChunkExponent));
    }
    bytes[6] = 12;
    expect(SealHeader.parse(bytes).bytes, _header().bytes);
    expect(() => SealHeader.parse(Uint8List(55)), throwsArgumentError);
  });

  test('a header refuses values it cannot hold', () {
    SealHeader make({
      int cipher = 1,
      int exponent = 12,
      int salt = 16,
      int commitment = 32,
    }) => SealHeader(
      cipherId: cipher,
      chunkExponent: exponent,
      salt: Uint8List(salt),
      commitment: Uint8List(commitment),
    );
    expect(make(cipher: 128, exponent: 24).chunkSize, 16777216);
    for (final wrong in [
      () => make(cipher: 0),
      () => make(cipher: 4),
      () => make(cipher: 127),
      () => make(cipher: 256),
      () => make(exponent: 11),
      () => make(exponent: 25),
      () => make(salt: 15),
      () => make(commitment: 33),
    ]) {
      expect(wrong, throwsArgumentError);
    }
  });

  test('a grant names the first thing that is wrong: layout and flags, cipher, '
      'length and id', () async {
    final good = (await _sealed(testAes256Gcm, _header())).encode();
    void check(void Function(List<int>) change, Matcher problem) {
      final bytes = good.toList();
      change(bytes);
      expect(
        () => SealGrant.parse(Uint8List.fromList(bytes)),
        throwsA(problem),
      );
    }

    final later = _problem(SealProblemKind.laterGrant);
    final bad = _problem(SealProblemKind.badEntry);
    check(
      (b) => b
        ..[0] = 2
        ..[2] = 9
        ..add(0),
      later,
    );
    for (final flags in [0, 2, 4, 5, 7]) {
      check((b) => b[1] = flags, later);
    }
    check(
      (b) => b
        ..[2] = 9
        ..add(0),
      _problem(SealProblemKind.unknownSuite, found: 9),
    );
    check((b) => b.add(0), bad);
    check((b) => b.removeLast(), bad);
    check((b) => b[3] = 3, bad);
    for (final first in ['.', '-', '_', '/', ' ']) {
      check((b) => b[4] = first.codeUnitAt(0), bad);
    }
    expect(SealGrant.parse(good).encode(), good);
  });

  test('an entry is read from its one name', () async {
    const name = 'cellar.enc.seal';
    final runs = [
      SealRun(start: 1, salt: Uint8List(16)),
      SealRun(start: 7, salt: Uint8List(16)..[0] = 1),
    ];
    final header = _header();
    final plain = SealEntry(
      header: header,
      grant: await _sealed(testAes256Gcm, header),
    );
    final resumed = SealEntry(
      header: header,
      grant: await _sealed(testAes256Gcm, header, runs: runs),
      runs: runs,
    );
    for (final entry in [plain, resumed]) {
      final read = SealEntry.of({name: entry.encode(), 'title': 'x'})!;
      expect(read.encode(), entry.encode());
      expect(read.header.bytes, header.bytes);
      expect(read.runsBytes, entry.runsBytes);
    }
    expect(
      [
        for (final chunk in [0, 1, 6, 7, 8]) resumed.runOf(chunk),
      ],
      [0, 1, 1, 2, 2],
    );

    expect(SealEntry.of({}), isNull);
    expect(SealEntry.of({'encrypted': 'true'}), isNull);
    expect(SealEntry.of({'cellar.enc.hint.x': 'y'}), isNull);
    for (final stranger in ['cellar.enc.later', 'cellar.enc.hint']) {
      for (final record in [
        {stranger: 'x'},
        {stranger: 'x', name: plain.encode()},
        {stranger: 'x', name: 'nonsense'},
      ]) {
        expect(
          () => SealEntry.of(record),
          throwsA(_problem(SealProblemKind.laterFamilyName)),
        );
      }
    }

    void refused(String value, SealProblemKind kind) => expect(
      () => SealEntry.of({name: value}),
      throwsA(_problem(kind)),
      reason: value,
    );
    final [_, head, grant, table] = resumed.encode().split('.');
    refused('2.$head', SealProblemKind.laterEntry);
    refused('12', SealProblemKind.laterEntry);
    refused('', SealProblemKind.badEntry);
    refused('0.$head.$grant', SealProblemKind.badEntry);
    refused('02.$head.$grant', SealProblemKind.badEntry);
    refused('1.$head', SealProblemKind.badEntry);
    refused('1.$head.$grant', SealProblemKind.badEntry);
    refused('${plain.encode()}.$table', SealProblemKind.badEntry);
    refused('${resumed.encode()}.$table', SealProblemKind.badEntry);
    refused('${plain.encode()}\n', SealProblemKind.badEntry);
    refused('1.$head=.$grant.$table', SealProblemKind.badEntry);
    // A text of 4n + 1 characters is no base64url text.
    refused('1.$head.$grant.${'A' * 33}', SealProblemKind.badEntry);
    expect(
      () => SealEntry(header: header, grant: plain.grant, runs: runs),
      throwsArgumentError,
    );
    expect(
      () => SealEntry(header: header, grant: resumed.grant),
      throwsArgumentError,
    );
  });

  test('a run table is refused for each of its faults', () {
    Uint8List table(List<(int, int)> runs, {int? count}) => _joined([
      [0, count ?? runs.length],
      for (final (start, salt) in runs) ...[
        [0, 0, 0, 0, start],
        List.filled(16, salt),
      ],
    ]);
    expect(parseSealRuns(table([(1, 1), (2, 2)])), hasLength(2));
    for (final bytes in [
      Uint8List(0),
      Uint8List(1),
      table([]),
      table([(1, 1)], count: 2),
      table([(1, 1), (2, 2)], count: 1),
      table([(0, 1)]),
      table([(2, 1), (2, 2)]),
      table([(2, 1), (1, 2)]),
      table([(1, 1), (2, 1)]),
      table([for (var i = 1; i <= 33; i++) (i, i)]),
    ]) {
      expect(
        () => parseSealRuns(bytes),
        throwsA(_problem(SealProblemKind.badEntry)),
        reason: _hex(bytes),
      );
    }
    SealRun run(int start, int salt) =>
        SealRun(start: start, salt: Uint8List(16)..[0] = salt);
    for (final runs in [
      <SealRun>[],
      [run(2, 1), run(2, 2)],
      [run(1, 1), run(2, 1)],
      [for (var i = 1; i <= 33; i++) run(i, i)],
    ]) {
      expect(() => encodeSealRuns(runs), throwsArgumentError);
    }
    expect(() => run(0, 1), throwsArgumentError);
    expect(() => run(1099511627776, 1), throwsArgumentError);
  });

  test(
    'a name that is not well-formed, or too long, has no associated data',
    () async {
      final header = _header();
      final grant = await _sealed(testAes256Gcm, header);
      Uint8List of(ObjectPlace place) => sealGrantAssociatedData(
        grant: grant,
        header: header,
        place: place,
        runs: const [],
      );
      for (final wrong in [
        'a\uD800',
        '\uDC00b',
        '\uD800\uD800',
        '\uDC00\uD800',
      ]) {
        expect(
          () => of(ObjectPlace(bucket: wrong, key: 'k')),
          throwsArgumentError,
        );
        expect(
          () => of(ObjectPlace(bucket: 'b', key: wrong)),
          throwsArgumentError,
        );
      }
      final bytes = of(const ObjectPlace(bucket: '\u{1F600}', key: 'é'));
      expect(
        _hex(bytes),
        endsWith(
          '0004'
          'f09f9880'
          '00000002'
          'c3a9',
        ),
      );
      of(ObjectPlace(bucket: 'b' * 65535, key: 'k'));
      expect(
        () => of(ObjectPlace(bucket: 'b' * 65536, key: 'k')),
        throwsArgumentError,
      );
    },
  );

  test('a carry keeps the first eight hints, up to 1,024 bytes', () {
    String hint(String name) => 'cellar.enc.hint.$name';
    final nine = {
      for (final name in 'ihgfedcba'.split('')) hint(name): name,
      'title': 'x',
      'cellar.enc.hint': 'x',
      'cellar.enc.seal': 'x',
    };
    expect(carriedSealHints(nine), {
      for (final name in 'abcdefgh'.split('')) hint(name): name,
    });
    // Each name and value together is 500 bytes: 17 of name, 483 of value.
    final large = {for (final name in 'abcd'.split('')) hint(name): 'v' * 483};
    expect(carriedSealHints(large).keys, [hint('a'), hint('b')]);
    expect(carriedSealHints({hint('a'): 'v' * 1007}), hasLength(1));
    expect(carriedSealHints({hint('a'): 'v' * 1008}), isEmpty);
    expect(carriedSealHints({hint('a'): 'é' * 504}), isEmpty);
  });

  test('a seal id changes with the run table', () {
    final commitment = _header().commitment;
    final runs = [
      SealRun(start: 1, salt: Uint8List(16)),
      SealRun(start: 2, salt: Uint8List(16)..[0] = 1),
    ];
    final table = encodeSealRuns(runs);
    expect({
      _hex(sealIdOf(commitment, Uint8List(0))),
      _hex(sealIdOf(commitment, table)),
      _hex(sealIdOf(commitment, _flipped(table, 10))),
    }, hasLength(3));
  });
}

/// A grant of the vectors' data key for the object with [header].
Future<SealGrant> _sealed(
  SealCipher cipher,
  SealHeader header, {
  List<SealRun> runs = const [],
}) => sealDataKey(
  cipher: cipher,
  wrappingKeyBytes: _wrappingKey,
  wrappingKeyId: 'k1',
  dataKey: _dataKey,
  header: header,
  place: _place,
  runs: runs,
  random: Random.secure(),
);

void _wrapTests() {
  test('a grant opens for exactly what it was sealed for', () async {
    final header = _header();
    final runs = [SealRun(start: 1, salt: Uint8List(16))];
    final grant = await _sealed(testAes256Gcm, header);
    final withRuns = await _sealed(testAes256Gcm, header, runs: runs);

    Future<Uint8List> open({
      SealGrant? of,
      Uint8List? key,
      SealHeader? forHeader,
      ObjectPlace place = _place,
      List<SealRun> runs = const [],
    }) => openDataKey(
      cipher: testAes256Gcm,
      wrappingKeyBytes: key ?? _wrappingKey,
      grant: of ?? grant,
      header: forHeader ?? header,
      place: place,
      runs: runs,
    );
    expect(await open(), _dataKey);
    expect(await open(of: withRuns, runs: runs), _dataKey);

    SealGrant changed(
      SealGrant from, {
      String? id,
      int? salt,
      int? sealed,
      bool? hasRuns,
    }) => SealGrant(
      cipherId: from.cipherId,
      wrappingKeyId: id ?? from.wrappingKeyId,
      salt: salt == null ? from.salt : _flipped(from.salt, salt),
      sealedDataKey: sealed == null
          ? from.sealedDataKey
          : _flipped(from.sealedDataKey, sealed),
      hasRuns: hasRuns ?? from.hasRuns,
    );
    final refused = throwsA(isA<SealAuthenticationError>());
    await expectLater(open(key: _flipped(_wrappingKey, 31)), refused);
    await expectLater(open(of: changed(grant, salt: 0)), refused);
    await expectLater(open(of: changed(grant, sealed: 0)), refused);
    await expectLater(open(of: changed(grant, sealed: 47)), refused);
    await expectLater(open(of: changed(grant, id: 'k2')), refused);
    await expectLater(
      open(
        place: const ObjectPlace(bucket: 'photo', key: 'user/u1/a.jpg'),
      ),
      refused,
    );
    await expectLater(
      open(
        place: const ObjectPlace(bucket: 'photos', key: 'user/u1/b.jpg'),
      ),
      refused,
    );
    await expectLater(
      open(of: changed(grant, hasRuns: true), runs: runs),
      refused,
      reason: 'a table added',
    );
    await expectLater(
      open(of: changed(withRuns, hasRuns: false)),
      refused,
      reason: 'the table removed',
    );
    await expectLater(
      open(
        of: withRuns,
        runs: [SealRun(start: 2, salt: Uint8List(16))],
      ),
      refused,
      reason: 'the table changed',
    );
    await expectLater(open(runs: runs), throwsArgumentError);

    // Each byte of the header: it is refused as a header, or by the grant.
    for (var i = 0; i < sealHeaderLength; i++) {
      final SealHeader other;
      try {
        other = SealHeader.parse(_flipped(header.bytes, i));
      } on SealProblem {
        expect(i, lessThan(8), reason: 'the salt and the commitment are free');
        continue;
      }
      await expectLater(open(forHeader: other), refused, reason: 'byte $i');
    }
  }, timeout: t(30));

  test(
    'a grant that opens to a key the header was not made for is refused',
    () async {
      final header = _header(dataKey: Uint8List(32));
      final grant = await _sealed(testAes256Gcm, header);
      await expectLater(
        openDataKey(
          cipher: testAes256Gcm,
          wrappingKeyBytes: _wrappingKey,
          grant: grant,
          header: header,
          place: _place,
        ),
        throwsA(isA<SealCommitmentFailure>()),
      );
    },
  );

  test('two grants of one key differ, and both open', () async {
    final header = _header();
    final one = await _sealed(testAes256Gcm, header);
    final two = await _sealed(testAes256Gcm, header);
    expect(_hex(one.salt), isNot(_hex(two.salt)));
    expect(_hex(one.sealedDataKey), isNot(_hex(two.sealedDataKey)));
    for (final grant in [one, two]) {
      expect(
        await openDataKey(
          cipher: testAes256Gcm,
          wrappingKeyBytes: _wrappingKey,
          grant: grant,
          header: header,
          place: _place,
        ),
        _dataKey,
      );
    }
  });

  test('a grant key differs by cipher', () {
    final salt = _unhex(_vectors['grantSalt']! as String);
    final keys = {
      for (final cipher in [1, 2])
        _hex(sealGrantKeyBytes(_wrappingKey, salt, cipher)),
    };
    expect(keys, hasLength(2));
  });

  test('a grant key is overwritten once its call has completed, and the '
      "caller's keys are not", () async {
    final cipher = _RecordingCipher();
    final header = _header(cipher: 2);
    final wrappingKey = Uint8List.fromList(_wrappingKey);
    final dataKey = Uint8List.fromList(_dataKey);
    final grant = await sealDataKey(
      cipher: cipher,
      wrappingKeyBytes: wrappingKey,
      wrappingKeyId: 'k1',
      dataKey: dataKey,
      header: header,
      place: _place,
      random: Random.secure(),
    );
    expect(cipher.given.single, everyElement(0));
    expect(
      await openDataKey(
        cipher: cipher,
        wrappingKeyBytes: wrappingKey,
        grant: grant,
        header: header,
        place: _place,
      ),
      _dataKey,
    );
    expect(cipher.given, hasLength(2));
    expect(cipher.given.last, everyElement(0));
    expect(_hex(cipher.copies.last), _hex(cipher.copies.first));
    expect(wrappingKey, _wrappingKey);
    expect(dataKey, _dataKey);
  });

  test('a key of another length is refused', () async {
    final header = _header();
    for (final (wrapping, data) in [(31, 32), (32, 33)]) {
      await expectLater(
        sealDataKey(
          cipher: testAes256Gcm,
          wrappingKeyBytes: Uint8List(wrapping),
          wrappingKeyId: 'k1',
          dataKey: Uint8List(data),
          header: header,
          place: _place,
          random: Random.secure(),
        ),
        throwsArgumentError,
      );
    }
  });
}

void _cipherTests() {
  test('HKDF gives the answer of RFC 5869, test case 1', () {
    expect(
      _hex(
        hkdfSha256(
          salt: _unhex('000102030405060708090a0b0c'),
          ikm: Uint8List(22)..fillRange(0, 22, 0x0b),
          info: _unhex('f0f1f2f3f4f5f6f7f8f9'),
        ),
      ),
      '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf',
    );
  });

  test('a run and its salt are given together', () {
    final prk = Uint8List(32);
    final head = sealHead8(cipherId: 1, chunkExponent: 12);
    expect(() => sealChunkKeyBytes(prk, head, run: 1), throwsArgumentError);
    expect(
      () => sealChunkKeyBytes(prk, head, runSalt: Uint8List(16)),
      throwsArgumentError,
    );
  });

  test('two digests are equal in every byte or not at all', () {
    final value = _plaintext(32);
    expect(sealDigestsEqual(value, _plaintext(32)), isTrue);
    for (var i = 0; i < 32; i++) {
      expect(sealDigestsEqual(value, _flipped(value, i)), isFalse);
    }
    expect(() => sealDigestsEqual(value, Uint8List(31)), throwsArgumentError);
    expect(() => sealDigestsEqual(Uint8List(33), value), throwsArgumentError);
  });

  for (final cipher in goodCiphers) {
    test('the self-test passes for cipher ${cipher.id}', () async {
      await selfTestCipher(cipher);
    }, timeout: t(30));
  }

  test('the self-test says that an answer shares memory with its '
      'input', () async {
    await expectLater(
      selfTestCipher(brokenCiphers['opens in place']!),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('shares memory'),
        ),
      ),
    );
  });

  // No object is at risk from these three: cellar gives a cipher no key and no
  // nonce of another length, and disposes each key once.
  const letThrough = {
    CipherFault.takesAnyKey,
    CipherFault.takesAnyNonce,
    CipherFault.disposesOnce,
  };
  for (final fault in CipherFault.values) {
    final passes = letThrough.contains(fault);
    test('the self-test ${passes ? 'lets through' : 'refuses'} the fault '
        '${fault.name}', () async {
      final tested = selfTestCipher(FaultyCipher(fault));
      await (passes ? tested : expectLater(tested, throwsStateError));
    }, timeout: t(30));
  }

  for (final MapEntry(key: name, value: cipher) in brokenCiphers.entries) {
    test('the self-test refuses a cipher that $name', () async {
      await expectLater(
        selfTestCipher(cipher),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('cipher ${cipher.id} '),
          ),
        ),
      );
    }, timeout: t(30));
  }
}
