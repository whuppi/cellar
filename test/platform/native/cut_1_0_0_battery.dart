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

import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../../tool/compat/api_2/encryptor.dart';
import '../../harness/fake_encryptor.dart';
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

        Future<Cellar> opened({bool encryptByDefault = true}) async {
          final cellar = Cellar(
            name: 'app',
            roots: StorageRoots(persistent: '$base/p', purgeable: '$base/c'),
            buckets: const {'main': BucketConfig(), 'other': BucketConfig()},
            defaultBucket: 'main',
            encryption: CellarEncryption(
              encryptor: const TestObjectEncryptorV2(),
              keyResolver: const FixedKeyResolver('key'),
              encryptByDefault: encryptByDefault,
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

        for (final byDefault in [true, false]) {
          test('a move to a bucket with encryption keeps it readable '
              '(encryptByDefault: $byDefault)', () async {
            final cellar = await opened(encryptByDefault: byDefault);
            await cellar.move('secret', 'secret', toBucket: 'other');

            await expectWhole(cellar, 'secret', bucket: 'other');
            expect(await cellar.exists('secret'), isFalse);
            // With encryptByDefault off the copy between buckets decides whether
            // it is stored encrypted, and has its own tests.
            if (encrypted && byDefault) {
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
