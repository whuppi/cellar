/// VM: the part store's writes over a memory store, read back, validate against
/// the part store's spec: every record, every part name and the mark.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/format/specs/part_store/format_1_0.dart';
import 'package:test/test.dart';

import 'store_validator.dart';
import '../harness/bytes_by.dart';
import '../harness/forwarding_part_store.dart';

Uint8List _seq(int length, [int salt = 0]) =>
    bytesBy(length, (i) => (i * 3 + salt) % 251);

/// Every problem of [store] against the part store's spec: its names, each
/// record it holds, and each part a generation holds under `part-space/`.
Future<List<String>> _storeProblems(ForwardingPartStore store) async {
  final names = <String>[...store.recordKeys];
  for (final generation in store.partGenerations) {
    for (var index = 0; ; index++) {
      if (await store.readPart(generation, index) == null) break;
      names.add('part-space/$generation/$index');
    }
  }
  final verdict = validateNames(
    partStoreFormat1_0,
    names,
    reservedPrefixes: const ['.cellar/'],
  );
  final problems = [
    ...verdict.problems,
    for (final name in verdict.foreign) '$name is foreign to the spec',
  ];
  for (final entry in verdict.matched.entries) {
    final record = entry.value.record;
    if (record == null) continue;
    final bytes = (await store.readRecord(entry.key))!.value;
    final Object? value;
    try {
      value = jsonDecode(utf8.decode(bytes));
    } on FormatException catch (error) {
      problems.add('${entry.key} is not JSON: $error');
      continue;
    }
    problems.addAll(
      validateRecord(record, value).map((p) => '${entry.key}: $p'),
    );
  }
  return problems;
}

void registerPartStoreSpecTests() {
  test(
    'the part store\'s writes, copy, move, replaceMetadata and stamp validate',
    () async {
      final store = ForwardingPartStore.memory(maxValueBytes: 64 * 1024);
      final backend = PartStoreBackend(store: store, partSize: 64);
      addTearDown(backend.dispose);
      const type = WriteOptions(
        contentType: 'text/plain',
        metadata: {'m': '1'},
      );

      await backend.write('a', _seq(200), type);
      await backend.writeStream('s', Stream.value(_seq(100, 5)));
      await backend.write('dir/k', _seq(10, 9));
      await backend.copy('a', 'c');
      await backend.capabilities.mover!.move('c', 'moved');
      await backend.write('onto', _seq(20, 3));
      await backend.capabilities.mover!.move('moved', 'onto');
      await backend.replaceMetadata('a', metadata: {'m': '2'});
      await backend.capabilities.ageStamps!.stamp(
        'a',
        agedFrom: DateTime.utc(2024),
        ifMatch: (await backend.head('a'))!.etag!,
      );
      await backend.delete('s');

      final problems = await _storeProblems(store);
      expect(problems, isEmpty, reason: problems.join('\n'));
    },
  );
}
