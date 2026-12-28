/// The encryption layer's own metadata names and the file system's clock file
/// are checked against their specs, on real objects the layer writes: the three
/// names of a buffered and of a streamed encrypted object pass the encrypted
/// object metadata spec, and the clock file passes its byte layout.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    as native;
import 'package:cellar/src/format/binary_layout.dart';
import 'package:cellar/src/format/record_check.dart' show recordProblems;
import 'package:cellar/src/format/specs/encryption/format_2_0.dart'
    show encryptedObjectMetadata2_0;
import 'package:cellar/src/format/specs/file_system/format_2_0.dart'
    show fileSystemClockLayout2_0;
import 'package:cellar/src/rules/reserved_metadata.dart';
import 'package:test/test.dart';

import '../../harness/test_encryption.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';

/// The three names of [metadata], which the encrypted object metadata spec
/// describes; the caller's own names are left out.
Map<String, String> _ownNamesOf(Map<String, String> metadata) => {
  for (final name in [metaEncrypted, metaOriginalSize, metaEncryptionChunkSize])
    if (metadata[name] case final value?) name: value,
};

void registerEncryptedMetadataSpecTests() {
  group(
    'the encryption layer metadata and the clock file meet their specs',
    () {
      test('the three names of a buffered and of a streamed object of the '
          'encryptor format pass the spec, a change of the metadata keeps them, a move '
          'leaves none of them, '
          'and the clock file passes its layout', () async {
        final temp = await makeTempDir('cellar_spec_meta_');
        addTearDown(() => temp.delete(recursive: true));
        final inner = native.FileSystemBackend(temp.path);
        final encryptorFormat = testEncryptorFormat();
        final layer = encryptedOver(
          inner,
          encryption: testEncryption(encryptorFormat: encryptorFormat),
        );
        addTearDown(() async {
          await layer.dispose();
          await inner.dispose();
        });

        // As the build before the seal format stored them: the size by name,
        // or the chunk size where a stream had no size to name.
        final key = (await encryptorFormat.keyResolver.resolveKey('any'))!;
        final small = Uint8List.fromList([1, 2, 3]);
        await inner.write(
          'buffered',
          await encryptorFormat.encryptor.encryptBytes(small, key),
          const WriteOptions(
            metadata: {metaEncrypted: 'true', metaOriginalSize: '3'},
          ),
        );
        await inner.writeStream(
          'streamed',
          encryptorFormat.encryptor.encryptStream(
            Stream.value(Uint8List(300)),
            key,
          ),
          const WriteOptions(
            metadata: {metaEncrypted: 'true', metaEncryptionChunkSize: '64'},
          ),
        );

        for (final (name, content) in [
          ('buffered', small),
          ('streamed', Uint8List(300)),
        ]) {
          final own = _ownNamesOf((await inner.head(name))!.metadata);
          expect(own[metaEncrypted], 'true', reason: name);
          expect(
            recordProblems(encryptedObjectMetadata2_0, own),
            isEmpty,
            reason: name,
          );
          expect(await layer.read(name), content, reason: name);
          expect((await layer.head(name))!.size, content.length);

          // A change of the metadata leaves the object in the format it has.
          await layer.replaceMetadata(name);
          final changed = (await inner.head(name))!.metadata;
          expect(changed, own, reason: name);
          expect(await layer.read(name), content, reason: name);

          // A move seals it: none of the three is written.
          await layer.capabilities.mover!.move(name, 'moved');
          final after = (await inner.head('moved'))!.metadata;
          expect(after.keys, [metaSeal], reason: name);
          expect(await layer.read('moved'), content, reason: name);
        }

        final clock = File('${temp.path}/.cellar/clock').readAsBytesSync();
        expect(layoutProblems(fileSystemClockLayout2_0, clock), isEmpty);
        expect(
          decodeLayout(fileSystemClockLayout2_0, clock)['commits'],
          greaterThan(0),
        );
      }, timeout: t(60));
    },
  );
}
