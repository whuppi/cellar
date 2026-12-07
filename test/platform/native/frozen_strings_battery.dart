import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/backends/file_system/os/windows_file_system_os.dart';
import 'package:cellar/src/core/key_validation.dart';
import 'package:test/test.dart';

import '../../harness/fake_encryptor.dart';
import '../../harness/in_memory_backend.dart';
import '../../harness/temp_dir.dart';

/// Every string cellar persists, pinned.
///
/// A Dart identifier may be renamed; a byte on disk may not. A rename that
/// reaches a stored string silently orphans every object, database and
/// sidecar already written under the old name — and nothing fails until a
/// user's data is already unreachable. This suite is the wall.
///
/// Three mechanisms, because the strings live in three kinds of place:
///
/// 1. Public constants — compared against the frozen literal directly.
/// 2. Behaviour — a real write through the layer, then an assertion on the
///    keys, filenames and metadata keys it produced. The strongest form:
///    it pins what actually lands, not what the source says.
/// 3. Source text — for the browser-only literals no VM test can reach.
///    Each pinned fragment is chosen to contain no identifier any rename
///    touches, so it stays valid across a vocabulary sweep.
void registerFrozenStringsTests() {
  group('frozen: public constants', () {
    test('filesystem suffixes', () {
      expect(FileSystemBackend.tombstoneSuffix, '.cellar_tombstone.');
      expect(FileSystemBackend.writeTempSuffix, '.cellar_write.');
      expect(WindowsFileSystemOs.tombstoneSuffix, '.cellar_tombstone.');
    });

    test('the names a key may not carry in a segment, declared once', () {
      expect(sidecarSuffix, '.meta.json');
      expect(writeTempSuffix, '.cellar_write.');
      expect(tombstoneSuffix, '.cellar_tombstone.');
    });

    test(
      'the folder of a filesystem bucket that holds cellar\'s own files',
      () {
        expect(reservedFolderName, '.cellar');
      },
    );

    test('chunk record markers', () {
      expect(ChunkedBackend.manifestSuffix, '__manifest');
      expect(ChunkedBackend.generationPrefix, '__g');
      expect(ChunkedBackend.chunkPrefix, '__c');
    });

    test('encrypted temp marker', () {
      expect(EncryptedBackend.decryptTempMarker, '.__decrypted.');
    });

    test('the default bucket name', () {
      expect(defaultBucketName, 'default');
    });
  });

  group('frozen: what lands on disk', () {
    test('the filesystem sidecar is "<key>.meta.json" holding '
        'contentType and metadata', () async {
      final dir = await makeTempDir();
      addTearDown(() => dir.delete(recursive: true));
      final backend = FileSystemBackend(dir.path);
      addTearDown(backend.dispose);

      await backend.write(
        'photos/sunset',
        Uint8List.fromList([1, 2, 3]),
        const WriteOptions(
          contentType: 'image/png',
          metadata: {'album': 'trip'},
        ),
      );

      final sidecar = File('${dir.path}/photos/sunset.meta.json');
      expect(sidecar.existsSync(), isTrue);
      final decoded = jsonDecode(sidecar.readAsStringSync()) as Map;
      // Version 1.0.0 wrote these two fields and an older build reads
      // them; the other fields are pinned in the next test.
      expect(decoded.keys, containsAll(['contentType', 'metadata']));
      expect(decoded['contentType'], 'image/png');
      expect(decoded['metadata'], {'album': 'trip'});
    });

    test('a replaced object\'s sidecar adds "body" and "previous" to the '
        'two frozen fields', () async {
      final dir = await makeTempDir();
      addTearDown(() => dir.delete(recursive: true));
      final backend = FileSystemBackend(dir.path);
      addTearDown(backend.dispose);
      const options = WriteOptions(
        contentType: 'image/png',
        metadata: {'album': 'trip'},
      );

      Map<Object?, Object?> sidecar() =>
          jsonDecode(File('${dir.path}/k.meta.json').readAsStringSync())
              as Map<Object?, Object?>;
      Set<Object?> keysOf(Object? map) => (map! as Map).keys.toSet();

      await backend.write('k', Uint8List.fromList([1, 2, 3]), options);
      var written = sidecar();
      expect(keysOf(written), {'contentType', 'metadata', 'body', 'previous'});
      expect(keysOf(written['body']), {'size', 'modified', 'crc32'});
      expect(keysOf(written['previous']), {'contentType', 'metadata', 'body'});
      expect((written['previous']! as Map)['body'], isNull);

      await backend.write('k', Uint8List.fromList([4, 5]), options);
      written = sidecar();
      final previous = written['previous']! as Map;
      expect(keysOf(previous['body']), {'size', 'modified', 'crc32'});

      // The operating system copies a copy's bytes, so no checksum is taken.
      await backend.write('src', Uint8List.fromList([9]), options);
      await backend.copy('src', 'k');
      expect(keysOf(sidecar()['body']), {'size', 'modified'});
    });

    test('a sidecar with only the two fields of version 1.0.0 still gives '
        'its content type and metadata', () async {
      final dir = await makeTempDir();
      addTearDown(() => dir.delete(recursive: true));
      File('${dir.path}/k').writeAsBytesSync([1, 2, 3]);
      File('${dir.path}/k.meta.json').writeAsStringSync(
        jsonEncode({
          'contentType': 'image/png',
          'metadata': {'album': 'trip'},
        }),
      );
      final backend = FileSystemBackend(dir.path);
      addTearDown(backend.dispose);

      final info = (await backend.head('k'))!;
      expect(info.contentType, 'image/png');
      expect(info.metadata, {'album': 'trip'});
      expect((await backend.list('')).single.metadata, {'album': 'trip'});
    });

    test('chunk records are "<key>__g<gen>__c<index>" beside '
        '"<key>__manifest"', () async {
      final backing = InMemoryBackend();
      final chunked = ChunkedBackend(inner: backing, chunkSize: 4);
      addTearDown(chunked.dispose);

      await chunked.write('doc', Uint8List.fromList(List.filled(10, 7)));

      final keys = (await backing.list('')).map((o) => o.key).toSet();
      final generation = (await chunked.manifestFor('doc'))!.generation;
      expect(keys, {
        'doc__g${generation}__c0',
        'doc__g${generation}__c1',
        'doc__g${generation}__c2',
        'doc__manifest',
      });
    });

    test('the chunk manifest carries generation, chunkCount, '
        'totalSize', () async {
      final backing = InMemoryBackend();
      final chunked = ChunkedBackend(inner: backing, chunkSize: 4);
      addTearDown(chunked.dispose);

      await chunked.write('doc', Uint8List.fromList(List.filled(10, 7)));

      final manifest = await backing.head('doc__manifest');
      expect(manifest!.metadata.keys.toSet(), {
        'generation',
        'chunkCount',
        'totalSize',
      });
      expect(
        manifest.metadata['generation'],
        matches(RegExp(r'^[1-9][0-9]{9,14}$')),
        reason: 'a random generation: at least 10^9, at most 15 digits',
      );
      expect(manifest.metadata['chunkCount'], '3');
      expect(manifest.metadata['totalSize'], '10');
    });

    test('the encrypted sidecar carries encrypted and originalSize', () async {
      final inner = InMemoryBackend();
      final encrypted = EncryptedBackend(
        inner: inner,
        encryptor: FakeEncryptor(),
        keyResolver: const _FixedKey(),
      );
      addTearDown(encrypted.dispose);

      await encrypted.write('secret', Uint8List.fromList([9, 9, 9, 9]));

      final stored = await inner.head('secret');
      expect(stored!.metadata['encrypted'], 'true');
      expect(stored.metadata['originalSize'], '4');
    });

    test('a native bucket lives at "<root>/<name>/<bucket>"', () async {
      final dir = await makeTempDir();
      addTearDown(() => dir.delete(recursive: true));

      final cellar = Cellar(
        name: 'frozen_app',
        buckets: {'main': const BucketConfig()},
        defaultBucket: 'main',
        roots: StorageRoots(support: dir.path, cache: '${dir.path}/cache'),
      );
      await cellar.open();
      addTearDown(cellar.dispose);

      await cellar.write('note', Uint8List.fromList([1]));

      expect(File('${dir.path}/frozen_app/main/note').existsSync(), isTrue);
    });
  });

  group('frozen: browser-only literals', () {
    // The VM cannot construct an IndexedDB backend, so these are pinned as
    // source text. Every fragment is free of renamed identifiers.
    test('the IndexedDB object stores and the volume name shape', () {
      final source = _read(
        'lib/src/backends/indexed_db/indexed_db_backend_web.dart',
      );
      expect(source, contains("static const _storeName = 'files';"));
      expect(source, contains("static const _volumesStore = 'volumes';"));
      expect(
        source,
        contains("static const _tombstonePrefix = '.tombstone/';"),
      );
      expect(source, contains('static const _dbVersion = 3;'));
      expect(
        source,
        contains("static const _legacyRegistryStore = 'engines';"),
      );
      expect('__volume__'.allMatches(source).length, 1);
      expect(source, contains("db.createObjectStore(_storeName)"));
      expect(source, contains("db.createObjectStore(_volumesStore)"));
    });

    test('a web bucket is one IndexedDB database named '
        '"<name>__<bucket>"', () {
      final source = _read(
        'lib/src/cellar/default_backend/default_backend_web.dart',
      );
      expect(source, contains(r"databaseName: '${name}__$"));
    });
  });
}

/// Reads a package source file. `dart test` runs from the package root.
String _read(String relativePath) {
  final file = File(relativePath);
  if (!file.existsSync()) {
    fail(
      'cannot read $relativePath — run this suite from the package root '
      '(the Makefile does).',
    );
  }
  return file.readAsStringSync();
}

class _FixedKey implements EncryptionKeyResolver {
  const _FixedKey();

  @override
  Future<Object?> resolveKey(String storageKey) async => 'k';

  @override
  void clearCache() {}
}
