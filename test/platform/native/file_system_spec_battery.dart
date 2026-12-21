/// Native: today's file-system writes, read back from a real bucket folder,
/// validate against the file-system spec and the encrypted layer's spec. Invoked
/// only by the native suite.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/format/spec_types.dart';
import 'package:cellar/src/format/specs.dart' show formatSpecs;
import 'package:cellar/src/format/specs/encryption/format_2_0.dart';
import 'package:cellar/src/format/specs/file_system/format_2_0.dart';
import 'package:test/test.dart';

import '../../format/store_validator.dart';
import '../../harness/fake_encryptor.dart';

/// The fields of [layout] that hold a constant, as their bytes must read.
List<String> _layoutProblems(
  String name,
  BinaryLayout layout,
  List<int> bytes,
) {
  final problems = <String>[];
  if (layout.length != null && bytes.length != layout.length) {
    problems.add(
      '$name is ${bytes.length} bytes, the layout says ${layout.length}',
    );
  }
  for (final field in layout.fields) {
    final constant = field.constant;
    if (constant == null) continue;
    var value = 0;
    final slice = bytes.sublist(field.offset, field.offset + field.width);
    final ordered = field.order == ByteOrder.little ? slice.reversed : slice;
    for (final byte in ordered) {
      value = (value << 8) | byte;
    }
    if (value != constant) {
      problems.add(
        '$name field ${field.name} is $value, the layout says $constant',
      );
    }
  }
  return problems;
}

/// Every problem of the bucket at [root] against [spec]: its names, and each
/// record and layout a name holds.
Future<List<String>> _folderProblems(Directory root, StoreSpec spec) async {
  final files = <String, File>{};
  await for (final entity in root.list(recursive: true)) {
    if (entity is! File) continue;
    final name = entity.path
        .substring(root.path.length + 1)
        .replaceAll(r'\', '/');
    files[name] = entity;
  }
  final verdict = validateNames(
    spec,
    files.keys.toList(),
    reservedPrefixes: const ['.cellar/'],
  );
  final problems = [
    ...verdict.problems,
    for (final name in verdict.foreign) '$name is foreign to the spec',
  ];
  for (final entry in verdict.matched.entries) {
    final rule = entry.value;
    final bytes = await files[entry.key]!.readAsBytes();
    final record = rule.record;
    if (record != null) {
      final Object? value;
      try {
        value = jsonDecode(utf8.decode(bytes));
      } on FormatException catch (error) {
        problems.add('${entry.key} is not JSON: $error');
        continue;
      }
      problems.addAll(
        validateStoredRecord(
          specs: formatSpecs['file_system']!,
          spec: spec,
          rule: rule,
          value: value,
        ).map((p) => '${entry.key}: $p'),
      );
    }
    final layout = rule.layout;
    if (layout != null) {
      problems.addAll(_layoutProblems(entry.key, layout, bytes));
    }
  }
  return problems;
}

/// Writes every operation the file-system backend offers to a bucket at [root]
/// and returns the backend, still open, with its materialized handle held.
Future<void> _scenario(Directory root, {required bool checksum}) async {
  final backend = FileSystemBackend(root.path, checksum: checksum);
  final bytes = Uint8List.fromList(List.filled(300, 7));
  const type = WriteOptions(contentType: 'text/plain', metadata: {'m': '1'});
  try {
    await backend.write('a', bytes, type);
    await backend.writeStream('s', Stream.value(bytes));
    await backend.write('dir/k', bytes);
    await backend.copy('a', 'c');
    await backend.move('c', 'moved');
    await backend.write('onto', bytes);
    await backend.move('moved', 'onto');
    await backend.replaceMetadata('a', metadata: {'m': '2'});
    await backend.stamp(
      'a',
      agedFrom: DateTime.utc(2024),
      ifMatch: (await backend.head('a'))!.etag!,
    );
    await backend.delete('s');
    await backend.capabilities.volumes!.create('db/gone');
    await backend.capabilities.volumes!.delete('db/gone');
    await backend.capabilities.volumes!.create('db/kept');
    final handle = await backend.materialize('a');
    final held = await _folderProblems(root, fileSystemFormat2_0);
    expect(
      held,
      isEmpty,
      reason: 'with a materialized handle held open:\n${held.join('\n')}',
    );
    await handle.dispose();
  } finally {
    await backend.dispose();
  }
}

void registerFileSystemSpecTests() {
  group('a stored record without its mark is held to the earlier spec', () {
    final specs = formatSpecs['file_system']!;
    final sidecar = validateNames(fileSystemFormat2_0, [
      'k.meta.json',
    ], reservedPrefixes: const []).matched['k.meta.json']!;

    test('an unmarked sidecar of the 1.0.0 shape passes', () {
      final problems = validateStoredRecord(
        specs: specs,
        spec: fileSystemFormat2_0,
        rule: sidecar,
        value: {'contentType': 'text/plain', 'metadata': <String, Object?>{}},
      );
      expect(problems, isEmpty, reason: problems.join('\n'));
    });

    test('an unmarked sidecar with a third field fails', () {
      final problems = validateStoredRecord(
        specs: specs,
        spec: fileSystemFormat2_0,
        rule: sidecar,
        value: {
          'contentType': 'text/plain',
          'metadata': <String, Object?>{},
          'third': 1,
        },
      );
      expect(problems, isNotEmpty);
    });
  });

  group('file system format 2.0: today\'s writes validate', () {
    for (final checksum in [false, true]) {
      test(
        'a bucket written by every operation validates, checksum: $checksum',
        () async {
          final root = await Directory.systemTemp.createTemp('cellar_spec_fs_');
          addTearDown(() => root.delete(recursive: true));
          await _scenario(root, checksum: checksum);
          final problems = await _folderProblems(root, fileSystemFormat2_0);
          expect(problems, isEmpty, reason: problems.join('\n'));
        },
      );
    }

    test('the encryption state mark validates against the encrypted spec', () async {
      final root = await Directory.systemTemp.createTemp('cellar_spec_enc_');
      addTearDown(() => root.delete(recursive: true));
      final inner = FileSystemBackend(root.path);
      final layer = EncryptedBackend(
        inner: inner,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('key'),
      );
      await layer.write('k', Uint8List.fromList([1, 2, 3]));
      await layer.dispose();
      await inner.dispose();

      // The layer's own mark: the objects beside it belong to the inner store's
      // spec, so only the mark's name goes to this spec.
      const markName = '.cellar-state-encrypted';
      final mark = File('${root.path}/$markName');
      final verdict = validateNames(encryptionFormat2_0, [
        markName,
      ], reservedPrefixes: const []);
      expect(verdict.problems, isEmpty, reason: verdict.problems.join('\n'));
      expect(verdict.foreign, isEmpty, reason: 'foreign: ${verdict.foreign}');
      final record = verdict.matched[markName]!.record!;
      final problems = validateRecord(
        record,
        jsonDecode(utf8.decode(await mark.readAsBytes())),
      );
      expect(problems, isEmpty, reason: problems.join('\n'));
    });
  });
}
