import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/format/sidecar.dart'
    show sidecarMarkField, sidecarMarkVersion;
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/backends/part_store/part_store_backend.dart'
    show partStoreFormatMarkKey;
import 'package:cellar/src/decorators/encrypted/format/encrypted_ladder.dart'
    show decryptTempMarker;
import 'package:cellar/src/rules/key_validation.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/fake_encryptor.dart';
import '../../harness/in_memory_backend.dart';
import '../../harness/temp_dir.dart';
import '../../harness/forwarding_part_store.dart';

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

    test('the part-store format mark key', () {
      expect(partStoreFormatMarkKey, '.cellar/format');
    });

    test('the old chunk record markers are frozen in the upgrade', () {
      final source = _read(
        'lib/src/decorators/chunked_upgrade/from_1/chunked_from_1_reader.dart',
      );
      expect(source, contains("'__manifest'"));
      expect(source, contains("'__g'"));
      expect(source, contains("'__c'"));
    });

    test('encrypted temp marker and its hidden mark key', () {
      expect(decryptTempMarker, '.__decrypted.');
      expect(encryptedStateKey, '.cellar-state-encrypted');
      expect(stateKey, '.cellar-state');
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
      expect(keysOf(written), {
        sidecarMarkField,
        'contentType',
        'metadata',
        'body',
        'rev',
        'previous',
      });
      expect(written[sidecarMarkField], sidecarMarkVersion);
      expect(keysOf(written['body']), {'size', 'modified', 'crc32'});
      expect(keysOf(written['previous']), {
        sidecarMarkField,
        'contentType',
        'metadata',
        'body',
      });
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

    test('a part-store record is a map of named fields at the object key, '
        'with a format mark record', () async {
      final store = ForwardingPartStore.memory(maxValueBytes: 64 * 1024);
      final engine = PartStoreBackend(store: store, partSize: 4);
      addTearDown(engine.dispose);

      await engine.write('doc', Uint8List.fromList(List.filled(10, 7)));

      final mark = jsonDecode(
        utf8.decode((await store.readRecord(partStoreFormatMarkKey))!.value),
      );
      expect(mark, {'v': 1, 'born': 1, 'minor': 0});
      final record = jsonDecode(
        utf8.decode((await store.readRecord('doc'))!.value),
      ) as Map;
      expect(record.keys.toSet(), {
        'v',
        'rev',
        'generation',
        'partCount',
        'partSize',
        'size',
        'contentType',
        'metadata',
        'writtenAt',
      });
      expect(record['partCount'], 3);
      expect(record['partSize'], 4);
      expect(record['size'], 10);
      expect(store.partGenerations, {record['generation']});
      expect(store.partIndices(record['generation']! as String), [0, 1, 2]);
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
      expect(stored!.metadata['cellar.encrypted'], 'true');
      expect(stored.metadata['cellar.originalSize'], '4');
    });

    test('a native bucket lives at "<root>/<name>/<bucket>"', () async {
      final dir = await makeTempDir();
      addTearDown(() => dir.delete(recursive: true));

      final cellar = Cellar(
        name: 'frozen_app',
        buckets: {'main': const BucketConfig()},
        defaultBucket: 'main',
        roots: StorageRoots(
          persistent: dir.path,
          purgeable: '${dir.path}/cache',
        ),
      );
      await cellar.open();
      addTearDown(cellar.dispose);

      await cellar.write('note', Uint8List.fromList([1]));

      expect(File('${dir.path}/frozen_app/main/note').existsSync(), isTrue);
    });
  });

  group('frozen: the names inside a volume folder', () {
    test('the marker and the folder of the engine', () {
      const wrapper = '/s/.cellar/volumes/k/.v0123456789abcdef';
      expect(StorePaths.isVolumeWrapperName('.v0123456789abcdef'), isTrue);
      expect(StorePaths.volumeMarkerOf(wrapper), '$wrapper/made');
      expect(StorePaths.volumeDataOf(wrapper), '$wrapper/data');
    });
  });

  group('frozen: browser-only literals', () {
    // The VM cannot construct an IndexedDB backend, so these are pinned as
    // source text. Every fragment is free of renamed identifiers.
    test('the IndexedDB object stores and the volume name shape', () {
      final backend = _read(
        'lib/src/backends/indexed_db/indexed_db_backend_web.dart',
      );
      final store = [
        for (final entity in Directory(
          'lib/src/backends/indexed_db/store',
        ).listSync())
          if (entity is File) entity.readAsStringSync(),
      ].join('\n');
      expect(store, contains('final class IdbConnection'));
      final schema = _read(
        'lib/src/backends/indexed_db/format/indexed_db_schema.dart',
      );
      final format = _read(
        'lib/src/backends/indexed_db/format/indexed_db_format.dart',
      );
      final names = _read(
        'lib/src/backends/indexed_db/format/indexed_db_names.dart',
      );
      expect(
        names,
        contains("const String indexedDbObjectsStore = 'objects';"),
      );
      expect(names, contains("const String indexedDbPartsStore = 'parts';"));
      expect(
        names,
        contains("const String indexedDbReservedStore = 'reserved';"),
      );
      expect(
        names,
        contains("const String indexedDbVolumesKind = 'volumes/';"),
      );
      expect(
        names,
        contains("const String indexedDbTombstonePrefix = '.tombstone/';"),
      );
      expect(names, contains("const String indexedDbCommitsKey = 'commits';"));
      expect(names, contains("const String indexedDbFormatKey = 'format';"));
      expect(schema, contains('const int indexedDbSchemaVersion = 2;'));
      expect(format, contains('const int indexedDbFormatVersion = 2;'));
      expect(backend, isNot(contains("'engines'")));
      expect(store, isNot(contains("'engines'")));
      expect('__volume__'.allMatches('$backend$store').length, 1);
      expect(
        _read(
          'lib/src/decorators/encrypted/format/from_1/'
          'encrypted_from_1_leftovers.dart',
        ),
        contains("const String decryptTempMarker = '.__decrypted.';"),
      );
      expect(
        _read('lib/src/backends/file_system/format/file_system_format.dart'),
        contains("const String formatMarkName = 'format';"),
      );
      expect(schema, contains('  1: [indexedDbFrom1FilesStore],\n'));
      expect(
        schema,
        contains(
          '  2: [\n'
          '    indexedDbFrom1FilesStore,\n'
          '    indexedDbObjectsStore,\n'
          '    indexedDbPartsStore,\n'
          '    indexedDbReservedStore,\n'
          '  ],\n',
        ),
      );
      expect(
        schema,
        contains('int databaseVersionOf(int schema) => schema * 1000;'),
      );
      expect(
        schema,
        contains(
          'int schemaOf(int version) => version < 1000 ? 1 : version ~/ 1000;',
        ),
      );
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
  // A checkout on Windows may end the lines in another way.
  return file.readAsStringSync().replaceAll('\r\n', '\n');
}

class _FixedKey implements EncryptionKeyResolver {
  const _FixedKey();

  @override
  Future<Object?> resolveKey(String storageKey) async => 'k';

  @override
  void clearCache() {}
}
