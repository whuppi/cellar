/// A handle's file is named as its key's last segment, letter case included. A
/// segment that the store's name rule changes for another reason keeps the
/// stored name: the raw key `nul` would open a Windows device.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/handle_path.dart';
import '../../harness/test_encryption.dart';
import '../../harness/file_of.dart';
import '../../harness/volatile_file_system.dart';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// Every form of handle of [key] on [backend], by a name for the failure.
Future<Map<String, MaterializedObject>> _handles(
  FileSystemBackend backend,
  String key,
) async => {
  'shared': await backend.capabilities.materializer!.materialize(key),
  'a private copy': await backend.capabilities.materializer!.materialize(
    key,
    privateCopy: true,
  ),
  'of a stream': await backend.capabilities.materializer!.materializeStream(
    Stream.value(_bytes('streamed')),
    key: key,
  ),
};

void registerFileSystemMaterializeNameTests() {
  group('the name of a materialized handle', () {
    for (final key in ['a/IMG_1.JPG', 'plain.txt', 'A/b-C_d.E.F']) {
      test('$key: the last segment as written, and the bytes', () async {
        final disk = VolatileFileSystem();
        final backend = fileSystemBackendWithSeams('/store', os: disk);
        addTearDown(backend.dispose);
        await backend.write(key, _bytes('x'));
        for (final MapEntry(key: form, value: handle) in (await _handles(
          backend,
          key,
        )).entries) {
          expect(handle.path.split('/').last, key.split('/').last);
          expect(handle.uri.pathSegments.last, key.split('/').last);
          expect(
            utf8.decode(await disk.readFile(handle.path)),
            form == 'of a stream' ? 'streamed' : 'x',
          );
          await handle.dispose();
          expect(await disk.fileExists(handle.path), isFalse, reason: form);
        }
      });
    }

    test('handles of A.txt and a.txt live together on a disk that folds case, '
        'each with its own bytes', () async {
      final disk = VolatileFileSystem(foldsCase: true);
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      addTearDown(backend.dispose);
      await backend.write('A.txt', _bytes('upper'));
      await backend.write('a.txt', _bytes('lower'));
      final upper = await backend.capabilities.materializer!.materialize(
        'A.txt',
      );
      final lower = await backend.capabilities.materializer!.materialize(
        'a.txt',
      );
      expect(upper.path, endsWith('/A.txt'));
      expect(lower.path, endsWith('/a.txt'));
      expect(await disk.readFile(upper.path), _bytes('upper'));
      expect(await disk.readFile(lower.path), _bytes('lower'));
      await upper.dispose();
      expect(await disk.readFile(lower.path), _bytes('lower'));
      await lower.dispose();
    });

    for (final (key, stored) in [
      ('nul', '!!nul'),
      ('x/CON.txt', '!c!o!n.txt'),
      ('x/Report.', '!report.!'),
    ]) {
      test('on Windows, $key keeps the stored name', () async {
        final disk = VolatileFileSystem(windowsStyle: true);
        final backend = fileSystemBackendWithSeams(r'C:\store', os: disk);
        addTearDown(backend.dispose);
        await backend.write(key, _bytes('x'));
        for (final MapEntry(key: form, value: handle) in (await _handles(
          backend,
          key,
        )).entries) {
          expect(handle.path.split(r'\').last, stored, reason: form);
          expect(await disk.readFile(handle.path), isNotEmpty, reason: form);
          await handle.dispose();
        }
      });
    }

    test('a segment too long for one name keeps the last piece of the stored '
        'one, and 245 capitals are written whole', () async {
      final disk = VolatileFileSystem();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      addTearDown(backend.dispose);
      final long = 'a' * 300;
      final whole = 'A' * 245;
      for (final key in [long, whole]) {
        await backend.write(key, _bytes('x'));
      }
      final piece = await backend.capabilities.materializer!.materialize(long);
      expect(piece.path.split('/').last, startsWith('!-'));
      final named = await backend.capabilities.materializer!.materialize(whole);
      expect(named.path.split('/').last, whole);
      await piece.dispose();
      await named.dispose();
    });

    test('the handle of an encrypted object, shared and private', () async {
      final disk = VolatileFileSystem();
      final inner = fileSystemBackendWithSeams('/data', os: disk);
      final plain = fileSystemBackendWithSeams('/plain', os: disk);
      addTearDown(inner.dispose);
      addTearDown(plain.dispose);
      final layer = encryptedOver(inner, plaintextStore: plain);
      await layer.write('a/IMG_1.JPG', _bytes('x'));
      for (final privateCopy in [false, true]) {
        final handle = fileOf(
          await layer.capabilities.materializer!.materialize(
            'a/IMG_1.JPG',
            privateCopy: privateCopy,
          ),
        );
        expect(handle.path, startsWith('/plain/'));
        expect(handle.path, endsWith('/IMG_1.JPG'));
        expect(await disk.readFile(handle.path), _bytes('x'));
        await handle.dispose();
      }
    });
  });
}
