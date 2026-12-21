/// A newer encryption state is refused by every operation through the
/// encryption layer, before anything changes: no changing call reaches the
/// disk, and every file of the inner store and of the plaintext store is as it
/// was.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/core/key_validation.dart' as keys;
import 'package:cellar/src/format/specs.dart' show formatSpecs;
import 'package:test/test.dart';

import '../../harness/fake_encryptor.dart';
import '../../harness/volatile_file_system.dart';

const _inner = '/data';
const _plain = '/plain';

Uint8List _text(String s) => Uint8List.fromList(s.codeUnits);

/// The newest major this build holds for the encryption layer, plus one: read
/// from the spec table, never a literal.
int _newerMajor() {
  final majors = formatSpecs['encryption']!.map((spec) => spec.major);
  return majors.reduce((a, b) => a > b ? a : b) + 1;
}

EncryptedBackend _layer(FileSystemBackend inner, FileSystemBackend plain) =>
    EncryptedBackend(
      inner: inner,
      encryptor: FakeEncryptor(),
      keyResolver: const FixedKeyResolver('key'),
      plaintextMaterializer: plain,
    );

/// A disk holding one encrypted object, its state mark rewritten to a newer
/// major. The mark is the one the layer wrote, with only `v` changed.
Future<VolatileFileSystem> _newerStore() async {
  final disk = VolatileFileSystem();
  final inner = fileSystemBackendWithSeams(_inner, os: disk);
  final plain = fileSystemBackendWithSeams(_plain, os: disk);
  final writer = _layer(inner, plain);
  await writer.write('a', _text('one'));
  await writer.dispose();
  final mark = jsonDecode(
    utf8.decode(await inner.read(keys.encryptedStateKey)),
  ) as Map<String, Object?>;
  mark['v'] = _newerMajor();
  await inner.write(
    keys.encryptedStateKey,
    _text(jsonEncode(mark)),
    const WriteOptions(encrypt: false),
  );
  await inner.dispose();
  await plain.dispose();
  return disk;
}

/// Every file and folder under the inner and the plaintext store, with the
/// bytes of each file.
Future<Map<String, String>> _snapshot(VolatileFileSystem disk) async {
  final entries = <String, String>{};
  for (final root in [_inner, _plain]) {
    if (!await disk.folderExists(root)) continue;
    await for (final entry in disk.listFolder(root, recursive: true)) {
      entries[entry.path] = entry.isFile
          ? base64Encode(await disk.readFile(entry.path))
          : '<folder>';
    }
  }
  return entries;
}

/// Each operation the layer offers, by name.
final Map<String, Future<void> Function(EncryptedBackend)> _operations = {
  'write': (l) => l.write('b', _text('two')),
  'writeStream': (l) => l.writeStream('c', Stream.value(_text('three'))),
  'delete': (l) => l.delete('a'),
  'copy': (l) => l.copy('a', 'd'),
  'move': (l) => l.capabilities.mover!.move('a', 'e'),
  'replaceMetadata': (l) => l.replaceMetadata('a', metadata: {'k': 'v'}),
  'clear': (l) => l.capabilities.clearer!.clear(),
};

void registerEncryptionRefusalTests() {
  group('a newer encryption state is refused with zero writes', () {
    for (final entry in _operations.entries) {
      test(
        '${entry.key} throws IncompatibleStoreError, makes no changing call, '
        'and leaves every file as it was',
        () async {
          final disk = await _newerStore();
          final before = await _snapshot(disk);
          final mutationsBefore = disk.mutations;
          final inner = fileSystemBackendWithSeams(_inner, os: disk);
          final plain = fileSystemBackendWithSeams(_plain, os: disk);
          final layer = _layer(inner, plain);
          await expectLater(
            entry.value(layer),
            throwsA(isA<IncompatibleStoreError>()),
          );
          expect(
            disk.mutations - mutationsBefore,
            0,
            reason: '${entry.key} made a changing call before the refusal',
          );
          expect(await _snapshot(disk), before);
          await layer.dispose();
        },
      );
    }
  });
}
