// vm-only: the 1.0.0 application runs against a real folder through dart:io.
/// The 1.0.0 application of the downgrade law (see ARCHITECTURE, Downgrades),
/// corrected by measurement: it opens a native store at `<app-root>/default`
/// through cellar 1.0.0 from pub.dev in two phases.
///
/// The first phase has a lifecycle limit above the store's total:
/// `listKeys('')` and `list('')` succeed and name cellar's own `.cellar/`
/// entries among the objects; `list(prefix)` under a prefix that holds
/// objects works; the lifecycle pass evicts nothing; by-key reads, writes,
/// replaces and deletes work.
///
/// The second phase opens the same store with a tight limit (1 byte): every
/// `.cellar/` entry attempts its delete and is refused with
/// `InvalidKeyError` through `onEvictionError`, while the real objects go.
/// The driver hashes `.cellar/` across both phases and reopens with 2.0.0.
///
/// On the web 1.0.0's first use of a 2.0.0 store fails with its `StateError`
/// (the browser refuses the version 1 open of a version 2 database); the
/// package's browser test asserts that.
library;

import 'dart:convert';
import 'dart:io';

import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart'
    show ChunkedBackend, FileSystemBackend;

Map<String, Object?> _errorOf(String? key, Object error) => {
  'key': key,
  'error': '$error',
};

Future<void> main(List<String> args) async {
  if (args.length != 3) {
    stderr.writeln('usage: old_app <app-root> <plan.json> <report.json>');
    exit(2);
  }
  final root = args[0];
  final plan =
      jsonDecode(File(args[1]).readAsStringSync()) as Map<String, Object?>;
  final report = <String, Object?>{};
  final encrypted = plan['encrypt'] == true;
  final readOnly = plan['readOnly'] == true;
  final chunked = plan['chunked'] == true;

  // Phase 1: a limit above the total. 1.0.0 lists cellar's own names as
  // objects and its lifecycle pass evicts nothing.
  final hugeErrors = <Map<String, Object?>>[];
  final huge = chunked
      ? Cellar.withBackends({
          'default': ChunkedBackend(
            backing: FileSystemBackend('$root/default'),
            chunkSize: 65536,
          ),
        }, defaultPartition: 'default')
      : Cellar.atPath(
          root,
          name: 'app',
          partitions: const {
            'default': PartitionConfig(lifecycle: Lifecycle(maxBytes: 1 << 30)),
          },
          encryption: encrypted
              ? const CellarEncryption(
                  encryptor: _DgEncryptor(),
                  keyResolver: _DgKey(),
                )
              : null,
          onEvictionError: (bucket, key, error) =>
              hugeErrors.add(_errorOf(key, error)),
        );
  await huge.open();
  try {
    final listed = await huge.listKeys('');
    report['listed'] = listed;
    try {
      final infos = await huge.list('');
      report['listedWithInfo'] = [for (final info in infos) info.key];
      report['listError'] = null;
    } on Object catch (error) {
      report['listError'] = '$error';
    }

    final prefixLists = <String, Object?>{};
    for (final prefix
        in (plan['listPrefixes'] as List? ?? const []).cast<String>()) {
      try {
        final infos = await huge.list(prefix);
        prefixLists[prefix] = [
          for (final info in infos)
            {
              'key': info.key,
              'size': info.size,
              'contentType': info.contentType,
              'metadata': info.metadata,
            },
        ];
      } catch (error) {
        prefixLists[prefix] = {'error': '$error'};
      }
    }
    report['prefixLists'] = prefixLists;

    try {
      if (!readOnly) await huge.runLifecycleNow();
      report['hugeLifecycleError'] = null;
    } catch (error) {
      report['hugeLifecycleError'] = '$error';
    }
    report['hugeErrors'] = hugeErrors;

    final read = <String, Object?>{};
    for (final key in (plan['read']! as List).cast<String>()) {
      try {
        final bytes = await huge.read(key);
        final info = await huge.head(key);
        read[key] = {
          'bytes': base64Encode(bytes),
          'size': info?.size,
          'contentType': info?.contentType,
          'metadata': info?.metadata,
        };
      } catch (error) {
        read[key] = {'error': '$error'};
      }
    }
    report['read'] = read;

    final ranges = <Map<String, Object?>>[];
    for (final raw
        in (plan['ranges'] as List? ?? const []).cast<Map<String, Object?>>()) {
      final key = raw['key']! as String;
      final start = raw['start']! as int;
      final length = raw['length']! as int;
      try {
        final bytes = await huge.readRange(key, start: start, length: length);
        ranges.add({'key': key, 'start': start, 'bytes': base64Encode(bytes)});
      } catch (error) {
        ranges.add({'key': key, 'start': start, 'error': '$error'});
      }
    }
    report['ranges'] = ranges;

    final writes = <String, Object?>{};
    for (final raw in (plan['writes']! as List).cast<Map<String, Object?>>()) {
      final key = raw['key']! as String;
      try {
        await huge.write(
          key,
          base64Decode(raw['bytes']! as String),
          contentType: raw['contentType'] as String?,
          metadata:
              (raw['metadata'] as Map?)?.cast<String, String>() ?? const {},
        );
        writes[key] = 'ok';
      } catch (error) {
        writes[key] = '$error';
      }
    }
    report['writes'] = writes;

    final deletes = <String, Object?>{};
    for (final key in (plan['deletes']! as List).cast<String>()) {
      try {
        await huge.delete(key);
        deletes[key] = 'ok';
      } catch (error) {
        deletes[key] = '$error';
      }
    }
    report['deletes'] = deletes;
    report['listedAfter'] = await huge.listKeys('');
  } finally {
    await huge.close();
  }

  // Phase 2: a tight limit. Every `.cellar/` entry's delete is refused with
  // InvalidKeyError through onEvictionError; the objects it evicts are only
  // objects. The driver hashes `.cellar/` around this.
  final tightErrors = <Map<String, Object?>>[];
  final tight = Cellar.atPath(
    root,
    name: 'app',
    partitions: const {
      'default': PartitionConfig(lifecycle: Lifecycle(maxBytes: 1)),
    },
    onEvictionError: (bucket, key, error) =>
        tightErrors.add(_errorOf(key, error)),
  );
  await tight.open();
  try {
    try {
      if (!readOnly) await tight.runLifecycleNow();
      report['tightLifecycleError'] = null;
    } catch (error) {
      report['tightLifecycleError'] = '$error';
    }
    report['tightErrors'] = tightErrors;
  } finally {
    await tight.close();
  }

  File(args[2]).writeAsStringSync(jsonEncode(report));
}

/// The test encryptor of the 1.0.0 side: a fixed magic, then the bytes XORed
/// with one value. It is not secure and stands in for the app's own cipher.
const List<int> _dgMagic = [0x44, 0x47, 0x58, 0x31];

Uint8List _dgXor(List<int> bytes) =>
    Uint8List.fromList([for (final b in bytes) b ^ 0x5a]);

final class _DgEncryptor implements FileEncryptor {
  const _DgEncryptor();

  @override
  int get headerSize => _dgMagic.length;

  @override
  int get chunkMacSize => 0;

  @override
  Stream<List<int>> encryptStream(
    Stream<List<int>> plaintext,
    Object key, {
    int chunkSize = FileEncryptor.defaultChunkSize,
  }) async* {
    final builder = BytesBuilder()..add(_dgMagic);
    await for (final piece in plaintext) {
      builder.add(_dgXor(piece));
    }
    yield builder.takeBytes();
  }

  @override
  Future<Uint8List> encryptBytes(
    Uint8List plaintext,
    Object key, {
    int chunkSize = FileEncryptor.defaultChunkSize,
  }) async => Uint8List.fromList([..._dgMagic, ..._dgXor(plaintext)]);

  @override
  Stream<List<int>> decryptStream(
    Stream<List<int>> ciphertext,
    Object key,
  ) async* {
    final builder = BytesBuilder();
    await for (final piece in ciphertext) {
      builder.add(piece);
    }
    yield await decryptBytes(builder.takeBytes(), key);
  }

  @override
  Future<Uint8List> decryptChunk(
    Uint8List chunkWithMac,
    Object key,
    Uint8List nonce,
    int chunkIndex,
  ) async => _dgXor(chunkWithMac);

  @override
  Future<Uint8List> decryptBytes(Uint8List ciphertext, Object key) async =>
      _dgXor(ciphertext.sublist(_dgMagic.length));

  @override
  ({
    int chunkSize,
    int originalSize,
    Uint8List nonce,
    int headerSize,
    int chunkCount,
  })
  parseHeader(Uint8List headerBytes) => (
    chunkSize: FileEncryptor.defaultChunkSize,
    originalSize: headerBytes.length - _dgMagic.length,
    nonce: Uint8List(0),
    headerSize: _dgMagic.length,
    chunkCount: 1,
  );

  @override
  bool isEncrypted(Uint8List bytes) =>
      bytes.length >= _dgMagic.length &&
      List.generate(_dgMagic.length, (i) => bytes[i]).join() == _dgMagic.join();
}

final class _DgKey implements EncryptionKeyResolver {
  const _DgKey();

  @override
  Future<Object?> resolveKey(String storageKey) async => 'dgk';

  @override
  void clearCache() {}
}
