import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart' show Cellar;
import 'package:cellar/src/contract/capabilities/object_mover.dart'
    show MetadataRewritingMover;
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:cellar/src/decorators/encrypted/format/encrypted_ladder.dart'
    show runEncryptedOpening;
import 'package:cellar/src/format/mark_law.dart' show encryptionOwner;
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/rules/key_validation.dart' show encryptedStateKey;
import 'package:cellar/src/rules/reserved_metadata.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/testing.dart' show MemoryPartStore;
import 'package:test/test.dart';

import '../../tool/compat/api_2/encryptor.dart';
import '../harness/fake_encryptor.dart';
import '../harness/faulty_backend.dart';
import '../harness/gate_refusal_matcher.dart';
import '../harness/heard_by_zone.dart';
import '../harness/hold.dart';
import '../harness/in_memory_backend.dart';
import '../harness/step_log.dart';
import '../harness/test_encryption.dart';
import '../harness/timeouts.dart';

// EncryptedBackend: objects this build seals, and objects of 1.0.0, planted in
// the store before the layer opens it and read through the encryptor the
// application kept. Pure, runs on every platform.

/// A store whose streamed reads of an object end after [_most] bytes, once
/// [_then] has run.
final class _TornStream extends ForwardingBackend {
  _TornStream(super.inner, this._most, this._then);

  final int _most;
  final Future<void> Function() _then;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Stream<List<int>> readStream(String key) async* {
    yield (await super.read(key)).sublist(0, _most);
    await _then();
  }
}

/// The layer over [inner] with [encryptor], a [FakeEncryptor] unless told, as
/// the reader of 1.0.0's objects.
EncryptedBackend _reading(
  StorageBackend inner, {
  String bucket = 'test',
  ObjectEncryptor? encryptor,
  EncryptionKeyResolver keyResolver = const FixedKeyResolver('k'),
}) => encryptedOver(
  inner,
  bucket: bucket,
  encryption: testEncryption(
    encryptorFormat: EncryptorFormat(
      encryptor: encryptor ?? FakeEncryptor(),
      keyResolver: keyResolver,
    ),
  ),
);

/// The record 1.0.0 left on an encrypted object of [size] bytes.
Map<String, String> _bareRecord(int size) => {
  'encrypted': 'true',
  'originalSize': '$size',
};

/// Stores [plain] at [key] of [store] as an earlier build stored an encrypted
/// object: what [encryptor] makes of it, as one buffer or [streamed], under
/// [record], 1.0.0's own unless told.
Future<void> _plant(
  StorageBackend store,
  String key,
  Uint8List plain, {
  ObjectEncryptor? encryptor,
  Object encryptionKey = 'k',
  bool streamed = false,
  Map<String, String>? record,
}) async {
  final by = encryptor ?? FakeEncryptor();
  final cipher = streamed
      ? Uint8List.fromList([
          await for (final piece in by.encryptStream(
            Stream.value(plain),
            encryptionKey,
          ))
            ...piece,
        ])
      : await by.encryptBytes(plain, encryptionKey);
  await store.write(
    key,
    cipher,
    WriteOptions(metadata: record ?? _bareRecord(plain.length)),
  );
}

/// A store whose every `head` reports the same size and time, with a new etag
/// each call: the replacement of an object with another of its size, in the
/// same instant.
final class _SameTimeReplacements extends ForwardingBackend {
  _SameTimeReplacements(super.inner);

  int _heads = 0;

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await inner.head(key);
    if (info == null) return null;
    _heads++;
    return ObjectInfo(
      key: info.key,
      size: info.size,
      storedBytes: info.storedBytes,
      lastModified: info.lastModified,
      encrypted: info.encrypted,
      contentType: info.contentType,
      metadata: info.metadata,
      etag: 'e$_heads',
    );
  }
}

/// A store whose [readStream] fills one buffer again for each chunk it yields.
final class _RefillsItsBuffer extends ForwardingBackend {
  _RefillsItsBuffer(super.inner);

  @override
  Stream<List<int>> readStream(String key) async* {
    final body = await inner.read(key);
    final buffer = Uint8List(100);
    for (var at = 0; at < body.length; at += buffer.length) {
      final end = at + buffer.length < body.length
          ? at + buffer.length
          : body.length;
      buffer.setRange(0, end - at, body, at);
      yield Uint8List.sublistView(buffer, 0, end - at);
    }
  }
}

/// The bytes that [digits] spell in base 16.
Uint8List _hex(String digits) => Uint8List.fromList([
  for (var i = 0; i < digits.length; i += 2)
    int.parse(digits.substring(i, i + 2), radix: 16),
]);

/// The bytes 0, 1, 2 ... of [length].
Uint8List seqBytes(int length) =>
    Uint8List.fromList(List.generate(length, (i) => i));

/// Cuts the stored object `k` to the header, its names kept.
Future<void> _cutToHeader(InMemoryBackend inner) async {
  final stored = (await inner.head('k'))!;
  await inner.write(
    'k',
    Uint8List.sublistView(await inner.read('k'), 0, FakeEncryptor().headerSize),
    WriteOptions(metadata: stored.metadata),
  );
}

/// A store whose copies wait at [hold] before they copy anything.
final class _HoldsCopy extends InMemoryBackend {
  final Hold hold = Hold();

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    await hold.arrive();
    return super.copy(sourceKey, destKey);
  }
}

/// A [FakeEncryptor] whose headers name [chunkSize].
final class _NamesChunkSize extends FakeEncryptor {
  _NamesChunkSize(this.chunkSize);

  final int chunkSize;

  @override
  EncryptionHeader parseHeader(Uint8List headerBytes) {
    final header = super.parseHeader(headerBytes);
    return EncryptionHeader(
      chunkSize: chunkSize,
      originalSize: header.originalSize,
      nonce: header.nonce,
      headerSize: header.headerSize,
      chunkCount: header.chunkCount,
    );
  }
}

/// A store in which [_replace] lands right after the next head of `k`, once
/// [armed].
final class _ReplacesOnceArmed extends ForwardingBackend {
  _ReplacesOnceArmed(super.inner, this._replace);

  final Future<void> Function() _replace;
  bool armed = false;

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await inner.head(key);
    if (armed && key == 'k') {
      armed = false;
      await _replace();
    }
    return info;
  }
}

/// A store that counts the bytes its [readStream] gave.
final class _CountsStreamed extends ForwardingBackend {
  _CountsStreamed(super.inner);

  int bytes = 0;

  @override
  Stream<List<int>> readStream(String key) async* {
    await for (final piece in inner.readStream(key)) {
      for (var at = 0; at < piece.length; at += 64) {
        final end = at + 64 < piece.length ? at + 64 : piece.length;
        bytes += end - at;
        yield piece.sublist(at, end);
      }
    }
  }
}

/// A [FakeEncryptor] whose headers are 8 bytes longer than its [headerSize]
/// says, which [parseHeader] reports. 1.0.0 could read what it wrote.
final class _LongHeaders extends FakeEncryptor {
  _LongHeaders() : super(streamChunkSize: 4);

  static const int _more = 8;

  Uint8List _longer(List<int> cipher) => Uint8List.fromList([
    ...cipher.take(headerSize),
    ...Uint8List(_more),
    ...cipher.skip(headerSize),
  ]);

  @override
  Future<Uint8List> encryptBytes(
    Uint8List plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  }) async => _longer(await super.encryptBytes(plaintext, key));

  @override
  Stream<List<int>> encryptStream(
    Stream<List<int>> plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  }) async* {
    final all = BytesBuilder();
    await super.encryptStream(plaintext, key).forEach(all.add);
    yield _longer(all.takeBytes());
  }

  @override
  Future<Uint8List> decryptBytes(Uint8List ciphertext, Object key) =>
      super.decryptBytes(
        Uint8List.fromList([
          ...ciphertext.take(headerSize),
          ...ciphertext.skip(headerSize + _more),
        ]),
        key,
      );

  @override
  EncryptionHeader parseHeader(Uint8List headerBytes) {
    final header = super.parseHeader(headerBytes);
    return EncryptionHeader(
      chunkSize: header.chunkSize,
      originalSize: header.originalSize,
      nonce: header.nonce,
      headerSize: headerSize + _more,
      chunkCount: header.chunkCount,
    );
  }
}

/// A [FakeEncryptor] of 4-byte chunks that writes an empty object as one empty
/// final chunk, or, without [framesEmpty], as its header alone.
final class _EmptyFraming extends FakeEncryptor {
  _EmptyFraming({required this.framesEmpty}) : super(streamChunkSize: 4);

  final bool framesEmpty;

  @override
  Future<Uint8List> encryptBytes(
    Uint8List plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  }) async {
    final framed = await super.encryptBytes(plaintext, key);
    if (framesEmpty || plaintext.isNotEmpty) return framed;
    return Uint8List.sublistView(framed, 0, headerSize);
  }

  @override
  Stream<List<int>> encryptStream(
    Stream<List<int>> plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  }) async* {
    var plainBytes = 0;
    final counted = plaintext.map((piece) {
      plainBytes += piece.length;
      return piece;
    });
    var header = true;
    await for (final piece in super.encryptStream(counted, key)) {
      if (header || framesEmpty || plainBytes > 0) yield piece;
      header = false;
    }
  }
}

/// A store whose first [readRange] runs [_replace] before it reads: the
/// object is replaced between a listing's first look at it and its header read.
final class _ReplacesOnFirstRange extends ForwardingBackend {
  _ReplacesOnFirstRange(super.inner, this._replace);

  final Future<void> Function() _replace;
  bool _replaced = false;

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    if (!_replaced) {
      _replaced = true;
      await _replace();
    }
    return inner.readRange(key, start: start, length: length);
  }
}

/// A store whose ranged and streamed reads of a body fail.
final class _FailsBodyReads extends ForwardingBackend {
  _FailsBodyReads(super.inner);

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async => throw ReadError(key, cause: 'injected');

  @override
  Stream<List<int>> readStream(String key) =>
      Stream.error(ReadError(key, cause: 'injected'));
}

/// A store whose streamed write fails on the first chunk it receives, as a
/// full disk does.
final class _FailsOnFirstChunk extends ForwardingBackend {
  _FailsOnFirstChunk(super.inner);

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    await for (final _ in byteStream) {
      throw StateError('the disk is full');
    }
  }
}

/// A store in which another writer creates the encryption mark between this
/// instance's look for the mark and its own write.
final class _MarkAppearsAfterLook extends ForwardingBackend {
  _MarkAppearsAfterLook(super.inner, this._once);

  final Future<void> Function() _once;
  bool _ran = false;

  Future<void> _afterLook(String key) async {
    if (key == encryptedStateKey && !_ran) {
      _ran = true;
      await _once();
    }
  }

  @override
  Future<bool> exists(String key) async {
    final found = await inner.exists(key);
    await _afterLook(key);
    return found;
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await inner.head(key);
    await _afterLook(key);
    return info;
  }
}

/// A store whose first streamed read runs [_once] after its first piece: the
/// object is changed while a copy reads it.
final class _ChangesAfterFirstPiece extends ForwardingBackend {
  _ChangesAfterFirstPiece(super.inner, this._once);

  final Future<void> Function() _once;
  bool _ran = false;

  @override
  Stream<List<int>> readStream(String key) async* {
    await for (final piece in inner.readStream(key)) {
      yield piece;
      if (!_ran) {
        _ran = true;
        await _once();
      }
    }
  }
}

/// A store in which [_replace] runs after a head of [_key]: once, or after every
/// head when [every] is set. The object is replaced in the gap between the
/// head a read takes and the body it reads.
final class _ReplacesAfterHead extends ForwardingBackend {
  _ReplacesAfterHead(
    super.inner,
    this._key,
    this._replace, {
    this.every = false,
  });

  final String _key;
  final Future<void> Function() _replace;
  final bool every;
  bool _ran = false;

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await inner.head(key);
    if (key == _key && (every || !_ran)) {
      _ran = true;
      await _replace();
    }
    return info;
  }
}

/// A store that runs [_once] before its first delete, and whose own
/// delete is the one a move of the layer makes.
final class _RunsBeforeDelete extends InMemoryBackend {
  _RunsBeforeDelete(this._once);

  final Future<void> Function() _once;
  bool _ran = false;

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    if (!_ran) {
      _ran = true;
      await _once();
    }
    return super.delete(key, ifMatch: ifMatch);
  }
}

void runEncryptedBattery() {
  group('the conditions of the layer', () {
    test('a metadata change made on an object that another writer replaces '
        'keeps the names of the object it changed', () async {
      final raw = InMemoryBackend();
      final writer = encryptedOver(raw);
      await writer.write(
        'k',
        Uint8List.fromList([1, 2, 3]),
        const WriteOptions(encrypt: false),
      );
      final enc = encryptedOver(
        _ReplacesAfterHead(
          raw,
          'k',
          () => writer.write('k', Uint8List.fromList([9, 9, 9])),
        ),
      );

      await enc.replaceMetadata('k', metadata: {'x': '1'});
      expect(await enc.read('k'), [9, 9, 9]);
      final info = await enc.head('k');
      expect(info!.metadata, {'x': '1'});
      expect(info.encrypted, isTrue);
      await writer.dispose();
      await enc.dispose();
    });

    test('a move that writes the destination and then deletes the source keeps '
        'a write that lands on the source meanwhile', () async {
      late final EncryptedBackend writer;
      final raw = _RunsBeforeDelete(
        () => writer.write('a', Uint8List.fromList([7, 7, 7])),
      );
      final store = _Moves(raw, rewrites: false);
      writer = encryptedOver(store);
      final enc = encryptedOver(store);
      await enc.write('a', Uint8List.fromList([1, 2, 3]));

      await expectLater(
        enc.capabilities.mover!.move('a', 'b'),
        throwsA(isA<PreconditionFailedError>()),
      );
      expect(await enc.read('a'), [7, 7, 7]);
      expect(await enc.read('b'), [1, 2, 3]);
      await writer.dispose();
      await enc.dispose();
    });
  });

  group('the names of the layer, by the store it was born in', () {
    Future<void> bornAt(StorageBackend inner, int born) => inner.write(
      encryptedStateKey,
      Uint8List.fromList(
        utf8.encode(jsonEncode({'v': 2, 'born': born, 'minor': 0})),
      ),
    );

    EncryptedBackend layer(StorageBackend inner) => _reading(inner);

    final plain = Uint8List.fromList(utf8.encode('plain text here'));

    test('a caller may use the bare names encrypted and originalSize on a new '
        'store, plain and encrypted', () async {
      final inner = InMemoryBackend();
      final enc = layer(inner);
      const names = {'encrypted': 'x', 'originalSize': 'y'};
      await enc.write(
        'p',
        plain,
        const WriteOptions(encrypt: false, metadata: names),
      );
      await enc.write('e', plain, const WriteOptions(metadata: names));
      expect((await enc.head('p'))!.metadata, names);
      expect((await enc.head('e'))!.metadata, names);
      expect(await enc.read('p'), plain);
      expect(await enc.read('e'), plain);
    });

    test(
      'a plain object whose caller metadata says encrypted is stored with '
      'cellar.encrypted false, and reads as plain, in a store born at 1',
      () async {
        final inner = InMemoryBackend();
        await bornAt(inner, 1);
        final enc = layer(inner);
        await enc.write(
          'p',
          plain,
          const WriteOptions(encrypt: false, metadata: {'encrypted': 'true'}),
        );
        expect((await inner.head('p'))!.metadata['cellar.encrypted'], 'false');
        expect(await enc.read('p'), plain);
        expect((await enc.head('p'))!.encrypted, isFalse);
      },
    );

    test('in a store born at 2 a bare encrypted true with no cellar name is '
        'plain: read, readStream and head say so', () async {
      final inner = InMemoryBackend();
      await bornAt(inner, 2);
      final cipher = await FakeEncryptor().encryptBytes(plain, 'k');
      await inner.write(
        'a',
        cipher,
        const WriteOptions(
          metadata: {'encrypted': 'true', 'originalSize': '3'},
        ),
      );
      final enc = layer(inner);
      expect(await enc.read('a'), cipher);
      final got = BytesBuilder();
      await enc.readStream('a').forEach(got.add);
      expect(got.takeBytes(), cipher);
      final info = await enc.head('a');
      expect(info!.encrypted, isFalse);
      expect(info.size, cipher.length);
    });

    test('in a store born at 1 a bare encrypted true with no cellar name is '
        'encrypted, its size comes from the bare originalSize, and the bare names '
        'are hidden', () async {
      final inner = InMemoryBackend();
      await bornAt(inner, 1);
      final cipher = await FakeEncryptor().encryptBytes(plain, 'k');
      await inner.write(
        'a',
        cipher,
        WriteOptions(
          metadata: {'encrypted': 'true', 'originalSize': '${plain.length}'},
        ),
      );
      final enc = layer(inner);
      expect(await enc.read('a'), plain);
      final info = await enc.head('a');
      expect(info!.size, plain.length);
      expect(info.metadata, isEmpty);
    });

    test('replacing the metadata of an object of a store born at 1 leaves its '
        "body, and the names that say it is encrypted are cellar's", () async {
      final inner = InMemoryBackend();
      await bornAt(inner, 1);
      final cipher = await FakeEncryptor().encryptBytes(plain, 'k');
      await inner.write(
        'a',
        cipher,
        WriteOptions(
          metadata: {'encrypted': 'true', 'originalSize': '${plain.length}'},
        ),
      );
      final enc = layer(inner);
      await enc.replaceMetadata('a', metadata: {'x': '1'});
      final stored = await inner.head('a');
      expect(stored!.metadata, {
        'x': '1',
        metaEncrypted: 'true',
        metaOriginalSize: '${plain.length}',
      });
      expect(await inner.read('a'), cipher);
      expect(await enc.read('a'), plain);
      expect((await enc.head('a'))!.encrypted, isTrue);
      expect((await enc.head('a'))!.metadata, {'x': '1'});
    });
  });

  group('a read that meets a replacement of its object', () {
    final oldPlain = Uint8List.fromList(
      List<int>.generate(300, (i) => (i * 7) & 0xFF),
    );
    final secret = Uint8List.fromList(
      List<int>.generate(300, (i) => (i * 13 + 5) & 0xFF),
    );
    final newPlain = Uint8List.fromList(
      List<int>.generate(300, (i) => (i * 3 + 1) & 0xFF),
    );

    EncryptedBackend layer(StorageBackend inner) => encryptedOver(inner);

    test('a plain object replaced by an encrypted one: read, readStream and '
        'readRange answer the new plaintext', () async {
      final raw = InMemoryBackend();
      final writer = layer(raw);
      await writer.write('a', oldPlain, const WriteOptions(encrypt: false));
      final enc = layer(
        _ReplacesAfterHead(raw, 'a', () => writer.write('a', secret)),
      );
      expect(await enc.read('a'), secret);

      final again = layer(
        _ReplacesAfterHead(raw, 'a', () => writer.write('a', secret)),
      );
      await writer.write('a', oldPlain, const WriteOptions(encrypt: false));
      final got = BytesBuilder();
      await again.readStream('a').forEach(got.add);
      expect(got.takeBytes(), secret);

      await writer.write('a', oldPlain, const WriteOptions(encrypt: false));
      final ranged = layer(
        _ReplacesAfterHead(raw, 'a', () => writer.write('a', secret)),
      );
      expect(
        await ranged.readRange('a', start: 100, length: 50),
        secret.sublist(100, 150),
      );
      await writer.dispose();
    });

    test('an encrypted object replaced by a plain one: read and readStream '
        'answer the plain bytes, with no CorruptedObjectError', () async {
      final raw = InMemoryBackend();
      final writer = layer(raw);
      await writer.write('a', secret);
      final enc = layer(
        _ReplacesAfterHead(
          raw,
          'a',
          () => writer.write('a', newPlain, const WriteOptions(encrypt: false)),
        ),
      );
      expect(await enc.read('a'), newPlain);

      await writer.write('a', secret);
      final again = layer(
        _ReplacesAfterHead(
          raw,
          'a',
          () => writer.write('a', newPlain, const WriteOptions(encrypt: false)),
        ),
      );
      final got = BytesBuilder();
      await again.readStream('a').forEach(got.add);
      expect(got.takeBytes(), newPlain);
      await writer.dispose();
    });

    test('a plain object that begins with the header is answered as stored, '
        'with exactly one extra head', () async {
      final counting = CountingMemory();
      final enc = _reading(counting);
      final magic = Uint8List.fromList(utf8.encode('FAKE plain bytes'));
      await enc.write('p', magic, const WriteOptions(encrypt: false));

      counting.reads.clear();
      expect(await enc.read('p'), magic);
      expect(counting.reads, ['head', 'read', 'head']);

      counting.reads.clear();
      final got = BytesBuilder();
      await enc.readStream('p').forEach(got.add);
      expect(got.takeBytes(), magic);
      expect(counting.reads, ['head', 'readStream', 'head']);
      await enc.dispose();
    });

    test(
      'read without a race, a plain object makes two heads, and a sealed one '
      'makes one head and one read of its bytes',
      () async {
        final counting = CountingMemory();
        final enc = layer(counting);
        await enc.write('p', oldPlain, const WriteOptions(encrypt: false));
        await enc.write('e', secret);
        await enc.write('long', Uint8List(3 * 4096));

        // A plain body is known to be the one its record describes by a head on
        // each side of it. A sealed one says it itself.
        final calls = <String, Future<Object?> Function(String key)>{
          'read': enc.read,
          'readStream': (key) => enc.readStream(key).toList(),
          'readRange': (key) => enc.readRange(key, start: 10, length: 20),
        };
        for (final (key, call, reads) in [
          ('p', 'read', ['head', 'read', 'head']),
          ('p', 'readStream', ['head', 'readStream', 'head']),
          ('p', 'readRange', ['head', 'readRange', 'head']),
          ('e', 'read', ['head', 'readRange']),
          ('e', 'readStream', ['head', 'readRange']),
          ('e', 'readRange', ['head', 'readRange']),
          ('long', 'read', ['head', 'readStream']),
          ('long', 'readStream', ['head', 'readStream']),
          ('long', 'readRange', ['head', 'readRange']),
        ]) {
          counting.reads.clear();
          await calls[call]!(key);
          expect(counting.reads, reads, reason: '$call of $key');
        }
        await enc.dispose();
      },
    );

    test('a replacement at every one of four attempts is a ReadError, and the '
        'stream has given its listener no byte', () async {
      final raw = InMemoryBackend();
      final writer = layer(raw);
      await writer.write('a', oldPlain, const WriteOptions(encrypt: false));
      // Each head is followed by a change of kind, so a head shows one kind and
      // the body the other: every attempt disagrees.
      StorageBackend flipping() {
        var encryptedNow = false;
        return _ReplacesAfterHead(raw, 'a', () {
          encryptedNow = !encryptedNow;
          return encryptedNow
              ? writer.write('a', secret)
              : writer.write('a', oldPlain, const WriteOptions(encrypt: false));
        }, every: true);
      }

      final enc = layer(flipping());
      await expectLater(enc.read('a'), throwsA(isA<ReadError>()));

      await writer.write('a', oldPlain, const WriteOptions(encrypt: false));
      final got = <int>[];
      final again = layer(flipping());
      await expectLater(
        again.readStream('a').forEach(got.addAll),
        throwsA(isA<ReadError>()),
      );
      expect(got, isEmpty);
      await writer.dispose();
      await enc.dispose();
    });
  });

  group('capabilities is one value for the life of a decorator', () {
    test('ForwardingBackend', () {
      final decorator = ForwardingBackend(InMemoryBackend());
      expect(identical(decorator.capabilities, decorator.capabilities), isTrue);
    });

    test('EncryptedBackend', () {
      final decorator = encryptedOver(InMemoryBackend());
      expect(identical(decorator.capabilities, decorator.capabilities), isTrue);
    });

    test('ChunkedBackendUpgrade', () {
      final decorator = ChunkedBackendUpgrade(
        oldStore: InMemoryBackend(),
        current: InMemoryBackend(),
      );
      expect(identical(decorator.capabilities, decorator.capabilities), isTrue);
    });
  });

  group('a range at the end of an object', () {
    final body = Uint8List.fromList(List<int>.generate(300, (i) => i & 0xFF));

    final small = FakeEncryptor(streamChunkSize: 64);

    /// The layer over a store that holds [body] at `a` as [kind] says.
    Future<EncryptedBackend> holding(String kind, [Uint8List? content]) async {
      final inner = InMemoryBackend();
      if (kind == 'an object of 1.0.0') {
        await _plant(inner, 'a', content ?? body, encryptor: small);
      }
      final enc = _reading(inner, encryptor: small);
      if (kind != 'an object of 1.0.0') {
        final sealed = kind == 'an encrypted object';
        await enc.write('a', content ?? body, WriteOptions(encrypt: sealed));
      }
      return enc;
    }

    const kinds = [
      'an encrypted object',
      'a plain object',
      'an object of 1.0.0',
    ];
    for (final kind in kinds) {
      test('$kind: a start at the end, or past it, answers no bytes', () async {
        final enc = await holding(kind);
        expect(
          await enc.readRange('a', start: body.length, length: 5),
          isEmpty,
        );
        expect(
          await enc.readRange('a', start: body.length + 1000, length: 5),
          isEmpty,
        );
        await enc.dispose();
      });

      test(
        '$kind: a range that begins inside and runs past the end is clipped',
        () async {
          final enc = await holding(kind);
          expect(
            await enc.readRange('a', start: body.length - 5, length: 1000),
            body.sublist(body.length - 5),
          );
          expect(
            await enc.readRange('a', start: 130, length: 1000),
            body.sublist(130),
          );
          await enc.dispose();
        },
      );
    }

    for (final kind in ['an encrypted object', 'an object of 1.0.0']) {
      test('$kind that is empty answers no bytes for any range', () async {
        final enc = await holding(kind, Uint8List(0));
        expect(await enc.readRange('a', start: 0, length: 5), isEmpty);
        expect(await enc.readRange('a', start: 7, length: 5), isEmpty);
        await enc.dispose();
      });
    }
  });

  group('the record says whether an object is encrypted', () {
    final magicPlain = Uint8List.fromList(utf8.encode('FAKE plain bytes'));

    test('a plain object whose bytes begin with the header reads back as '
        'stored, by read, readStream and readRange', () async {
      final enc = _reading(InMemoryBackend());
      await enc.write('p', magicPlain, const WriteOptions(encrypt: false));
      expect(await enc.read('p'), magicPlain);
      final got = BytesBuilder();
      await enc.readStream('p').forEach(got.add);
      expect(got.takeBytes(), magicPlain);
      expect(
        await enc.readRange('p', start: 0, length: magicPlain.length),
        magicPlain,
      );
      await enc.dispose();
    });

    test('a record that says encrypted over bytes without the header is '
        'CorruptedObjectError, by read, readStream and readRange', () async {
      final inner = InMemoryBackend();
      await inner.write(
        'k',
        Uint8List.fromList(utf8.encode('no header here, 1234567890')),
        const WriteOptions(metadata: {metaEncrypted: 'true'}),
      );
      final enc = _reading(inner);
      await expectLater(enc.read('k'), throwsA(isA<CorruptedObjectError>()));
      await expectLater(
        enc.readStream('k').toList(),
        throwsA(isA<CorruptedObjectError>()),
      );
      await expectLater(
        enc.readRange('k', start: 0, length: 4),
        throwsA(isA<CorruptedObjectError>()),
      );
      await enc.dispose();
    });
  });

  group('the stream is authenticated to its last chunk', () {
    // 12 plaintext bytes in 4-byte chunks: a 32-byte header, then three
    // chunks of 4 bytes and a 4-byte MAC, so the cut points are 32 (the
    // header only) and 40 (after the first chunk).
    Future<InMemoryBackend> storeCut(int keep) async {
      final bytes = await FakeEncryptor(streamChunkSize: 4)
          .encryptBytes(Uint8List.fromList(List.generate(12, (i) => i)), 'k');
      final inner = InMemoryBackend();
      await inner.write(
        'k',
        Uint8List.sublistView(bytes, 0, keep),
        const WriteOptions(metadata: {'encrypted': 'true'}),
      );
      return inner;
    }

    EncryptedBackend over(InMemoryBackend inner) =>
        _reading(inner, encryptor: FakeEncryptor(streamChunkSize: 4));

    test('a whole object of three chunks reads back', () async {
      final got = BytesBuilder();
      await over(await storeCut(56)).readStream('k').forEach(got.add);
      expect(got.takeBytes(), List.generate(12, (i) => i));
    });

    test('a ciphertext cut after its first chunk fails to stream', () async {
      final got = BytesBuilder();
      await expectLater(
        over(await storeCut(40)).readStream('k').forEach(got.add),
        throwsA(isA<StorageError>()),
      );
    });

    test('a ciphertext cut to its header fails to read', () async {
      await expectLater(
        over(await storeCut(32)).read('k'),
        throwsA(isA<StorageError>()),
      );
    });
  });

  group('a ciphertext cut to its header, and an empty object', () {
    late InMemoryBackend inner;

    setUp(() => inner = InMemoryBackend());

    final small = FakeEncryptor(streamChunkSize: 4);
    EncryptedBackend old() => _reading(inner, encryptor: small);

    Map<String, Future<Object?> Function()> readsOf(EncryptedBackend enc) => {
      'read': () => enc.read('k'),
      'readStream': () => enc.readStream('k').toList(),
      'readRange': () => enc.readRange('k', start: 0, length: 4),
    };

    final emptyWrites = <String, Future<void> Function(EncryptedBackend enc)>{
      'write': (enc) => enc.write('k', Uint8List(0)),
      'writeStream of no event': (enc) =>
          enc.writeStream('k', const Stream.empty()),
      'writeStream of an empty event': (enc) =>
          enc.writeStream('k', Stream.value(const [])),
    };

    for (final (whose, record) in [
      ('1.0.0', _bareRecord(12)),
      (
        'a build before the first 2.0.0',
        {metaEncrypted: 'true', metaEncryptionChunkSize: '4'},
      ),
    ]) {
      test('a streamed object cut to its header is corrupt for every read, as '
          'for head, under the record of $whose', () async {
        await _plant(
          inner,
          'k',
          seqBytes(12),
          encryptor: small,
          streamed: true,
          record: record,
        );
        await _cutToHeader(inner);
        final enc = old();
        final corrupt = throwsA(isA<CorruptedObjectError>());
        await expectLater(enc.head('k'), corrupt);
        for (final MapEntry(key: name, value: read) in readsOf(enc).entries) {
          await expectLater(read(), corrupt, reason: name);
        }
      });
    }

    test('a buffered object cut to its header fails every read', () async {
      await _plant(inner, 'k', seqBytes(12), encryptor: small);
      await _cutToHeader(inner);
      final enc = old();
      for (final MapEntry(key: name, value: read) in readsOf(enc).entries) {
        await expectLater(read(), throwsA(isA<StorageError>()), reason: name);
      }
    });

    for (final MapEntry(key: name, value: write) in emptyWrites.entries) {
      test('$name of no bytes reads as empty', () async {
        final enc = encryptedOver(inner);
        await write(enc);
        expect((await enc.head('k'))!.size, 0);
        for (final MapEntry(key: name, value: read) in readsOf(enc).entries) {
          expect(await read(), isEmpty, reason: name);
        }
      });
    }

    test('an empty object with a final chunk that 1.0.0 stored, and could not '
        'read, reads as empty', () async {
      // The bytes and the metadata are what 1.0.0 wrote for `write` and for
      // `writeStream` of no bytes, with the encryptor of the compat runs. Its
      // reads threw a CorruptedFileError, and its head said 0.
      await inner.write(
        'k',
        _hex(
          '46414b45000000000000000040000000031425364758697a8b9cadbecfe0f102'
          '00000728',
        ),
        const WriteOptions(
          metadata: {'encrypted': 'true', 'originalSize': '0'},
        ),
      );
      final enc = _reading(
        inner,
        encryptor: const TestObjectEncryptorV2(),
        keyResolver: const FixedKeyResolver('key'),
      );
      expect((await enc.head('k'))!.size, 0);
      expect((await listAll(enc, '')).single.size, 0);
      for (final MapEntry(key: name, value: read) in readsOf(enc).entries) {
        expect(await read(), isEmpty, reason: name);
      }
      await enc.copy('k', 'copy');
      expect(await enc.read('copy'), isEmpty);
    });

    test('a streamed read of a header with a chunk size above the largest one '
        'is corrupt, and reads no body', () async {
      final counting = _CountsStreamed(inner);
      await _plant(inner, 'k', Uint8List(200000), streamed: true);
      final enc = _reading(
        counting,
        encryptor: _NamesChunkSize(ObjectEncryptor.maxChunkSize + 1),
      );
      await expectLater(
        enc.readStream('k').toList(),
        throwsA(
          isA<CorruptedObjectError>().having(
            (e) => '${e.cause}',
            'cause',
            contains('maxChunkSize'),
          ),
        ),
      );
      expect(counting.bytes, lessThan(200));
    });

    test('a record that names a size below 0 names no size', () async {
      for (final record in [
        _bareRecord(-5),
        {metaEncrypted: 'true', metaOriginalSize: '-5'},
      ]) {
        await _plant(
          inner,
          'k',
          seqBytes(10),
          encryptor: small,
          record: record,
        );
        final enc = old();
        expect((await enc.head('k'))!.size, 10);
        expect(await enc.read('k'), seqBytes(10));
      }
    });

    test('an object already stored with a header of another size reads whole '
        'by every read', () async {
      final encryptor = _LongHeaders();
      for (final cipher in [
        await encryptor.encryptBytes(seqBytes(10), 'k'),
        Uint8List.fromList([
          for (final piece
              in await encryptor
                  .encryptStream(Stream.value(seqBytes(10)), 'k')
                  .toList())
            ...piece,
        ]),
      ]) {
        await inner.write(
          'k',
          cipher,
          const WriteOptions(metadata: {metaEncrypted: 'true'}),
        );
        final enc = _reading(inner, encryptor: encryptor);
        expect((await enc.head('k'))!.size, 10);
        expect(await enc.read('k'), seqBytes(10));
        expect(
          await enc.readRange('k', start: 3, length: 4),
          seqBytes(10).sublist(3, 7),
        );
        expect([
          for (final piece in await enc.readStream('k').toList()) ...piece,
        ], seqBytes(10));
      }
    });
  });

  group('an empty object of a 1.0.0 stream', () {
    test('a 1.0.0 streamed write of no bytes that ended before its size was '
        'stored is empty', () async {
      // 1.0.0 stored a streamed object in two commits: the ciphertext with the
      // name `encrypted` alone, then the metadata again with the size. A crash
      // between the two leaves the first, and 1.0.0 read it as empty.
      for (final framesEmpty in [true, false]) {
        final inner = InMemoryBackend();
        final encryptor = _EmptyFraming(framesEmpty: framesEmpty);
        final sealed = BytesBuilder();
        await encryptor
            .encryptStream(const Stream.empty(), 'k')
            .forEach(sealed.add);
        await inner.write(
          'k',
          sealed.takeBytes(),
          const WriteOptions(metadata: {'encrypted': 'true'}),
        );
        final enc = _reading(inner, encryptor: encryptor);
        expect(await enc.read('k'), isEmpty);
        expect(await enc.readStream('k').toList(), isEmpty);
        expect((await enc.head('k'))!.size, 0);
        if (!framesEmpty) {
          // The same bytes under a record that names a size are a ciphertext
          // that was cut.
          await inner.replaceMetadata(
            'k',
            metadata: {'encrypted': 'true', 'originalSize': '15'},
          );
          await expectLater(
            enc.read('k'),
            throwsA(isA<CorruptedObjectError>()),
          );
        }
      }
    });
  });

  group('bytes that are a header alone', () {
    // 1.0.0 took them for an empty object, and an application's encryptor may
    // have written them so.
    final headerAlone = FakeEncryptor(streamChunkSize: 4)
        .encryptBytes(Uint8List(0), 'one')
        .then((cipher) => cipher.sublist(0, 32));
    final reads = <String, Future<Object?> Function(EncryptedBackend enc)>{
      'read': (enc) => enc.read('k'),
      'readStream': (enc) => enc.readStream('k').toList(),
      'readRange': (enc) => enc.readRange('k', start: 0, length: 4),
      'readRange past the end': (enc) =>
          enc.readRange('k', start: 9, length: 4),
    };

    EncryptedBackend over(StorageBackend inner, {String bucket = 'test'}) =>
        _reading(
          inner,
          bucket: bucket,
          encryptor: FakeEncryptor(streamChunkSize: 4),
          keyResolver: const FixedKeyResolver('one'),
        );

    /// A store born at [born] that holds the header alone under [metadata].
    Future<InMemoryBackend> storeOf(
      int born,
      Map<String, String> metadata,
    ) async {
      final inner = InMemoryBackend();
      if (born == 2) await over(inner).write('other', seqBytes(3));
      await inner.write(
        'k',
        await headerAlone,
        WriteOptions(metadata: metadata),
      );
      return inner;
    }

    Future<void> expectEmpty(EncryptedBackend enc, String key) async {
      expect(await enc.read(key), isEmpty);
      expect(await enc.readStream(key).toList(), isEmpty);
      expect(await enc.readRange(key, start: 0, length: 4), isEmpty);
      final info = (await enc.head(key))!;
      expect(info.size, 0);
      expect(info.encrypted, isTrue);
      final listed = await enc.listPage(key, limit: 1, withInfo: true);
      expect(listed.entries.single.info?.size, 0);
    }

    Future<void> expectCorrupt(EncryptedBackend enc) async {
      final corrupt = throwsA(isA<CorruptedObjectError>());
      for (final MapEntry(key: name, value: read) in reads.entries) {
        await expectLater(read(enc), corrupt, reason: name);
      }
      await expectLater(enc.head('k'), corrupt);
      final listed = await enc.listPage('k', limit: 1, withInfo: true);
      expect(listed.entries.single.info, isNull);
    }

    const emptyNames = <String, Map<String, String>>{
      'the bare names and size 0': {'encrypted': 'true', 'originalSize': '0'},
      'the bare name and no size': {'encrypted': 'true'},
      "cellar's names and size 0": {
        metaEncrypted: 'true',
        metaOriginalSize: '0',
      },
      "cellar's name and no size": {metaEncrypted: 'true'},
    };

    for (final MapEntry(key: what, value: names) in emptyNames.entries) {
      test('are an empty object in a store born at 1, under $what', () async {
        await expectEmpty(over(await storeOf(1, names)), 'k');
      });

      final changes =
          <String, (String, Future<void> Function(EncryptedBackend enc))>{
            'a change of the metadata': (
              'k',
              (enc) => enc.replaceMetadata('k', metadata: {'m': '1'}),
            ),
            'a change of the content type': (
              'k',
              (enc) => enc.replaceMetadata('k', contentType: 'a/b'),
            ),
            'an age stamp': (
              'k',
              (enc) async => enc.capabilities.ageStamps!.stamp(
                'k',
                agedFrom: DateTime.utc(2020),
                ifMatch: (await enc.head('k'))!.etag!,
              ),
            ),
            'a copy': ('other', (enc) => enc.copy('k', 'other')),
            'a move': (
              'other',
              (enc) => enc.capabilities.mover!.move('k', 'other'),
            ),
          };
      for (final MapEntry(key: change, value: (at, make)) in changes.entries) {
        // Each on a store of its own: all but the stamp write the object anew.
        test('stay an empty object in a store born at 1 after $change, under '
            '$what', () async {
          final enc = over(await storeOf(1, names));
          await make(enc);
          await expectEmpty(enc, at);
        });
      }

      test('move to another bucket as an empty object, and stay where they are '
          'when that bucket has no key for them, under $what', () async {
        final inner = await storeOf(1, names);
        Future<Cellar> withTarget(TestWrappingKeys keys) async {
          final cellar = Cellar.withBackends({
            'a': over(inner, bucket: 'a'),
            'b': encryptedOver(
              InMemoryBackend(),
              bucket: 'b',
              encryption: testEncryption(wrappingKeys: keys),
            ),
          }, defaultBucket: 'a');
          await cellar.open();
          return cellar;
        }

        final refusing = await withTarget(TestWrappingKeys()..locked = true);
        await expectLater(
          refusing.move('k', 'k', toBucket: 'b'),
          throwsA(isA<EncryptionKeyMissingError>()),
        );
        expect(await refusing.exists('k', bucket: 'b'), isFalse);
        expect(await refusing.read('k'), isEmpty);

        final open = await withTarget(TestWrappingKeys());
        await open.move('k', 'k', toBucket: 'b');
        expect(await open.read('k', bucket: 'b'), isEmpty);
        expect((await open.head('k', bucket: 'b'))!.size, 0);
        expect(await open.exists('k'), isFalse);
      });

      test('stay an empty object when the chunk layer of 1.0.0 is moved out, '
          'under $what', () async {
        final old = InMemoryBackend();
        await old.write('k__g0__c0', await headerAlone);
        await old.write(
          'k__manifest',
          Uint8List(0),
          WriteOptions(
            metadata: {
              ...names,
              'generation': '0',
              'chunkCount': '1',
              'totalSize': '32',
            },
          ),
        );
        final upgrade = ChunkedBackendUpgrade(
          oldStore: old,
          current: InMemoryBackend(),
        );
        final enc = over(upgrade);
        await expectEmpty(enc, 'k');
        await chunkedBackendUpgradeDrained(upgrade);
        expect(await old.exists('k__g0__c0'), isFalse, reason: 'moved');
        await expectEmpty(enc, 'k');
      });
    }

    for (final MapEntry(key: what, value: names) in {
      "cellar's names and size 0": emptyNames["cellar's names and size 0"]!,
      "cellar's name and no size": emptyNames["cellar's name and no size"]!,
    }.entries) {
      test('are damage in a store born at 2, under $what', () async {
        await expectCorrupt(over(await storeOf(2, names)));
      });
    }

    test(
      'are damage in a store born at 1 under a record that names a size or a '
      'chunk size',
      () async {
        for (final names in [
          {'encrypted': 'true', 'originalSize': '9'},
          {metaEncrypted: 'true', metaOriginalSize: '9'},
          {metaEncrypted: 'true', metaEncryptionChunkSize: '4'},
        ]) {
          await expectCorrupt(over(await storeOf(1, names)));
        }
      },
    );

    test('are damage when the header itself names a size, whatever the record '
        'says', () async {
      final cipher = await FakeEncryptor(streamChunkSize: 4)
          .encryptBytes(seqBytes(9), 'one');
      for (final names in emptyNames.values) {
        final inner = InMemoryBackend();
        await inner.write(
          'k',
          cipher.sublist(0, 32),
          WriteOptions(metadata: names),
        );
        final enc = over(inner);
        final corrupt = throwsA(isA<CorruptedObjectError>());
        for (final MapEntry(key: name, value: read) in reads.entries) {
          await expectLater(read(enc), corrupt, reason: '$name, $names');
        }
      }
    });

    test('in a store whose mark is gone are an empty object: the store counts '
        'as born at 1', () async {
      final inner = await storeOf(2, {metaEncrypted: 'true'});
      await inner.delete(encryptedStateKey);
      await expectEmpty(over(inner), 'k');
    });

    test(
      'in a store whose mark cannot be read are not read at all, and nothing '
      'is changed: the opening fails',
      () async {
        final inner = await storeOf(2, {metaEncrypted: 'true'});
        final damaged = Uint8List.fromList(utf8.encode('{"v":2,"bo'));
        await inner.write(encryptedStateKey, damaged);
        final enc = over(inner);
        final refused = throwsA(
          isA<CorruptedRecordError>().having(
            (e) => e.key,
            'key',
            encryptedStateKey,
          ),
        );
        for (final MapEntry(key: name, value: read) in reads.entries) {
          await expectLater(read(enc), refused, reason: name);
        }
        await expectLater(enc.head('k'), refused);
        await expectLater(enc.write('k', seqBytes(3)), refused);
        expect(await inner.read(encryptedStateKey), damaged);
        expect(await inner.read('k'), await headerAlone);
      },
    );
  });

  group('a header that names a wrong chunk size', () {
    late InMemoryBackend inner;
    final content = seqBytes(200);

    EncryptedBackend over(FakeEncryptor encryptor) =>
        _reading(inner, encryptor: encryptor);

    /// The records an earlier build left on [content]: 1.0.0's own, the one of
    /// a build before the first 2.0.0, and one that names no size.
    Map<String, String> recordOf(String build, {required bool streamed}) =>
        switch (build) {
          '1.0.0' => _bareRecord(content.length),
          'a record with no size' => {metaEncrypted: 'true'},
          _ => {
            metaEncrypted: 'true',
            if (streamed)
              metaEncryptionChunkSize: '64'
            else
              metaOriginalSize: '${content.length}',
          },
        };

    setUp(() => inner = InMemoryBackend());

    /// Plants `k`, by [streamed] or not, under the record of [build], then puts
    /// [chunkSize] into its header.
    Future<void> damaged(
      int chunkSize, {
      required bool streamed,
      required String build,
    }) async {
      final record = recordOf(build, streamed: streamed);
      await _plant(
        inner,
        'k',
        content,
        encryptor: FakeEncryptor(streamChunkSize: 64),
        streamed: streamed,
        record: record,
      );
      final cipher = Uint8List.fromList(await inner.read('k'));
      cipher.buffer.asByteData().setUint32(12, chunkSize, Endian.little);
      await inner.write('k', cipher, WriteOptions(metadata: record));
    }

    final reads = <String, Future<Object?> Function(EncryptedBackend enc)>{
      'read': (enc) => enc.read('k'),
      'readStream': (enc) => enc.readStream('k').toList(),
      'readRange': (enc) => enc.readRange('k', start: 3, length: 4),
      'readRange past the end': (enc) =>
          enc.readRange('k', start: 900, length: 4),
      'copy': (enc) => enc.copy('k', 'copied'),
    };

    for (final streamed in [false, true]) {
      final how = streamed ? 'streamed' : 'written';
      for (final build in [
        'a build before the first 2.0.0',
        'a record with no size',
        '1.0.0',
      ]) {
        final under = build.startsWith('a record')
            ? build
            : 'the record of $build';
        for (final (what, chunkSize, error) in [
          ('no chunk size', 0, isA<InvalidHeaderError>()),
          (
            'a chunk size above the largest one',
            ObjectEncryptor.maxChunkSize + 1,
            isA<CorruptedObjectError>(),
          ),
        ]) {
          test('$what, $how, under $under: every read throws, and nothing is '
              'copied', () async {
            await damaged(chunkSize, streamed: streamed, build: build);
            final enc = over(FakeEncryptor());
            for (final MapEntry(key: name, value: read) in reads.entries) {
              await expectLater(read(enc), throwsA(error), reason: name);
            }
            if (build == 'a record with no size') {
              await expectLater(enc.head('k'), throwsA(error));
            }
            expect(await inner.exists('copied'), isFalse);
          });
        }
      }
    }

    test('ends no listing: the object is in it with no information', () async {
      await damaged(0, streamed: false, build: 'a record with no size');
      final enc = over(FakeEncryptor(streamChunkSize: 64));
      await enc.write('a', content);
      await enc.write('z', content);
      final page = await enc.listPage('', limit: 9, withInfo: true);
      expect(
        {for (final entry in page.entries) entry.key: entry.info?.size},
        {'a': 200, 'k': null, 'z': 200},
      );
    });

    test('another one than its record names: every read throws an '
        'InvalidHeaderError that names both', () async {
      await damaged(65, streamed: true, build: 'a build before the first');
      final enc = over(FakeEncryptor());
      for (final MapEntry(key: name, value: read) in reads.entries) {
        await expectLater(
          read(enc),
          throwsA(
            isA<InvalidHeaderError>().having(
              (e) => '${e.cause}',
              'cause',
              allOf(contains('64'), contains('65')),
            ),
          ),
          reason: name,
        );
      }
      expect(await inner.exists('copied'), isFalse);
    });

    test('of an object replaced between the head and the bytes is read as the '
        'new one', () async {
      Future<void> plant(int chunkSize, Uint8List plain) => _plant(
        inner,
        'k',
        plain,
        encryptor: FakeEncryptor(streamChunkSize: chunkSize),
        streamed: true,
        record: {metaEncrypted: 'true', metaEncryptionChunkSize: '$chunkSize'},
      );
      for (final read in [
        (EncryptedBackend enc) => enc.read('k'),
        (EncryptedBackend enc) async => Uint8List.fromList([
          for (final piece in await enc.readStream('k').toList()) ...piece,
        ]),
      ]) {
        await plant(64, content);
        final racing = _ReplacesOnceArmed(inner, () => plant(16, seqBytes(90)));
        final enc = _reading(racing);
        await enc.exists('k');
        racing.armed = true;
        expect(await read(enc), seqBytes(90));
      }
    });
  });

  group('an object cut at a chunk edge or with a changed header', () {
    // An encryptor that marks the last chunk and authenticates its header, as
    // an application may have had with 1.0.0.
    late InMemoryBackend inner;
    late EncryptedBackend enc;
    final content = seqBytes(200);
    final small = FakeEncryptor(streamChunkSize: 64);
    final writes = <String, Future<void> Function()>{
      for (final streamed in [false, true])
        for (final (build, record) in [
          ('1.0.0', _bareRecord(200)),
          (
            'a build before the first 2.0.0',
            {
              metaEncrypted: 'true',
              if (streamed)
                metaEncryptionChunkSize: '64'
              else
                metaOriginalSize: '200',
            },
          ),
        ])
          '${streamed ? 'streamed' : 'written'} by $build': () => _plant(
            inner,
            'k',
            content,
            encryptor: small,
            streamed: streamed,
            record: record,
          ),
    };

    setUp(() {
      inner = InMemoryBackend();
      enc = _reading(inner, encryptor: small);
    });

    /// Stores [change] of the stored bytes of `k`, its record as it is.
    Future<void> changed(List<int> Function(Uint8List cipher) change) async {
      final info = (await inner.head('k'))!;
      final cipher = Uint8List.fromList(await inner.read('k'));
      await inner.write(
        'k',
        Uint8List.fromList(change(cipher)),
        WriteOptions(metadata: info.metadata),
      );
    }

    final damaged = throwsA(
      anyOf(
        isA<ChunkVerificationError>(),
        isA<CorruptedObjectError>(),
        isA<InvalidHeaderError>(),
      ),
    );

    for (final MapEntry(key: how, value: write) in writes.entries) {
      for (final (what, change) in <(String, List<int> Function(Uint8List))>[
        ('cut after its second chunk', (c) => c.sublist(0, 32 + 136)),
        (
          'whose header names the size of its first chunk',
          (c) => c..buffer.asByteData().setUint32(4, 64, Endian.little),
        ),
        (
          'whose header names one byte more',
          (c) => c..buffer.asByteData().setUint32(4, 201, Endian.little),
        ),
        (
          'whose header names chunks of 1 byte',
          (c) => c..buffer.asByteData().setUint32(12, 1, Endian.little),
        ),
        (
          'whose header names chunks of 1000 bytes',
          (c) => c..buffer.asByteData().setUint32(12, 1000, Endian.little),
        ),
      ]) {
        test('$how, $what: every read that needs what is missing fails, also a '
            'range past the end', () async {
          await write();
          await changed(change);
          await expectLater(enc.read('k'), damaged);
          await expectLater(enc.readStream('k').toList(), damaged);
          for (final (start, length) in [
            (130, 10),
            (190, 50),
            (120, 100),
            (200, 1),
            (900, 1),
          ]) {
            await expectLater(
              enc.readRange('k', start: start, length: length),
              damaged,
              reason: '$start+$length',
            );
          }
          await expectLater(enc.copy('k', 'copied'), damaged);
          expect(await inner.exists('copied'), isFalse);
        });
      }

      test(
        '$how, cut after its second chunk: no copy and no move of it lands, a '
        'change of its metadata hides nothing, and it stays',
        () async {
          await write();
          await changed((cipher) => cipher.sublist(0, 32 + 136));
          final before = (await inner.head('k'))!;
          final mover = enc.capabilities.mover!;
          await expectLater(mover.move('k', 'moved'), damaged);
          await expectLater(enc.copy('k', 'moved'), damaged);
          expect(await inner.exists('moved'), isFalse);
          final change = enc.replaceMetadata('k', metadata: {'m': '1'});
          if (before.metadata.containsKey(metaEncryptionChunkSize)) {
            // Its record names no size, so only a read of the body tells the
            // cut. The change reads none, and leaves what the record says.
            await change;
            expect((await inner.head('k'))!.metadata, {
              ...before.metadata,
              'm': '1',
            });
          } else {
            await expectLater(change, damaged);
            expect((await inner.head('k'))!.etag, before.etag);
          }
          await expectLater(enc.read('k'), damaged);
          await expectLater(enc.copy('k', 'moved'), damaged);
        },
      );

      test('$how, whole: a range at and past the end is empty', () async {
        await write();
        for (final start in [200, 201, 900]) {
          expect(await enc.readRange('k', start: start, length: 5), isEmpty);
        }
      });
    }
  });

  group('an object of 1.0.0 whose encryptor cannot tell that it was cut', () {
    // No encryptor of 1.0.0 was told which chunk is the last, so only the sizes
    // show a cut between two chunks. A record or a header names them.
    const encryptor = TestObjectEncryptorV2();
    final content = seqBytes(200);
    late InMemoryBackend inner;

    /// The first [length] of the 248 bytes that 200 bytes are stored in, in
    /// chunks of 64. The header of a [streamed] one names no size.
    Future<EncryptedBackend> cutTo(int length, {required bool streamed}) async {
      inner = InMemoryBackend();
      final cipher = await encryptor.encryptBytes(content, 'k');
      if (streamed) cipher.fillRange(4, 12, 0);
      await inner.write(
        'k',
        cipher.sublist(0, length),
        WriteOptions(metadata: _bareRecord(200)),
      );
      return _reading(inner, encryptor: encryptor);
    }

    Future<void> expectRefused(EncryptedBackend enc) async {
      final corrupt = throwsA(isA<CorruptedObjectError>());
      final before = (await inner.head('k'))!;
      final calls = <String, Future<Object?> Function()>{
        'read': () => enc.read('k'),
        'readStream': () => enc.readStream('k').toList(),
        for (final start in [0, 59, 64, 130, 190, 200, 900])
          'readRange from $start': () =>
              enc.readRange('k', start: start, length: 10),
        'copy': () => enc.copy('k', 'other'),
        'move': () => enc.capabilities.mover!.move('k', 'other'),
        'replaceMetadata': () => enc.replaceMetadata('k', metadata: {'m': '1'}),
      };
      for (final MapEntry(key: name, value: call) in calls.entries) {
        await expectLater(call(), corrupt, reason: name);
      }
      expect(await inner.exists('other'), isFalse);
      expect((await inner.head('k'))!.etag, before.etag);
    }

    for (final streamed in [false, true]) {
      final how = streamed ? 'streamed' : 'written';

      test('$how, whole, reads as it was', () async {
        final enc = await cutTo(248, streamed: streamed);
        expect(await enc.read('k'), content);
        expect((await enc.head('k'))!.size, 200);
        expect(
          await enc.readRange('k', start: 190, length: 50),
          content.sublist(190),
        );
        await enc.copy('k', 'other');
        expect(await enc.read('other'), content);
      });

      for (final chunks in [1, 2, 3]) {
        test(
          '$how, cut to $chunks chunks: every read, copy, move and change of '
          'its metadata is refused, and it stays',
          () async {
            await expectRefused(
              await cutTo(32 + 68 * chunks, streamed: streamed),
            );
          },
        );
      }
    }

    test('cut under a streamed read, its record changed after the cut: the '
        'stream ends with an error', () async {
      await cutTo(248, streamed: false);
      final torn = _TornStream(
        inner,
        100,
        () => inner.replaceMetadata('k', metadata: _bareRecord(200)),
      );
      final enc = _reading(torn, encryptor: encryptor);
      final got = <int>[];
      await expectLater(
        enc.readStream('k').forEach(got.addAll),
        throwsA(isA<ReadError>().having((e) => e.key, 'key', 'k')),
      );
      expect(got, content.sublist(0, 64));
    });

    test('cut to exactly the length of its plaintext, which its header names, '
        'is no plain object: every one of them is refused', () async {
      // 1.0.0 also stored plain objects of just the size their record names.
      await expectRefused(await cutTo(200, streamed: false));
    });
  });

  group('a cellar. name of a later version in an encrypted object\'s record', () {
    const later = 'cellar.later';

    /// A layer over [raw] with an encrypted object at `src` whose record holds
    /// [later].
    Future<EncryptedBackend> seeded(
      StorageBackend raw, {
      String bucket = 'test',
    }) async {
      final enc = encryptedOver(raw, bucket: bucket);
      await enc.write(
        'src',
        seqBytes(20),
        const WriteOptions(metadata: {'m': '1'}),
      );
      await raw.replaceMetadata(
        'src',
        metadata: {...(await raw.head('src'))!.metadata, later: 'x'},
      );
      return enc;
    }

    test('stays when the metadata is replaced', () async {
      final inner = InMemoryBackend();
      final enc = await seeded(inner);
      await enc.replaceMetadata('src', metadata: {'m': '2'});
      expect((await inner.head('src'))!.metadata, containsPair(later, 'x'));
      expect((await enc.head('src'))!.metadata, {'m': '2'});
    });

    for (final (name, create) in <(String, StorageBackend Function())>[
      ('InMemoryBackend', InMemoryBackend.new),
      (
        'a store that can only move',
        () => _Moves(InMemoryBackend(), rewrites: false),
      ),
      ('PartStoreBackend', () => PartStoreBackend(store: MemoryPartStore())),
    ]) {
      test('stays in a move that keeps the encrypted bytes: $name', () async {
        final inner = create();
        final enc = await seeded(inner);
        final body = await inner.read('src');
        await enc.capabilities.mover!.move('src', 'dst');
        expect(await inner.read('dst'), body);
        expect((await inner.head('dst'))!.metadata, containsPair(later, 'x'));
        expect((await enc.head('dst'))!.metadata, {'m': '1'});
        expect(await enc.read('dst'), seqBytes(20));
      });
    }

    test('goes in a copy', () async {
      final inner = InMemoryBackend();
      final enc = await seeded(inner);
      await enc.copy('src', 'copied');
      final stored = (await inner.head('copied'))!.metadata;
      expect(stored, isNot(contains(later)));
      expect((await enc.head('copied'))!.metadata, {'m': '1'});
      expect(await enc.read('copied'), seqBytes(20));
    });

    test('goes in a copy and a move to another bucket', () async {
      final enc = await seeded(InMemoryBackend(), bucket: 'a');
      final target = InMemoryBackend();
      final cellar = Cellar.withBackends({
        'a': enc,
        'b': encryptedOver(target, bucket: 'b'),
      }, defaultBucket: 'a');
      await cellar.open();
      addTearDown(cellar.dispose);
      await cellar.copy('src', 'copied', toBucket: 'b');
      await cellar.move('src', 'moved', toBucket: 'b');
      for (final key in ['copied', 'moved']) {
        final stored = (await target.head(key))!.metadata;
        expect(stored, isNot(contains(later)), reason: key);
        expect(await cellar.read(key, bucket: 'b'), seqBytes(20), reason: key);
      }
    });
  });

  group('the names of cellar that a layer above keeps', () {
    for (final name in [metaCrc32, metaRemoved]) {
      test(
        '$name is seen in a head and a listing, and can be changed',
        () async {
          final backend = encryptedOver(InMemoryBackend());
          await backend.write(
            'k',
            Uint8List(3),
            WriteOptions(metadata: {name: 'a'}),
          );
          expect((await backend.head('k'))!.metadata, {name: 'a'});
          expect((await backend.list('')).single.metadata, {name: 'a'});
          await backend.replaceMetadata('k', metadata: {name: 'b'});
          expect((await backend.head('k'))!.metadata, {name: 'b'});
          await backend.replaceMetadata('k', metadata: const {});
          expect((await backend.head('k'))!.metadata, isEmpty);
          await backend.dispose();
        },
      );
    }
  });

  group('the gates of the encryption mark', () {
    Future<void> setMark(StorageBackend inner, Map<String, Object> mark) =>
        inner.write(
          encryptedStateKey,
          Uint8List.fromList(utf8.encode(jsonEncode(mark))),
        );

    test('a mark whose writer is above this build reads and refuses every '
        'change, and changes nothing', () async {
      final inner = InMemoryBackend();
      final first = encryptedOver(inner);
      await first.write('a', Uint8List.fromList([1, 2, 3]));
      await first.dispose();
      await setMark(inner, {'v': 2, 'born': 2, 'minor': 0, 'writer': 1});
      final before = await inner.read(encryptedStateKey);

      final ahead = encryptedOver(inner);
      expect(await ahead.read('a'), [1, 2, 3]);
      await expectLater(
        ahead.write('b', Uint8List.fromList([4])),
        throwsA(
          gateRefusal(owner: encryptionOwner, readable: true, requiredMinor: 1),
        ),
      );
      await expectLater(
        ahead.delete('a'),
        throwsA(isA<IncompatibleStoreError>()),
      );
      expect(await inner.exists('b'), isFalse);
      expect(await inner.read(encryptedStateKey), before);
      await ahead.dispose();
    });

    test('a mark whose reader is above this build refuses every call, '
        'reads included', () async {
      final inner = InMemoryBackend();
      final first = encryptedOver(inner);
      await first.write('a', Uint8List.fromList([1, 2, 3]));
      await first.dispose();
      await setMark(inner, {'v': 2, 'born': 2, 'minor': 0, 'reader': 1});

      final behind = encryptedOver(inner);
      await expectLater(
        behind.read('a'),
        throwsA(
          gateRefusal(
            owner: encryptionOwner,
            readable: false,
            requiredMinor: 1,
          ),
        ),
      );
      await expectLater(
        behind.write('b', Uint8List.fromList([4])),
        throwsA(isA<IncompatibleStoreError>()),
      );
      await behind.dispose();
    });

    test('a streamed write that has not ended holds no key: a delete and a '
        'write of the key complete', () async {
      final enc = encryptedOver(InMemoryBackend());
      final controller = StreamController<List<int>>();
      controller.add([1, 2, 3]);
      final pending = enc.writeStream('k', controller.stream);

      await enc.delete('k').timeout(const Duration(seconds: 2));
      await enc
          .write('k', Uint8List.fromList([9]))
          .timeout(const Duration(seconds: 2));
      await controller.close();
      await pending.timeout(const Duration(seconds: 2));
      expect(await enc.read('k'), [1, 2, 3]);
      await enc.dispose();
    });

    test('a full disk on the first chunk of a streamed write fails it within a '
        'second, while the source stalls', () async {
      final enc = encryptedOver(_FailsOnFirstChunk(InMemoryBackend()));
      final source = StreamController<List<int>>();
      // The store gets the first bytes when a chunk is full.
      source.add(List<int>.filled(4096, 7));
      await expectLater(
        enc.writeStream('k', source.stream).timeout(const Duration(seconds: 1)),
        throwsA(isA<StateError>()),
      );
      unawaited(source.close());
      await enc.dispose();
    });

    test('a mark that another writer creates after this one looked is not '
        'overwritten', () async {
      final raw = InMemoryBackend();
      final enc = encryptedOver(
        _MarkAppearsAfterLook(
          raw,
          () => raw.write(
            encryptedStateKey,
            Uint8List.fromList(
              utf8.encode(
                jsonEncode({'v': 2, 'born': 2, 'minor': 1, 'future': 'keep'}),
              ),
            ),
          ),
        ),
      );
      await enc.write('a', Uint8List.fromList([1, 2, 3]));
      expect(jsonDecode(utf8.decode(await raw.read(encryptedStateKey))), {
        'v': 2,
        'born': 2,
        'minor': 1,
        'future': 'keep',
      });
      await enc.dispose();
    });

    test('a source changed during an encrypted copy gives the destination the '
        'version the copy then reads, whole', () async {
      final raw = InMemoryBackend();
      final writer = encryptedOver(raw);
      await writer.write('a', Uint8List.fromList([1, 2, 3]));
      final enc = encryptedOver(
        _ChangesAfterFirstPiece(
          raw,
          () => writer.write('a', Uint8List.fromList([7, 7, 7])),
        ),
      );
      await enc.copy('a', 'b');
      expect(await enc.read('b'), [7, 7, 7]);
      await writer.dispose();
      await enc.dispose();
    });

    test('a clear keeps the mark, with the facts it read', () async {
      final inner = PartStoreBackend(store: MemoryPartStore());
      final enc = encryptedOver(inner);
      await enc.write('a', Uint8List.fromList([1, 2, 3]));
      await setMark(inner, {'v': 2, 'born': 2, 'minor': 1, 'future': 'keep'});

      await enc.capabilities.clearer!.clear();
      expect(await inner.exists('a'), isFalse, reason: 'the objects are gone');
      final mark = jsonDecode(utf8.decode(await inner.read(encryptedStateKey)));
      expect(mark, {'v': 2, 'born': 2, 'minor': 1, 'future': 'keep'});
      await enc.dispose();
    });
  });

  group('EncryptedBackend', () {
    for (final (kind, plain) in [
      ('a plain object', true),
      ('an object of 1.0.0', false),
    ]) {
      // A sealed object needs no such look: another version does not open.
      test(
        'a range read of $kind straddling a same-size replacement that keeps '
        'its time is not called unchanged',
        () async {
          final inner = InMemoryBackend();
          final body = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
          plain ? await inner.write('a', body) : await _plant(inner, 'a', body);
          final enc = _reading(_SameTimeReplacements(inner));

          await expectLater(
            enc.readRange('a', start: 0, length: 4),
            throwsA(isA<ReadError>()),
          );
        },
      );
    }

    for (final kind in ['an encrypted object', 'an object of 1.0.0']) {
      test('a streamed read of $kind over a store that fills one buffer again '
          'returns the bytes', () async {
        // More than one chunk, so that the store's stream is what is read.
        final data = Uint8List.fromList([
          for (var i = 0; i < 9000; i++) (i * 7 + i ~/ 256) & 0xFF,
        ]);
        final inner = InMemoryBackend();
        if (kind == 'an object of 1.0.0') await _plant(inner, 'k', data);
        final backend = _reading(_RefillsItsBuffer(inner));
        if (kind == 'an encrypted object') await backend.write('k', data);
        final got = BytesBuilder();
        await backend.readStream('k').forEach(got.add);
        expect(got.takeBytes(), data);
      });
    }

    test('a range read of an unchanged object returns its bytes', () async {
      final enc = encryptedOver(InMemoryBackend());
      await enc.write('a', Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]));

      expect(await enc.readRange('a', start: 0, length: 4), [1, 2, 3, 4]);
    });

    test('a listing entry and its info describe one version when the object is '
        'replaced while its size is read from the header', () async {
      final raw = InMemoryBackend();
      final writer = encryptedOver(raw);
      // An object of 1.0.0 whose record names no size, so it comes from the
      // header.
      await _plant(
        raw,
        'a',
        Uint8List.fromList(List.filled(8, 1)),
        record: {'encrypted': 'true'},
      );
      final aStored = (await raw.head('a'))!.storedBytes;

      final listing = _reading(
        _ReplacesOnFirstRange(
          raw,
          () => writer.write('a', Uint8List.fromList(List.filled(20, 2))),
        ),
      );

      final page = await listing.listPage('', limit: 10, withInfo: true);
      final bStored = (await raw.head('a'))!.storedBytes;

      final entry = page.entries.single;
      final info = entry.info!;
      // One version: the stored size and the plaintext size are both of the
      // version before the replacement, or both of the replacement.
      expect(
        (entry.storedBytes == aStored && info.size == 8) ||
            (entry.storedBytes == bStored && info.size == 20),
        isTrue,
        reason: 'stored ${entry.storedBytes}, size ${info.size}',
      );
    });

    late InMemoryBackend inner;
    late EncryptedBackend enc;

    setUp(() {
      inner = InMemoryBackend();
      enc = encryptedOver(inner);
    });

    for (final length in [0, 10, 64]) {
      test('a listing keeps an object whose header cannot be read ($length '
          'bytes), with a null info, and the others whole', () async {
        final enc = _reading(inner);
        await enc.write('a', Uint8List(7));
        // No size among its names, so the size comes from the header.
        await inner.write(
          'b',
          Uint8List(length),
          const WriteOptions(metadata: {metaEncrypted: 'true'}),
        );
        await enc.write('c', Uint8List(9));
        Map<String, int?> sizes(List<ObjectEntry> entries) => {
          for (final entry in entries) entry.key: entry.info?.size,
        };
        final page = await enc.listPage('', limit: 10, withInfo: true);
        expect(sizes(page.entries), {'a': 7, 'b': null, 'c': 9});
        final walked = await enc.walk('', withInfo: true).toList();
        expect(sizes(walked), {'a': 7, 'b': null, 'c': 9});
        await expectLater(enc.head('b'), throwsA(isA<InvalidHeaderError>()));
      });
    }

    test('over a backend that hands out no handle the layer offers no '
        'materializer, and a scope says so', () async {
      await enc.write('a', Uint8List.fromList([1, 2, 3]));

      expect(enc.capabilities.materializer, isNull);
      await expectLater(
        () => StorageScope(enc).materialize('a'),
        throwsA(
          isA<CapabilityMissingError>()
              .having((e) => e.capability, 'capability', 'materializer')
              .having((e) => e.key, 'key', 'a'),
        ),
      );
      expect(await enc.read('a'), [1, 2, 3]);
    });

    group('an error names the key the caller used', () {
      late FaultyBackend faulty;
      late EncryptedBackend over;

      setUp(() {
        faulty = FaultyBackend(InMemoryBackend());
        over = encryptedOver(faulty);
      });

      test('a failed write and a failed read', () async {
        faulty.failWriteAt(1);
        await expectLater(
          over.write('dir/a', Uint8List.fromList([1, 2, 3])),
          throwsA(isA<WriteError>().having((e) => e.key, 'key', 'dir/a')),
        );
        faulty.heal();
        final failed = throwsA(
          isA<ReadError>().having((e) => e.key, 'key', 'dir/a'),
        );
        // An encrypted object of one chunk is read as a range, a longer one as
        // a stream, and a plain one whole.
        await over.write('dir/a', Uint8List.fromList([1, 2, 3]));
        final failing = encryptedOver(_FailsBodyReads(faulty));
        await expectLater(failing.read('dir/a'), failed);
        await over.write('dir/a', seqBytes(9000));
        await expectLater(failing.read('dir/a'), failed);
        await over.write(
          'dir/a',
          Uint8List.fromList([1, 2, 3]),
          const WriteOptions(encrypt: false),
        );
        faulty.failReadAt(1);
        await expectLater(over.read('dir/a'), failed);
      });

      test('a failed plaintext copy of materialize', () async {
        await over.write('dir/a', Uint8List.fromList([1, 2, 3]));
        faulty.failWriteAt(1);
        await expectLater(
          over.capabilities.materializer!.materialize('dir/a'),
          throwsA(isA<WriteError>().having((e) => e.key, 'key', 'dir/a')),
        );
      });
    });

    group('round-trip', () {
      test('write encrypted then read returns original bytes', () async {
        final plain = Uint8List.fromList(List.generate(100, (i) => i));
        await enc.write('a', plain);

        // The inner backend has the ciphertext, and a record that says so.
        final raw = await inner.read('a');
        expect(raw, isNot(equals(plain)));
        expect((await inner.head('a'))!.metadata.keys, [metaSeal]);

        // Read through the decorator returns plaintext.
        expect(await enc.read('a'), plain);
      });

      test('write plaintext (encrypt:false) then read returns same', () async {
        final plain = Uint8List.fromList([1, 2, 3, 4, 5]);
        await enc.write('a', plain, const WriteOptions(encrypt: false));

        // Inner has plaintext exactly.
        expect(await inner.read('a'), plain);
        // Read through the decorator passes through.
        expect(await enc.read('a'), plain);
      });

      test(
        'a byDefault bucket encrypts when WriteOptions.encrypt is null',
        () async {
          await enc.write('a', Uint8List.fromList([1, 2, 3]));
          expect(await inner.read('a'), isNot([1, 2, 3]));
          expect((await inner.head('a'))!.metadata, contains(metaSeal));
        },
      );

      test('an onRequest bucket leaves writes plaintext', () async {
        final onRequest = encryptedOver(inner, mode: EncryptionMode.onRequest);
        await onRequest.write('a', Uint8List.fromList([1, 2, 3]));
        expect(await inner.read('a'), Uint8List.fromList([1, 2, 3]));
        expect((await inner.head('a'))!.metadata, isEmpty);
      });

      test('mixing encrypted and plaintext objects works', () async {
        await enc.write('e', Uint8List.fromList([1]));
        await enc.write(
          'p',
          Uint8List.fromList([2]),
          const WriteOptions(encrypt: false),
        );

        expect(await enc.read('e'), Uint8List.fromList([1]));
        expect(await enc.read('p'), Uint8List.fromList([2]));
      });

      test('different sizes round-trip correctly', () async {
        final sizes = [0, 1, 64, 256, 1024, 4096, 65537];
        for (final size in sizes) {
          final plain = Uint8List.fromList(List.generate(size, (i) => i % 256));
          await enc.write('size-$size', plain);
          expect(await enc.read('size-$size'), plain, reason: 'size=$size');
        }
      });

      test('zero-byte streamed write reads back empty everywhere', () async {
        // The body of an empty object is its end mark alone.
        await enc.writeStream('empty', const Stream<List<int>>.empty());

        final raw = await inner.read('empty');
        expect(raw.length, greaterThan(0), reason: 'framing must exist');

        expect(await enc.read('empty'), isEmpty);
        final streamed = BytesBuilder(copy: false);
        await for (final chunk in enc.readStream('empty')) {
          streamed.add(chunk);
        }
        expect(streamed.takeBytes(), isEmpty);
        expect(await enc.readRange('empty', start: 0, length: 16), isEmpty);
        expect((await enc.head('empty'))!.size, 0);
      });
    });

    group('head and list', () {
      test('head reports original size for encrypted file', () async {
        final plain = Uint8List(100);
        await enc.write('a', plain);
        final info = await enc.head('a');
        expect(info, isNotNull);
        expect(info!.size, 100); // original, not ciphertext size
      });

      test('head reports actual size for plaintext file', () async {
        await enc.write('a', Uint8List(50), const WriteOptions(encrypt: false));
        final info = await enc.head('a');
        expect(info!.size, 50);
      });

      test('list reports original sizes for encrypted files', () async {
        await enc.write('a', Uint8List(123));
        await enc.write('b', Uint8List(456));
        final results = await enc.list('');
        final aInfo = results.firstWhere((i) => i.key == 'a');
        final bInfo = results.firstWhere((i) => i.key == 'b');
        expect(aInfo.size, 123);
        expect(bInfo.size, 456);
      });
    });

    group('exists / delete / deletePrefix', () {
      test('exists returns true for stored keys', () async {
        await enc.write('a', Uint8List.fromList([1]));
        expect(await enc.exists('a'), isTrue);
        expect(await enc.exists('missing'), isFalse);
      });

      test('delete removes the key', () async {
        await enc.write('a', Uint8List.fromList([1]));
        await enc.delete('a');
        expect(await enc.exists('a'), isFalse);
      });

      test('deletePrefix removes everything under a prefix', () async {
        await enc.write('photos/a', Uint8List(1));
        await enc.write('photos/b', Uint8List(1));
        await enc.write('docs/c', Uint8List(1));

        await enc.deletePrefix('photos/');
        expect(await enc.exists('photos/a'), isFalse);
        expect(await enc.exists('photos/b'), isFalse);
        expect(await enc.exists('docs/c'), isTrue);
      });
    });

    group('errors', () {
      test('readRange throws ObjectNotFoundError for missing key', () async {
        expect(
          () => enc.readRange('missing', start: 0, length: 10),
          throwsA(isA<ObjectNotFoundError>()),
        );
      });

      test(
        'encrypt:true with no wrapping key throws EncryptionKeyMissingError',
        () async {
          final keyless = encryptedOver(
            InMemoryBackend(),
            mode: EncryptionMode.onRequest,
            encryption: testEncryption(
              wrappingKeys: TestWrappingKeys()..locked = true,
            ),
          );
          expect(
            () => keyless.write(
              'a',
              Uint8List.fromList([1]),
              const WriteOptions(encrypt: true),
            ),
            throwsA(isA<EncryptionKeyMissingError>()),
          );
        },
      );
    });

    for (final kind in ['an encrypted object', 'an object of 1.0.0']) {
      group('$kind with no key', () {
        // The bytes in the store are ciphertext; handing them back as plaintext
        // would be a silent hole, so every read must throw
        // EncryptionKeyMissingError instead.
        late EncryptedBackend locked;
        final secret = Uint8List.fromList(
          List<int>.generate(300, (i) => i & 0xFF),
        );
        setUp(() async {
          if (kind == 'an encrypted object') {
            await enc.write('secret', secret);
            locked = encryptedOver(
              inner,
              encryption: testEncryption(
                wrappingKeys: TestWrappingKeys()..locked = true,
              ),
            );
          } else {
            await _plant(inner, 'secret', secret);
            locked = _reading(inner, keyResolver: const MapKeyResolver({}));
          }
        });

        test('read throws EncryptionKeyMissingError', () {
          expect(
            locked.read('secret'),
            throwsA(isA<EncryptionKeyMissingError>()),
          );
        });
        test('readStream throws EncryptionKeyMissingError', () {
          expect(
            locked.readStream('secret').toList(),
            throwsA(isA<EncryptionKeyMissingError>()),
          );
        });
        test('readRange throws EncryptionKeyMissingError', () {
          expect(
            locked.readRange('secret', start: 0, length: 10),
            throwsA(isA<EncryptionKeyMissingError>()),
          );
        });
      });
    }

    group('tamper detection', () {
      for (final kind in ['an encrypted object', 'an object of 1.0.0']) {
        test('a flipped ciphertext byte of $kind fails verification', () async {
          final plain = Uint8List.fromList(
            List<int>.generate(300, (i) => i & 0xFF),
          );
          final old = kind == 'an object of 1.0.0';
          if (old) await _plant(inner, 't', plain);
          final enc = _reading(inner);
          if (!old) await enc.write('t', plain);

          // One byte inside the body of a chunk.
          final cipher = Uint8List.fromList(await inner.read('t'));
          cipher[(old ? FakeEncryptor().headerSize : 0) + 5] ^= 0xFF;
          await inner.write(
            't',
            cipher,
            WriteOptions(metadata: (await inner.head('t'))!.metadata),
          );

          await expectLater(
            enc.read('t'),
            throwsA(isA<ChunkVerificationError>()),
          );
          await expectLater(
            enc.readStream('t').toList(),
            throwsA(isA<ChunkVerificationError>()),
          );
        });
      }
    });

    group('crash-window geometry (streamed write, sidecar patch lost)', () {
      // A streamed write of 1.0.0 left a header with no size; the size came
      // with a second commit of the metadata. If a crash took that one, the
      // size must follow from the ciphertext's length alone: the object is
      // readable whole, not silently empty.
      late EncryptedBackend small;
      final plain = Uint8List.fromList(
        List<int>.generate(200, (i) => i & 0xFF),
      );

      setUp(() async {
        final encryptor = FakeEncryptor(streamChunkSize: 64);
        await _plant(
          inner,
          's',
          plain,
          encryptor: encryptor,
          streamed: true,
          record: {'encrypted': 'true'},
        );
        small = _reading(inner, encryptor: encryptor);
      });

      test('readStream yields the full plaintext', () async {
        final out = BytesBuilder();
        await for (final c in small.readStream('s')) {
          out.add(c);
        }
        expect(out.takeBytes(), plain);
      });

      test('read returns the full plaintext', () async {
        expect(await small.read('s'), plain);
      });

      test('head reports the true plaintext size', () async {
        expect((await small.head('s'))!.size, plain.length);
      });

      test('readRange crossing chunk boundaries decrypts', () async {
        expect(
          await small.readRange('s', start: 60, length: 80),
          plain.sublist(60, 140),
        );
      });
    });

    group('onProgress', () {
      test('streamed encrypted write reports plaintext-space bytes', () async {
        final plain = List<int>.generate(150, (i) => i & 0xFF);
        final calls = <(int, int?)>[];
        await enc.writeStream(
          'p',
          Stream<List<int>>.fromIterable([
            plain.sublist(0, 100),
            plain.sublist(100),
          ]),
          WriteOptions(
            onProgress: (written, total) => calls.add((written, total)),
          ),
        );
        expect(calls, isNotEmpty);
        expect(
          calls.last.$1,
          plain.length,
          reason:
              'progress is plaintext bytes, not ciphertext '
              '(header/MAC overhead would overshoot the source size)',
        );
        expect(calls.map((c) => c.$2), everyElement(isNull));
      });

      test('one that throws goes to the zone once for each call, and the '
          'write lands whole', () async {
        final heard = await heardByZone(
          () => enc.writeStream(
            'p',
            Stream<List<int>>.fromIterable([
              [1, 2],
              [3],
            ]),
            WriteOptions(
              onProgress: (written, total) => throw StateError('no'),
            ),
          ),
        );
        expect(heard, hasLength(2));
        expect(await enc.read('p'), [1, 2, 3]);
      });
    });

    group('copy key-resolution matrix', () {
      // A copy of an encrypted object needs the key of both places: the
      // source's to open its grant, the destination's to seal the new one.
      final plain = Uint8List.fromList(
        List<int>.generate(300, (i) => i & 0xFF),
      );

      /// The layer over the store of `src`, with no key at [missing].
      Future<EncryptedBackend> seeded(Set<String> missing) async {
        await enc.write('src', plain);
        return encryptedOver(
          inner,
          encryption: testEncryption(
            wrappingKeys: TestWrappingKeys()..missing.addAll(missing),
          ),
        );
      }

      test('neither side resolves: throws, and nothing is copied', () async {
        final backend = await seeded({'src', 'dst'});
        final cipher = await inner.read('src');
        await expectLater(
          backend.copy('src', 'dst'),
          throwsA(
            isA<EncryptionKeyMissingError>().having((e) => e.key, 'key', 'src'),
          ),
        );
        expect(await inner.exists('dst'), isFalse);
        expect(await inner.read('src'), cipher);
      });

      test('only source resolves: throws for the destination', () async {
        final backend = await seeded({'dst'});
        await expectLater(
          backend.copy('src', 'dst'),
          throwsA(
            isA<EncryptionKeyMissingError>().having((e) => e.key, 'key', 'dst'),
          ),
        );
        expect(await inner.exists('dst'), isFalse);
      });

      test('only destination resolves: throws for the source', () async {
        final backend = await seeded({'src'});
        await expectLater(
          backend.copy('src', 'dst'),
          throwsA(
            isA<EncryptionKeyMissingError>().having((e) => e.key, 'key', 'src'),
          ),
        );
        expect(await inner.exists('dst'), isFalse);
      });
    });

    test(
      'an encrypted write of the source asked for during a copy waits for '
      'it, so its bytes never land at a place whose key does not open them',
      () async {
        final holding = _HoldsCopy();
        final backend = encryptedOver(holding);
        final before = seqBytes(20);
        final after = seqBytes(30);
        await backend.write('src', before, const WriteOptions(encrypt: false));
        final copying = backend.copy('src', 'dst');
        await holding.hold.reached;
        final writing = backend.write('src', after);
        // Every step the write can take while the copy is held.
        for (var turn = 0; turn < 50; turn++) {
          await eventLoopTurn();
        }
        holding.hold.release();
        await Future.wait([copying, writing]);
        expect(await backend.read('dst'), before);
        expect((await backend.head('dst'))!.encrypted, isFalse);
        expect(await backend.read('src'), after);
      },
    );

    test('a copy of a key onto itself ends', () async {
      await enc.write('src', seqBytes(20));
      await enc.copy('src', 'src');
      expect(await enc.read('src'), seqBytes(20));
    }, timeout: t(5));

    group('move key-resolution matrix', () {
      // A plain object is the inner store's own move. An encrypted one gets a
      // grant for its new place, so it needs the key of both. A store whose move
      // can write another record moves it so. For any other, the layer writes
      // the destination and then deletes the source.
      const stores = {
        'a store whose move can write another record': true,
        'a store that can only move': false,
      };
      final plain = Uint8List.fromList(
        List<int>.generate(300, (i) => i & 0xFF),
      );
      late CountingMemory counting;

      /// The layer over [counting], which holds `src`, with no key at
      /// [missing]. [rewrites] says what the store's mover can.
      Future<EncryptedBackend> seeded({
        Set<String> missing = const {},
        bool encrypt = true,
        bool rewrites = true,
      }) async {
        counting = CountingMemory();
        await encryptedOver(counting).write(
          'src',
          plain,
          WriteOptions(
            encrypt: encrypt,
            contentType: 'c/t',
            metadata: const {'m': '1'},
          ),
        );
        counting.calls.clear();
        return encryptedOver(
          _Moves(counting, rewrites: rewrites),
          encryption: testEncryption(
            wrappingKeys: TestWrappingKeys()..missing.addAll(missing),
          ),
        );
      }

      test('is offered only when the inner backend offers one', () {
        expect(enc.capabilities.mover, isNotNull);
        final over = encryptedOver(ForwardingBackend(InMemoryBackend()));
        expect(over.capabilities.mover, isNull);
      });

      for (final MapEntry(key: store, value: rewrites) in stores.entries) {
        test('an object that is not encrypted is renamed in the inner backend: '
            '$store', () async {
          final backend = await seeded(
            missing: {'src', 'dst'},
            encrypt: false,
            rewrites: rewrites,
          );
          await backend.capabilities.mover!.move('src', 'dst');
          expect(counting.calls, ['move']);
          expect(await backend.read('dst'), plain);
          final info = (await backend.head('dst'))!;
          expect(info.encrypted, isFalse);
          expect(info.contentType, 'c/t');
          expect(info.metadata, {'m': '1'});
          expect(await backend.exists('src'), isFalse);
        });

        test(
          'an encrypted object moves with its stored bytes, and reads at its '
          'new place: $store',
          () async {
            final backend = await seeded(rewrites: rewrites);
            final cipher = await counting.read('src');
            await backend.capabilities.mover!.move('src', 'dst');
            expect(counting.calls, rewrites ? ['move'] : ['delete']);
            expect(await counting.read('dst'), cipher);
            expect(await backend.read('dst'), plain);
            final info = (await backend.head('dst'))!;
            expect(info.encrypted, isTrue);
            expect(info.size, plain.length);
            expect(info.contentType, 'c/t');
            expect(info.metadata, {'m': '1'});
            expect(await backend.exists('src'), isFalse);
          },
        );
      }

      test('neither side resolves: throws, and nothing is moved', () async {
        final backend = await seeded(missing: {'src', 'dst'});
        final cipher = await counting.read('src');
        await expectLater(
          backend.capabilities.mover!.move('src', 'dst'),
          throwsA(
            isA<EncryptionKeyMissingError>().having((e) => e.key, 'key', 'src'),
          ),
        );
        expect(counting.calls, isNot(contains('move')));
        expect(await counting.exists('dst'), isFalse);
        expect(await counting.read('src'), cipher);
      });

      for (final MapEntry(key: store, value: rewrites) in stores.entries) {
        test('an encrypted object: the move keeps the age stamp, and a copy '
            'carries none: $store', () async {
          final backend = await seeded(rewrites: rewrites);
          final stamp = DateTime.utc(2026, 1, 2, 3, 4, 5, 6, 7);
          counting.setAgedFrom('src', stamp);
          await backend.copy('src', 'copied');
          expect((await backend.head('copied'))!.agedFrom, isNull);
          expect(counting.calls, isEmpty);
          await backend.capabilities.mover!.move('src', 'dst');
          expect(counting.calls, rewrites ? ['move'] : ['delete']);
          expect((await backend.head('dst'))!.agedFrom, stamp);
        });
      }

      // Every move keeps the age, and none reads a head more than the layer
      // needs, whether the object has a stamp or not: one to pick how it moves,
      // for a plain one that a store moves with its record as it is another
      // after the move, which shows that no sealed one had taken its place,
      // and for one that is written at the destination another before that
      // commit, which shows that the source is still the one it read. An object
      // of 1.0.0 has three more: one after the look at its header, and the two
      // that `readStream` makes around the first bytes.
      group('through a cellar', () {
        final written = DateTime.utc(2020, 1, 1);
        for (final (name, rewrites, heads) in [
          ('a plain object', true, 1),
          ('a plain object', false, 2),
          ('an encrypted object', true, 1),
          ('an encrypted object', false, 2),
          ('an object of 1.0.0', true, 5),
          ('an object of 1.0.0', false, 5),
        ]) {
          for (final stamped in [true, false]) {
            for (final trusted in [false, true]) {
              test('$name, ${stamped ? 'a stamp' : 'no stamp'}, '
                  '${trusted ? 'a trustedNow' : 'no trustedNow'}, a store that '
                  '${rewrites ? 'can write another record' : 'can only '
                            'move'}', () async {
                final store = CountingMemory();
                if (name == 'an object of 1.0.0') {
                  await _plant(store, 'src', plain);
                }
                final cellar = Cellar.withBackends(
                  {
                    'main': _reading(
                      _Moves(store, rewrites: rewrites),
                      bucket: 'main',
                    ),
                  },
                  defaultBucket: 'main',
                  trustedNow: trusted
                      ? () async => DateTime.utc(2030, 1, 1)
                      : null,
                );
                await cellar.open();
                // The first change of a layer looks at its mark, once.
                await cellar.write('first', plain);
                if (name != 'an object of 1.0.0') {
                  final encrypt = name == 'an encrypted object';
                  await cellar.write('src', plain, encrypt: encrypt);
                }
                store
                  ..setAgedFrom('src', stamped ? written : null)
                  ..setStoreDate('src', written)
                  ..reads.clear();

                await cellar.move('src', 'dst');

                expect(store.reads.where((r) => r == 'head'), hasLength(heads));
                expect(await cellar.read('dst'), plain);
                final after = (await cellar.head('dst'))!;
                if (stamped) {
                  expect(after.agedFrom, written);
                } else if (trusted) {
                  expect(after.agedFrom, isNull);
                } else {
                  expect(after.agedFrom ?? after.lastModified, written);
                }
                await cellar.dispose();
              });
            }
          }
        }
      });

      test('only the source resolves: throws for the destination, nothing '
          'moved', () async {
        final backend = await seeded(missing: {'dst'});
        await expectLater(
          backend.capabilities.mover!.move('src', 'dst'),
          throwsA(
            isA<EncryptionKeyMissingError>().having((e) => e.key, 'key', 'dst'),
          ),
        );
        expect(counting.calls, isNot(contains('move')));
        expect(await counting.exists('dst'), isFalse);
        expect(await backend.read('src'), plain);
      });

      test('only the destination resolves: throws for the source, nothing '
          'moved', () async {
        final backend = await seeded(missing: {'src'});
        await expectLater(
          backend.capabilities.mover!.move('src', 'dst'),
          throwsA(
            isA<EncryptionKeyMissingError>().having((e) => e.key, 'key', 'src'),
          ),
        );
        expect(counting.calls, isNot(contains('move')));
        expect(await counting.exists('dst'), isFalse);
        expect(await counting.exists('src'), isTrue);
      });

      test('a missing source throws ObjectNotFoundError naming it', () async {
        final backend = await seeded();
        await expectLater(
          backend.capabilities.mover!.move('nope', 'dst'),
          throwsA(
            isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'nope'),
          ),
        );
        expect(await counting.exists('dst'), isFalse);
      });

      for (final MapEntry(key: store, value: rewrites) in stores.entries) {
        test('a write that another writer makes on the source, replaced by a '
            'plain object as the move starts, is never deleted: '
            '$store', () async {
          final replaced = Uint8List.fromList([1, 2, 3]);
          final newer = Uint8List.fromList([4, 5, 6]);
          await seeded();
          counting.calls.clear();
          // The store as another process changes it, outside this layer: a
          // plain object lands after the move read the source's record, and a
          // newer one right after the inner move took that. The inner move is
          // one step, so the move ends well, and what lands after it stays.
          final backend = encryptedOver(
            _Moves(
              counting,
              rewrites: rewrites,
              after: () => counting.write('src', newer),
            ),
            encryption: testEncryption(
              wrappingKeys: _AskedThen(() => counting.write('src', replaced)),
            ),
          );

          await backend.capabilities.mover!.move('src', 'dst');

          // The move that meets the plain object inside the store starts over.
          expect(counting.calls, rewrites ? ['move', 'move'] : ['move']);
          expect(await counting.read('src'), newer);
          expect(await counting.read('dst'), replaced);
          expect((await backend.head('dst'))!.encrypted, isFalse);
        });
      }

      // A write of the source asked for while the move runs waits for it:
      // the destination holds the object the move started on, and the source
      // the object the write made, whichever branch the move took.
      group('a write of the source asked for during the move', () {
        final newer = Uint8List.fromList(
          List<int>.generate(150, (i) => (i * 3) & 0xFF),
        );

        Future<void> writeDuringMove(
          EncryptedBackend backend,
          Hold held, {
          required WriteOptions options,
        }) async {
          final move = backend.capabilities.mover!.move('src', 'dst');
          await held.reached.boundedStep(
            const Duration(seconds: 10),
            'the held call reaches its hold',
          );
          var written = false;
          final write = backend
              .write('src', newer, options)
              .then((_) => written = true);
          await eventLoopTurn();
          expect(written, isFalse, reason: 'the move holds its source');
          held.release();
          await Future.wait([move, write]).boundedStep(
            const Duration(seconds: 10),
            'every concurrent call finishes',
          );
        }

        test('an object that is not encrypted', () async {
          final backend = await seeded(encrypt: false);
          await writeDuringMove(
            backend,
            counting.holdNextMove(),
            options: const WriteOptions(encrypt: false),
          );
          expect(await backend.read('dst'), plain);
          expect(await backend.read('src'), newer);
        });

        test('an encrypted object, with no key for the destination', () async {
          final backend = await seeded(missing: {'dst'});
          final move = expectLater(
            backend.capabilities.mover!.move('src', 'dst'),
            throwsA(isA<EncryptionKeyMissingError>()),
          );
          await backend.write('src', newer);
          await move;
          expect(await counting.exists('dst'), isFalse);
          expect(await backend.read('src'), newer);
        });

        for (final MapEntry(key: store, value: rewrites) in stores.entries) {
          test('an encrypted object: $store', () async {
            final backend = await seeded(rewrites: rewrites);
            await writeDuringMove(
              backend,
              rewrites ? counting.holdNextMove() : counting.holdNextDelete(),
              options: const WriteOptions(),
            );
            expect(await backend.read('dst'), plain);
            expect(await backend.read('src'), newer);
          });
        }

        test('an object of 1.0.0', () async {
          counting = CountingMemory();
          await _plant(counting, 'src', plain);
          final backend = _reading(counting);
          await writeDuringMove(
            backend,
            counting.holdNextDelete(),
            options: const WriteOptions(),
          );
          expect(await backend.read('dst'), plain);
          expect(await backend.read('src'), newer);
        });
      });
    });

    group('reads see one object', () {
      final plain = Uint8List.fromList(
        List<int>.generate(320, (i) => (i * 7) & 0xFF),
      );
      late CountingMemory counting;
      late EncryptedBackend small;
      final encryptor = FakeEncryptor(streamChunkSize: 64);

      setUp(() {
        counting = CountingMemory();
        small = _reading(counting, encryptor: encryptor);
      });

      // Five chunks: of 4,096 bytes in an encrypted object, of 64 in one of
      // 1.0.0, whose body is known to be its record's by a second head.
      for (final (kind, body, heads) in [
        (
          'an encrypted object',
          Uint8List.fromList([
            for (var i = 0; i < 5 * 4096; i++) (i * 7 + i ~/ 256) & 0xFF,
          ]),
          ['head', 'readStream'],
        ),
        ('an object of 1.0.0', plain, ['head', 'readStream', 'head']),
      ]) {
        test(
          'readStream of $kind of five chunks makes one inner readStream and '
          'no other read of its bytes',
          () async {
            final old = kind == 'an object of 1.0.0';
            if (old) await _plant(counting, 'k', body, encryptor: encryptor);
            await small.exists('k');
            if (!old) await small.write('k', body);
            counting.reads.clear();
            final out = BytesBuilder();
            var pieces = 0;
            await for (final piece in small.readStream('k')) {
              out.add(piece);
              pieces++;
            }
            expect(out.takeBytes(), body);
            expect(pieces, 5);
            expect(counting.reads, heads);
          },
        );
      }

      test('read of a streamed object of 1.0.0 makes one inner read', () async {
        await _plant(
          counting,
          'k',
          plain,
          encryptor: encryptor,
          streamed: true,
        );
        await small.exists('k');
        counting.reads.clear();
        expect(await small.read('k'), plain);
        expect(counting.reads, ['head', 'read', 'head']);
      });

      test('read of a streamed encrypted object makes one head and one inner '
          'read', () async {
        await small.writeStream('k', Stream<List<int>>.value(plain));
        counting.reads.clear();
        expect(await small.read('k'), plain);
        expect(counting.reads, ['head', 'readRange']);
        // More than one chunk is read as a stream.
        final long = seqBytes(3 * 4096);
        await small.writeStream('k', Stream<List<int>>.value(long));
        counting.reads.clear();
        expect(await small.read('k'), long);
        expect(counting.reads, ['head', 'readStream']);
      });

      test('an empty object reads as no bytes', () async {
        await small.write('k', Uint8List(0));
        final out = BytesBuilder();
        await for (final piece in small.readStream('k')) {
          out.add(piece);
        }
        expect(out.takeBytes(), isEmpty);
        expect(await small.read('k'), isEmpty);
        await small.writeStream('s', const Stream<List<int>>.empty());
        expect(await small.readStream('s').toList(), isEmpty);
        expect(await small.read('s'), isEmpty);
      });

      test(
        'a plaintext object is decided by its record, not its bytes',
        () async {
          await small.write('p', plain, const WriteOptions(encrypt: false));
          counting.reads.clear();
          final out = BytesBuilder();
          await for (final piece in small.readStream('p')) {
            out.add(piece);
          }
          expect(out.takeBytes(), plain);
          expect(counting.reads, ['head', 'readStream', 'head']);
          // An object stored encrypted whose record lost its flag is plain
          // by its record: its stored bytes are returned as they are.
          await small.write('e', plain);
          final stored = await counting.read('e');
          await counting.replaceMetadata('e', metadata: const {});
          final returned = BytesBuilder();
          await for (final piece in small.readStream('e')) {
            returned.add(piece);
          }
          expect(returned.takeBytes(), stored);
        },
      );

      test('a damaged chunk is a ChunkVerificationError', () async {
        await small.write('k', plain);
        final raw = await counting.read('k');
        final metadata = (await counting.head('k'))!.metadata;
        raw[raw.length - 80] ^= 0xFF;
        counting.plant('k', raw);
        await counting.replaceMetadata('k', metadata: metadata);
        await expectLater(
          small.readStream('k').drain<void>(),
          throwsA(isA<ChunkVerificationError>()),
        );
      });

      test('a missing key is a ObjectNotFoundError', () async {
        await expectLater(
          small.readStream('nope').drain<void>(),
          throwsA(isA<ObjectNotFoundError>()),
        );
      });
    });

    group('F12: the 1.0.0 decrypted temp shape is reserved', () {
      test('write, writeStream, copy and move to it are refused', () async {
        final inner = InMemoryBackend();
        final enc = encryptedOver(inner);
        addTearDown(() async {
          await enc.dispose();
          await inner.dispose();
        });
        await enc.write('plain', Uint8List.fromList([1]));
        const temp = 'song.__decrypted.123-1';
        final refused = throwsA(
          isA<InvalidKeyError>().having(
            (e) => e.toString(),
            'reason',
            contains('decrypted temp'),
          ),
        );
        await expectLater(enc.write(temp, Uint8List.fromList([2])), refused);
        await expectLater(
          enc.write(
            temp,
            Uint8List.fromList([2]),
            const WriteOptions.plaintext(),
          ),
          refused,
        );
        await expectLater(enc.writeStream(temp, Stream.value([2])), refused);
        await expectLater(enc.copy('plain', temp), refused);
        final mover = enc.capabilities.mover!;
        await expectLater(mover.move('plain', temp), refused);
        expect(await inner.exists(temp), isFalse);
        expect(await enc.read('plain'), Uint8List.fromList([1]));
      });
    });

    group(
      'F12: the encrypted rung removes only 1.0.0 cache entries and temps',
      () {
        test(
          'an app object in the plaintext store survives the rung',
          () async {
            final inner = InMemoryBackend();
            final plain = InMemoryBackend();
            addTearDown(() async {
              await inner.dispose();
              await plain.dispose();
            });
            Future<void> put(
              InMemoryBackend store,
              String key, [
              Map<String, String> metadata = const {},
            ]) => store.write(
              key,
              Uint8List.fromList([1]),
              WriteOptions(metadata: metadata),
            );
            await put(plain, 'notes');
            await put(plain, 'song.dec.1700000000000000-3');
            await put(plain, 'real.dec.1700000000000000-3', {
              'source': 'decrypt-cache',
            });
            await put(plain, 'other.__decrypted.1700000000000000-0', {
              'source': 'decrypt-fresh',
            });
            await put(plain, 'app.__decrypted.1700000000000000-1', {
              'source': 'mine',
            });

            expect(
              await runEncryptedOpening(inner: inner, plaintext: plain),
              isTrue,
            );
            expect(await plain.exists('notes'), isTrue);
            expect(await plain.exists('song.dec.1700000000000000-3'), isTrue);
            expect(await plain.exists('real.dec.1700000000000000-3'), isFalse);
            expect(
              await plain.exists('other.__decrypted.1700000000000000-0'),
              isFalse,
            );
            expect(
              await plain.exists('app.__decrypted.1700000000000000-1'),
              isTrue,
            );
          },
        );
      },
    );
  });
}

/// An in-memory backend that records which of its mutating calls ran, and
/// which of its reads, and holds a move or a delete open when a test asks.
class CountingMemory extends InMemoryBackend {
  final List<String> calls = [];

  /// The reads that ran, by name: `read`, `readStream`, `readRange`, `head`.
  final List<String> reads = [];

  /// The keys whose bytes were asked for, by any read.
  final Set<String> bodiesRead = {};

  Hold? _moveHold;
  Hold? _deleteHold;

  /// Holds the next [move] open before it moves anything.
  Hold holdNextMove() => _moveHold = Hold();

  /// Holds the next [delete] open before it removes anything.
  Hold holdNextDelete() => _deleteHold = Hold();

  // A read that another of this backend's reads makes is not a second call.
  int _inside = 0;

  @override
  Future<Uint8List> read(String key) {
    bodiesRead.add(key);
    if (_inside == 0) reads.add('read');
    return super.read(key);
  }

  @override
  Stream<List<int>> readStream(String key) async* {
    reads.add('readStream');
    bodiesRead.add(key);
    _inside++;
    try {
      yield* super.readStream(key);
    } finally {
      _inside--;
    }
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    reads.add('readRange');
    bodiesRead.add(key);
    _inside++;
    try {
      return await super.readRange(key, start: start, length: length);
    } finally {
      _inside--;
    }
  }

  @override
  Future<ObjectInfo?> head(String key) {
    reads.add('head');
    return super.head(key);
  }

  // Every move comes through here, `move` too.
  @override
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) async {
    calls.add('move');
    final hold = _moveHold;
    if (hold != null) {
      _moveHold = null;
      await hold.arrive();
    }
    return super.moveRewritingMetadata(sourceKey, destKey, rewrite);
  }

  @override
  Future<void> copy(String sourceKey, String destKey) {
    calls.add('copy');
    return super.copy(sourceKey, destKey);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    calls.add('delete');
    final hold = _deleteHold;
    if (hold != null) {
      _deleteHold = null;
      await hold.arrive();
    }
    return super.delete(key, ifMatch: ifMatch);
  }
}

/// A store that offers the mover of [inner], or without [rewrites] only its
/// `move`, as an application's own backend may: the encryption layer then
/// writes the destination and deletes the source. It runs [after] once, right
/// after its first move.
final class _Moves extends ForwardingBackend {
  _Moves(super.inner, {required this.rewrites, this.after});

  final bool rewrites;
  Future<void> Function()? after;

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = () {
    final of = inner.capabilities;
    return BackendCapabilities(
      volumes: of.volumes,
      mover: rewrites ? _RewritingMover(this) : _OnlyMover(this),
      storedBytes: of.storedBytes,
      conditions: of.conditions,
      encryption: of.encryption,
      otherWriters: of.otherWriters,
      verifier: of.verifier,
      materializer: of.materializer,
      persistence: of.persistence,
      clearer: of.clearer,
      keyLocks: of.keyLocks,
      storeAccess: of.storeAccess,
      leftovers: of.leftovers,
      ageStamps: of.ageStamps,
    );
  }();

  Future<void> _then(Future<void> moved) async {
    await moved;
    final after = this.after;
    this.after = null;
    await after?.call();
  }
}

base class _OnlyMover implements ObjectMover {
  _OnlyMover(this._of);

  final _Moves _of;

  @override
  Future<void> move(String sourceKey, String destKey) =>
      _of._then(_of.inner.capabilities.mover!.move(sourceKey, destKey));
}

final class _RewritingMover extends _OnlyMover
    implements MetadataRewritingMover {
  _RewritingMover(super._of);

  @override
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) => _of._then(
    (_of.inner.capabilities.mover! as MetadataRewritingMover)
        .moveRewritingMetadata(sourceKey, destKey, rewrite),
  );
}

/// The wrapping keys of a test that run [_before] once, before their first
/// answer.
final class _AskedThen implements WrappingKeys {
  _AskedThen(this._before);

  final TestWrappingKeys _keys = TestWrappingKeys();
  Future<void> Function()? _before;

  Future<void> _asked() async {
    final before = _before;
    _before = null;
    await before?.call();
  }

  @override
  Future<WrappingKey?> current(ObjectPlace place) async {
    await _asked();
    return _keys.current(place);
  }

  @override
  Future<WrappingKey?> withId(String id, ObjectPlace place) async {
    await _asked();
    return _keys.withId(id, place);
  }
}
