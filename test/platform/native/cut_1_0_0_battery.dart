/// Objects of an encrypted bucket as a cut of 1.0.0 leaves them. 1.0.0 puts the
/// body first and its metadata file after it, so a kill or a full disk between
/// the two leaves a body with no metadata file, or with the file of the object
/// before it. Each state was made by the 1.0.0 package itself
/// (test/fixtures/cut_1_0_0), and the bytes asserted are the ones 1.0.0 read
/// from it.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../../tool/compat/api_2/encryptor.dart';
import '../../harness/test_encryption.dart';
import '../../harness/in_memory_backend.dart';
import '../../harness/temp_dir.dart';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

const _states = {
  'write-kill': 'a write killed before its metadata file',
  'write-full': 'a write whose metadata file met a full disk',
  'writeStream-kill': 'a streamed write killed before its metadata file',
  'writeStream-full': 'a streamed write whose metadata file met a full disk',
  'looked': 'a short metadata file that 1.0.0 deleted at a head',
  'stale': 'an encrypted write over a plain object, killed in between',
  'rev': 'a plain write over an encrypted object, killed in between',
};

/// This build's layer, which reads what 1.0.0 encrypted with these keys.
final _encryption = testEncryption(
  encryptorFormat: EncryptorFormat(
    encryptor: const TestObjectEncryptorV2(),
    keyResolver: const _KeyPerName(),
  ),
);

/// Objects of four chunks that 1.0.0 wrote whole and that lost their last ones,
/// under an encryptor that does not mark the last chunk, as none of 1.0.0 does.
/// 1.0.0 itself threw at each read of them (make_states.sh prints it).
void registerShortened100Tests() {
  final content = Uint8List.fromList([for (var i = 0; i < 200; i++) i]);
  const state = 'test/fixtures/cut_1_0_0/chunks';
  // The header of `buffered` names 200 bytes. The one of `streamed` names 0,
  // and only its metadata file says 200.
  const objects = ['buffered', 'streamed'];

  Future<Directory> folder() async {
    final made = await makeTempDir('cellar_short_');
    addTearDown(() => made.delete(recursive: true));
    return made;
  }

  /// A store that holds [key] as 1.0.0 left it, of [length] bytes.
  final stores = <String, Future<StorageBackend> Function(String, int)>{
    'the filesystem': (key, length) async {
      final at = await folder();
      final bytes = File('$state/$key').readAsBytesSync();
      File('${at.path}/$key').writeAsBytesSync(bytes.sublist(0, length));
      File('$state/$key.meta.json').copySync('${at.path}/$key.meta.json');
      return _storeAt(at);
    },
    'a store that keeps bytes and metadata in one record': (key, length) async {
      final inner = InMemoryBackend();
      final record =
          jsonDecode(File('$state/$key.meta.json').readAsStringSync()) as Map;
      await inner.write(
        key,
        File('$state/$key').readAsBytesSync().sublist(0, length),
        WriteOptions(
          contentType: record['contentType'] as String?,
          metadata: (record['metadata'] as Map).cast(),
        ),
      );
      return inner;
    },
  };

  for (final MapEntry(key: place, value: laid) in stores.entries) {
    group('an object of 1.0.0 that lost its last chunks, on $place:', () {
      for (final key in objects) {
        EncryptedBackend over(StorageBackend inner) =>
            encryptedOver(inner, encryption: _encryption);

        test('$key, whole, reads as before', () async {
          final layer = over(await laid(key, 248));
          expect((await layer.head(key))!.size, 200);
          expect(await layer.read(key), content);
          expect([
            for (final piece in await layer.readStream(key).toList()) ...piece,
          ], content);
          expect(
            await layer.readRange(key, start: 190, length: 50),
            content.sublist(190),
          );
          expect(await layer.readRange(key, start: 200, length: 5), isEmpty);
          expect(await layer.readRange(key, start: 900, length: 5), isEmpty);
          await layer.copy(key, 'copied');
          expect(await layer.read('copied'), content);
        });

        for (final chunks in [1, 2, 3]) {
          test('$key, cut to $chunks chunks, is corrupt for every read, '
              'and no copy or move of it lands', () async {
            final inner = await laid(key, 32 + 68 * chunks);
            // On the filesystem the header is read. Elsewhere the record's size
            // is believed while the stored bytes have room for it, and the last
            // chunk is too short to be missed.
            final seenByHead = place == 'the filesystem' || chunks < 3;
            final layer = over(inner);
            final corrupt = throwsA(isA<CorruptedObjectError>());
            if (seenByHead) {
              await expectLater(layer.head(key), corrupt);
            } else {
              expect((await layer.head(key))!.size, 200);
            }
            await expectLater(layer.read(key), corrupt);
            await expectLater(layer.readStream(key).toList(), corrupt);
            for (final start in [0, 64 * chunks - 5, 64 * chunks, 190, 900]) {
              await expectLater(
                layer.readRange(key, start: start, length: 10),
                corrupt,
                reason: 'a range from $start',
              );
            }
            final page = await layer.listPage('', limit: 9, withInfo: true);
            expect(page.entries.single.key, key);
            expect(page.entries.single.info?.size, seenByHead ? isNull : 200);

            await layer.write('kept', content.sublist(0, 9));
            await expectLater(layer.copy(key, 'kept'), corrupt);
            final mover = layer.capabilities.mover!;
            await expectLater(mover.move(key, 'kept'), corrupt);
            await expectLater(mover.move(key, 'free'), corrupt);
            expect(await layer.read('kept'), content.sublist(0, 9));
            expect(await inner.exists('free'), isFalse);
            expect((await inner.head(key))!.size, 32 + 68 * chunks);
          });
        }
      }
    });
  }

  test('a decrypted copy that 1.0.0 was killed over, before its metadata file, '
      'is removed when the bucket opens, and the object stays', () async {
    final at = await folder();
    for (final file in Directory(
      'test/fixtures/cut_1_0_0/decryptedTemp',
    ).listSync().cast<File>()) {
      file.copySync('${at.path}/${file.uri.pathSegments.last}');
    }
    final inner = _storeAt(at);
    bool isCopy(String key) => key.contains('.__decrypted.');
    expect(
      [
        await for (final entry in inner.walk(''))
          if (isCopy(entry.key)) entry.key,
      ],
      hasLength(1),
      reason: 'premise',
    );
    final layer = encryptedOver(inner, encryption: _encryption);
    expect([await for (final entry in layer.walk('')) entry.key], ['secret']);
    expect(await layer.read('secret'), _bytes('the secret text'));
    expect([
      for (final file in at.listSync(recursive: true))
        if (isCopy(file.path)) file.path,
    ], isEmpty);
  });

  test('an object of 1.0.0 cut to exactly the length of its plaintext is '
      'corrupt for every read and move, where its header names that length: it '
      'is no plain object', () async {
    // 200 of 248 bytes. 1.0.0 stored a plain object of the size its record names
    // when it moved an encrypted one to a place that does not encrypt.
    for (final MapEntry(key: place, value: laid) in stores.entries) {
      final layer = encryptedOver(
        await laid('buffered', 200),
        encryption: _encryption,
      );
      final corrupt = throwsA(isA<CorruptedObjectError>());
      Future<void> refused(Future<Object?> Function() call, String what) =>
          expectLater(call(), corrupt, reason: '$what, $place');
      await refused(() => layer.read('buffered'), 'read');
      await refused(() => layer.readStream('buffered').toList(), 'readStream');
      await refused(
        () => layer.readRange('buffered', start: 0, length: 4),
        'readRange',
      );
      await refused(() => layer.copy('buffered', 'kept'), 'copy');
      await refused(
        () => layer.capabilities.mover!.move('buffered', 'kept'),
        'move',
      );
      await refused(
        () => layer.replaceMetadata('buffered', metadata: {'m': '1'}),
        'replaceMetadata',
      );
    }
  });

  for (final key in objects) {
    test('materialize of $key of 1.0.0 that lost its last chunks throws and '
        'leaves no file', () async {
      final inner = await stores['the filesystem']!(key, 32 + 136);
      final plain = await folder();
      final layer = encryptedOver(
        inner,
        encryption: _encryption,
        plaintextStore: _storeAt(plain),
      );
      for (final private in [false, true]) {
        await expectLater(
          layer.capabilities.materializer!.materialize(
            key,
            privateCopy: private,
          ),
          throwsA(isA<CorruptedObjectError>()),
        );
      }
      expect([
        for (final file in plain.listSync(recursive: true).whereType<File>())
          if (file.uri.path.contains('/handles/')) file.path,
      ], isEmpty);
    });
  }
}

/// A store on [folder], closed before the folder is deleted: Windows deletes no
/// folder with an open file in it, and a store keeps its owner file open.
FileSystemBackend _storeAt(Directory folder) {
  final store = FileSystemBackend(folder.path);
  addTearDown(store.dispose);
  return store;
}

/// Gives the name `kept` and the name `free` a key of their own.
final class _KeyPerName implements EncryptionKeyResolver {
  const _KeyPerName();

  @override
  Future<Object?> resolveKey(String storageKey) async =>
      storageKey == 'kept' || storageKey == 'free' ? 'other key' : 'key';

  @override
  void clearCache() {}
}

void registerCut100Tests() {
  group('what a cut of 1.0.0 leaves', () {
    for (final MapEntry(key: state, value: what) in _states.entries) {
      // The one state whose bytes are plain, under a file that says encrypted.
      final encrypted = state != 'rev';
      final content = _bytes(encrypted ? 'the secret text' : 'plain now');

      group('$what:', () {
        late String base;

        setUp(() async {
          final folder = await makeTempDir('cellar_cut_');
          addTearDown(() => folder.delete(recursive: true));
          base = folder.path;
          final bucket = Directory('$base/p/app/main')
            ..createSync(recursive: true);
          for (final entry in Directory(
            'test/fixtures/cut_1_0_0/$state',
          ).listSync()) {
            (entry as File).copySync(
              '${bucket.path}/${entry.uri.pathSegments.last}',
            );
          }
        });

        Future<Cellar> opened({
          EncryptionMode mode = EncryptionMode.byDefault,
        }) async {
          final cellar = Cellar(
            name: 'app',
            roots: StorageRoots(persistent: '$base/p', purgeable: '$base/c'),
            buckets: {
              'main': BucketConfig(encryptionMode: mode),
              'other': BucketConfig(encryptionMode: mode),
            },
            defaultBucket: 'main',
            encryption: testEncryption(
              encryptorFormat: testEncryptorFormat(
                encryptor: const TestObjectEncryptorV2(),
                key: 'key',
              ),
            ),
          );
          await cellar.open();
          addTearDown(cellar.dispose);
          return cellar;
        }

        Future<void> expectWhole(
          Cellar cellar,
          String key, {
          String? bucket,
        }) async {
          expect(await cellar.read(key, bucket: bucket), content);
          final info = (await cellar.head(key, bucket: bucket))!;
          expect(info.size, content.length);
        }

        test('each read gives what 1.0.0 read', () async {
          final cellar = await opened();
          expect(await cellar.read('secret'), content);
          final streamed = BytesBuilder();
          await cellar.readStream('secret').forEach(streamed.add);
          expect(streamed.takeBytes(), content);
          expect(
            await cellar.readRange('secret', start: 2, length: 4),
            content.sublist(2, 6),
          );
          final handle = await cellar.materialize('secret') as MaterializedFile;
          expect(File(handle.path).readAsBytesSync(), content);
          await handle.dispose();
        });

        test('head and the listing say what it is', () async {
          final cellar = await opened();
          for (final info in [
            (await cellar.head('secret'))!,
            (await cellar.list('')).single,
          ]) {
            expect(info.encrypted, encrypted);
            expect(info.size, content.length);
          }
        });

        test('a copy and a move in the bucket keep it readable', () async {
          final cellar = await opened();
          await cellar.copy('secret', 'copied');
          await cellar.move('secret', 'moved');
          for (final key in ['copied', 'moved']) {
            await expectWhole(cellar, key);
            expect((await cellar.head(key))!.encrypted, encrypted, reason: key);
          }
          expect(await cellar.exists('secret'), isFalse);
        });

        for (final mode in [
          EncryptionMode.byDefault,
          EncryptionMode.onRequest,
        ]) {
          test('a move to a bucket with encryption keeps it readable, and an '
              'encrypted one encrypted '
              '(${mode.name})', () async {
            final cellar = await opened(mode: mode);
            await cellar.move('secret', 'secret', toBucket: 'other');

            await expectWhole(cellar, 'secret', bucket: 'other');
            expect(await cellar.exists('secret'), isFalse);
            if (encrypted) {
              final info = await cellar.head('secret', bucket: 'other');
              expect(info!.encrypted, isTrue);
              final stored = File('$base/p/app/other/secret').readAsBytesSync();
              expect(stored, isNot(content));
            }
          });
        }
      });
    }
  });
}
