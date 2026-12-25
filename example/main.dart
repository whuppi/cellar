// cellar showcase — every capability, one file.
//
// The whole tour lives in this one file because pub.dev renders it on the
// package's Example tab; splitting it would hide everything else from
// that page.
//
// Sections, each a function returning `label: value` lines:
//   store      write, read, head, list, copy, deletePrefix
//   stream     writeStream and readRange
//   buckets    lifecycle eviction and clearBucket
//   scope      keyPrefix tenant scoping
//   watch      the changes stream
//   encrypt    bring-your-own cipher, transparent to every call
//   materialize  a real path for non-Dart code
//   volume     a space an engine rewrites in place
//   backend    a hand-built backend stack
//   errors     typed errors
//
// `test/example/example_battery.dart` runs this exact showcase and pins
// every line, so each one is proven, not aspirational.
//
// Run with: dart run example/main.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/testing.dart' show MemoryPartStore;

/// Every section of the tour, as `label: value` lines. The example test
/// asserts on these — keep labels stable.
Future<List<String>> runShowcase() async {
  // A throwaway root so the tour cleans up after itself; real tools use
  // Cellar(name:, roots:) or a directory they own.
  final root = Directory.systemTemp.createTempSync('cellar_example_');
  try {
    return [
      ...await storeShowcase('${root.path}/store'),
      ...await streamShowcase('${root.path}/stream'),
      ...await bucketsShowcase('${root.path}/buckets'),
      ...await scopeShowcase('${root.path}/scope'),
      ...await watchShowcase('${root.path}/watch'),
      ...await encryptShowcase('${root.path}/encrypt'),
      ...await materializeShowcase('${root.path}/materialize'),
      ...await volumeShowcase('${root.path}/volume'),
      ...await backendShowcase('${root.path}/backend'),
      ...await errorShowcase('${root.path}/errors'),
    ];
  } finally {
    root.deleteSync(recursive: true);
  }
}

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

// ── store — bytes with a content type and metadata ─────────────────────

Future<List<String>> storeShowcase(String path) async {
  final backends = {'default': FileSystemBackend('$path/default')};
  final cellar = Cellar.withBackends(backends, defaultBucket: 'default');
  await cellar.open();
  await cellar.write(
    'docs/report',
    _bytes('Quarterly numbers'),
    contentType: 'text/plain',
    metadata: {'source': 'export', 'v': '2'},
  );
  final info = await cellar.head('docs/report');
  await cellar.copy('docs/report', 'docs/report_backup');
  final listed = await cellar.list('docs/');
  final copied = utf8.decode(await cellar.read('docs/report_backup'));
  await cellar.deletePrefix('docs/');
  final lines = [
    'store.copied: $copied',
    'store.size: ${info?.size}',
    'store.contentType: ${info?.contentType}',
    'store.metadata: ${info?.metadata['source']}/${info?.metadata['v']}',
    'store.listed: ${(listed.map((o) => o.key).toList()..sort()).join(',')}',
    'store.afterDeletePrefix: ${(await cellar.list('docs/')).length}',
  ];
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  return lines;
}

// ── stream — constant memory, byte ranges ──────────────────────────────

Future<List<String>> streamShowcase(String path) async {
  final backends = {'default': FileSystemBackend('$path/default')};
  final cellar = Cellar.withBackends(backends, defaultBucket: 'default');
  await cellar.open();
  await cellar.writeStream(
    'big/data',
    Stream.value(List<int>.generate(64 * 1024, (i) => i % 251)),
  );
  final slice = await cellar.readRange('big/data', start: 250, length: 4);
  var streamed = 0;
  await for (final chunk in cellar.readStream('big/data')) {
    streamed += chunk.length;
  }
  final lines = [
    'stream.range: $slice',
    'stream.bytes: $streamed',
    'stream.size: ${(await cellar.head('big/data'))?.size}',
  ];
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  return lines;
}

// ── buckets — rules per kind of data ───────────────────────────────────

Future<List<String>> bucketsShowcase(String path) async {
  final backends = {
    'main': FileSystemBackend('$path/main'),
    'cache': FileSystemBackend('$path/cache'),
  };
  final cellar = Cellar.withBackends(
    backends,
    defaultBucket: 'main',
    lifecycles: {
      'cache': const Lifecycle(maxBytes: 1024, runInterval: Duration(hours: 1)),
    },
  );
  await cellar.open();
  await cellar.write('keep/a', _bytes('kept'));
  await cellar.write('junk/a', Uint8List(2048), bucket: 'cache');
  await cellar.runLifecycle();
  final evicted = !await cellar.exists('junk/a', bucket: 'cache');
  await cellar.write('junk/b', _bytes('cleared'), bucket: 'cache');
  await cellar.clearBucket('cache');
  final lines = [
    'buckets.evicted: $evicted',
    'buckets.cleared: ${!await cellar.exists('junk/b', bucket: 'cache')}',
    'buckets.mainSurvives: ${await cellar.exists('keep/a')}',
  ];
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  return lines;
}

// ── scope — one prefix per tenant ──────────────────────────────────────

Future<List<String>> scopeShowcase(String path) async {
  final adaBackends = {'default': FileSystemBackend('$path/default')};
  final ada = Cellar.withBackends(
    adaBackends,
    defaultBucket: 'default',
    keyPrefix: 'user/ada',
  );
  await ada.open();
  await ada.write('photos/cat', _bytes('meow'));
  final scoped = await ada.listKeys('');
  await ada.dispose();
  for (final backend in adaBackends.values) {
    await backend.dispose();
  }

  // The same directory without the prefix sees the key where it rests.
  final wholeBackends = {'default': FileSystemBackend('$path/default')};
  final whole = Cellar.withBackends(wholeBackends, defaultBucket: 'default');
  await whole.open();
  final stored = await whole.listKeys('');
  await whole.dispose();
  for (final backend in wholeBackends.values) {
    await backend.dispose();
  }
  return [
    'scope.scoped: ${scoped.join(',')}',
    'scope.stored: ${stored.join(',')}',
  ];
}

// ── watch — every change this cellar makes, as it lands ────────────────

Future<List<String>> watchShowcase(String path) async {
  final backends = {'default': FileSystemBackend('$path/default')};
  final cellar = Cellar.withBackends(backends, defaultBucket: 'default');
  await cellar.open();
  final events = <CellarChange>[];
  final heard = Completer<void>();
  final subscription = cellar.changes.listen((change) {
    events.add(change);
    if (events.length == 2 && !heard.isCompleted) heard.complete();
  });
  await cellar.write('avatars/ada', _bytes('v1'));
  await cellar.deletePrefix('avatars/');
  await heard.future;
  await subscription.cancel();
  final key = events.whereType<KeyChanged>().first;
  final prefix = events.whereType<PrefixChanged>().first;
  final lines = [
    'watch.events: ${events.length}',
    'watch.key: ${key.key}',
    'watch.keyTouches: ${key.touches('avatars/ada', bucket: cellar.defaultBucket)}',
    'watch.prefix: ${prefix.prefix}',
  ];
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  return lines;
}

// ── encrypt — bring your own cipher ────────────────────────────────────

Future<List<String>> encryptShowcase(String path) async {
  final encryptor = XorEncryptor();
  final inner = FileSystemBackend('$path/default');
  final plaintext = FileSystemBackend('$path/.cellar-plaintext/default');
  final backends = {
    'default': EncryptedBackend(
      inner: inner,
      encryptor: encryptor,
      keyResolver: const _FixedKey('diary-key'),
      plaintextMaterializer: plaintext,
    ),
  };
  final cellar = Cellar.withBackends(backends, defaultBucket: 'default');
  await cellar.open();
  await cellar.write('diary/today', _bytes('Dear diary'));
  await cellar.write('plain/note', _bytes('Dear diary'), encrypt: false);
  final back = utf8.decode(await cellar.read('diary/today'));
  final raw = await cellar.materialize('diary/today', decrypt: false);
  final stored = File(_fileOf(raw)).lengthSync();
  await raw.dispose();
  final lines = [
    'encrypt.read: $back',
    'encrypt.stored: $stored',
    'encrypt.overhead: ${stored - 'Dear diary'.length}',
    'encrypt.plainStored: ${(await cellar.head('plain/note'))?.size}',
  ];
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  await inner.dispose();
  await plaintext.dispose();
  return lines;
}

// ── materialize — a real path for FFI and plugins ──────────────────────

/// The filesystem path of a native handle. A browser hands out a
/// [MaterializedUri], which has no path.
String _fileOf(MaterializedObject handle) => switch (handle) {
  MaterializedFile(:final path) => path,
  MaterializedUri(:final uri) => throw StateError('no file for $uri'),
};

Future<List<String>> materializeShowcase(String path) async {
  final backends = {'default': FileSystemBackend('$path/default')};
  final cellar = Cellar.withBackends(backends, defaultBucket: 'default');
  await cellar.open();
  await cellar.write('models/tiny.bin', _bytes('weights'));
  final handle = await cellar.materialize('models/tiny.bin');
  final file = _fileOf(handle);
  final lines = [
    'materialize.exists: ${File(file).existsSync()}',
    'materialize.contents: ${File(file).readAsStringSync()}',
  ];
  await handle.dispose();
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  return lines;
}

// ── volume — a space an engine rewrites in place ───────────────────────

Future<List<String>> volumeShowcase(String path) async {
  final backends = {'default': FileSystemBackend('$path/default')};
  final cellar = Cellar.withBackends(backends, defaultBucket: 'default');
  await cellar.open();
  final volume = await cellar.volumes.create('profiles/ada');
  final folder = switch (volume) {
    VolumeDirectory(:final path) => path,
    VolumeIndexedDb(:final databaseName) => databaseName,
    VolumeOpfsDirectory() => throw UnsupportedError(
      'this example runs on the native file system, where a volume is a folder',
    ),
  };
  // An engine owns what it keeps here; cellar only gives it a place.
  File('$folder/profile.db')
    ..createSync()
    ..writeAsBytesSync([1, 2, 3, 4]);
  final lines = [
    'volume.form: ${volume.runtimeType}',
    'volume.listed: ${(await cellar.volumes.list()).join(',')}',
    'volume.size: ${await cellar.volumes.size('profiles/ada')}',
    'volume.objects: ${(await cellar.listKeys('')).length}',
  ];
  await cellar.volumes.delete('profiles/ada');
  lines.add('volume.deleted: ${!Directory(folder).existsSync()}');
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  return lines;
}

// ── backend — hand-built stacks ────────────────────────────────────────

Future<List<String>> backendShowcase(String path) async {
  final store = MemoryPartStore(maxValueBytes: 64 * 1024);
  final backend = PartStoreBackend(store: store, partSize: 1024);
  final cellar = Cellar.withBackends(
    {'main': backend},
    defaultBucket: 'main',
    keyPrefix: 'user/alice',
  );
  await cellar.open();
  await cellar.write('blob', Uint8List(3000));
  final lines = [
    'backend.size: ${(await cellar.head('blob'))?.size}',
    'backend.keys: ${(await cellar.listKeys('')).join(',')}',
  ];
  await cellar.dispose();
  await backend.dispose();
  return lines;
}

// ── errors — typed, each one a StorageError ────────────────────────────

Future<List<String>> errorShowcase(String path) async {
  final backends = {'default': FileSystemBackend('$path/default')};
  final cellar = Cellar.withBackends(backends, defaultBucket: 'default');
  await cellar.open();
  var caught = 'none';
  try {
    await cellar.read('missing');
  } on ObjectNotFoundError catch (e) {
    caught = e.runtimeType.toString();
  }
  var rejected = 'none';
  try {
    validateKey('../escape');
  } on InvalidKeyError catch (e) {
    rejected = e.runtimeType.toString();
  }
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  return ['errors.missing: $caught', 'errors.badKey: $rejected'];
}

Future<void> main() async {
  for (final line in await runShowcase()) {
    stdout.writeln(line);
  }
}

// ── A toy cipher, only to show the two seams ───────────────────────────
//
// XOR with the key and a checksum per chunk. NOT secure: use libsodium,
// Web Crypto or a vetted cipher in real code.

class _FixedKey implements EncryptionKeyResolver {
  const _FixedKey(this.key);
  final Object key;

  @override
  Future<Object?> resolveKey(String storageKey) async => key;

  @override
  void clearCache() {}
}

class XorEncryptor implements ObjectEncryptor {
  static const _magic = [0x58, 0x4F, 0x52, 0x21]; // "XOR!"

  @override
  int get headerSize => 32;

  @override
  int get chunkMacSize => 4;

  // The key and the header's random nonce, so that the same bytes give another
  // ciphertext each time.
  Uint8List _xor(List<int> bytes, Object key, Uint8List header) {
    final k = utf8.encode(key.toString());
    return Uint8List.fromList([
      for (var i = 0; i < bytes.length; i++)
        bytes[i] ^ k[i % k.length] ^ header[16 + i % 16],
    ]);
  }

  // The MAC of a chunk covers the key, the whole header, the chunk's place,
  // whether it is the last one, and its bytes. So a chunk that was changed,
  // moved, cut off or put into another object fails.
  Uint8List _mac(
    Object key,
    Uint8List header,
    int chunkIndex,
    List<int> bytes, {
    required bool last,
  }) {
    var hash = 17;
    for (final part in [
      utf8.encode(key.toString()),
      header,
      [chunkIndex, last ? 1 : 0],
      bytes,
    ]) {
      for (final byte in part) {
        hash = (hash * 65599 + byte + 1) & 0xFFFFFFFF;
      }
    }
    return Uint8List(4)..buffer.asByteData().setUint32(0, hash);
  }

  Uint8List _header(int originalSize, int chunkSize) {
    final header = Uint8List(headerSize)..setRange(0, 4, _magic);
    final view = header.buffer.asByteData();
    view.setUint32(4, originalSize, Endian.little);
    view.setUint32(12, chunkSize, Endian.little);
    final random = Random.secure();
    for (var i = 16; i < headerSize; i++) {
      header[i] = random.nextInt(256);
    }
    return header;
  }

  @override
  Future<Uint8List> encryptBytes(
    Uint8List plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  }) async {
    final header = _header(plaintext.length, chunkSize);
    final out = BytesBuilder()..add(header);
    var index = 0;
    for (var at = 0; at < plaintext.length || index == 0; at += chunkSize) {
      final end = at + chunkSize < plaintext.length
          ? at + chunkSize
          : plaintext.length;
      final sealed = _xor(plaintext.sublist(at, end), key, header);
      out
        ..add(sealed)
        ..add(
          _mac(key, header, index++, sealed, last: end == plaintext.length),
        );
    }
    return out.takeBytes();
  }

  @override
  Stream<List<int>> encryptStream(
    Stream<List<int>> plaintext,
    Object key, {
    int chunkSize = ObjectEncryptor.defaultChunkSize,
  }) async* {
    // The size is unknown until the stream ends, so the header says 0.
    // cellar works the size out from the stored length and the chunk size.
    final header = _header(0, chunkSize);
    yield header;
    final pending = BytesBuilder();
    var index = 0;
    List<int> seal(List<int> chunk, {required bool last}) {
      final sealed = _xor(chunk, key, header);
      return [...sealed, ..._mac(key, header, index++, sealed, last: last)];
    }

    await for (final piece in plaintext) {
      pending.add(piece);
      // A full chunk waits for one more byte: it can be the last one.
      while (pending.length > chunkSize) {
        final all = pending.takeBytes();
        yield seal(all.sublist(0, chunkSize), last: false);
        pending.add(all.sublist(chunkSize));
      }
    }
    yield seal(pending.takeBytes(), last: true);
  }

  @override
  EncryptionHeader parseHeader(Uint8List headerBytes) {
    if (!isEncrypted(headerBytes) || headerBytes.length < headerSize) {
      throw InvalidHeaderError('(unknown)', cause: 'not an XOR! header');
    }
    final view = ByteData.sublistView(headerBytes);
    final originalSize = view.getUint32(4, Endian.little);
    final chunkSize = view.getUint32(12, Endian.little);
    return EncryptionHeader(
      chunkSize: chunkSize,
      originalSize: originalSize,
      // cellar hands these bytes to decryptChunk. With the whole header, the
      // MAC can cover it.
      nonce: Uint8List.fromList(headerBytes.sublist(0, headerSize)),
      headerSize: headerSize,
      chunkCount: (originalSize + chunkSize - 1) ~/ chunkSize,
    );
  }

  @override
  Future<Uint8List> decryptChunk(
    Uint8List chunkWithMac,
    Object key,
    Uint8List nonce,
    int chunkIndex, {
    required bool isFinalChunk,
  }) async {
    if (chunkWithMac.length < chunkMacSize) {
      throw ChunkVerificationError('(unknown)', chunkIndex);
    }
    final body = Uint8List.sublistView(
      chunkWithMac,
      0,
      chunkWithMac.length - chunkMacSize,
    );
    final mac = Uint8List.sublistView(
      chunkWithMac,
      chunkWithMac.length - chunkMacSize,
    );
    final expected = _mac(key, nonce, chunkIndex, body, last: isFinalChunk);
    for (var i = 0; i < chunkMacSize; i++) {
      if (mac[i] != expected[i]) {
        throw ChunkVerificationError('(unknown)', chunkIndex);
      }
    }
    return _xor(body, key, nonce);
  }

  @override
  Future<Uint8List> decryptBytes(Uint8List ciphertext, Object key) async {
    final out = BytesBuilder();
    await for (final chunk in decryptStream(Stream.value(ciphertext), key)) {
      out.add(chunk);
    }
    return out.takeBytes();
  }

  @override
  Stream<List<int>> decryptStream(
    Stream<List<int>> ciphertext,
    Object key,
  ) async* {
    final pending = BytesBuilder();
    Uint8List? header;
    var frame = 0;
    var index = 0;
    await for (final piece in ciphertext) {
      pending.add(piece);
      if (header == null && pending.length >= headerSize) {
        final all = pending.takeBytes();
        header = all.sublist(0, headerSize);
        frame = parseHeader(header).chunkSize + chunkMacSize;
        pending.add(all.sublist(headerSize));
      }
      while (header != null && pending.length > frame) {
        final all = pending.takeBytes();
        yield await decryptChunk(
          Uint8List.fromList(all.sublist(0, frame)),
          key,
          header,
          index++,
          isFinalChunk: false,
        );
        pending.add(all.sublist(frame));
      }
    }
    if (header == null) {
      throw InvalidHeaderError('(unknown)', cause: 'not an XOR! header');
    }
    yield await decryptChunk(
      pending.takeBytes(),
      key,
      header,
      index,
      isFinalChunk: true,
    );
  }

  @override
  bool isEncrypted(Uint8List bytes) {
    if (bytes.length < 4) return false;
    for (var i = 0; i < 4; i++) {
      if (bytes[i] != _magic[i]) return false;
    }
    return true;
  }
}
