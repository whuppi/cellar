/// The real 1.0.0 bytes in the tree validate against format 1: every name of the
/// fixture stores matches exactly one rule, and every record and manifest's
/// layer metadata passes its spec. Read from disk and from the IndexedDB fixture.
///
/// Two stores are not validated as written by a public 1.0.0 call: see
/// [_notWrittenByPublicCall].
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/format/record_check.dart' show recordProblems;
import 'package:cellar/src/format/specs/chunked/format_1_0.dart';
import 'package:cellar/src/format/specs/encryption/format_1_0.dart';
import 'package:cellar/src/format/specs/file_system/format_1_0.dart';
import 'package:cellar/src/format/specs/indexed_db/format_1_0.dart';
import 'package:test/test.dart';

import '../../../tool/compat/core/pack.dart' show packPathOf;
import '../../format/store_validator.dart' show validateNames;
import '../../harness/committed_chunked_store.dart';
import '../../harness/temp_dir.dart';
import '../web/old_stores.dart';

/// The manifest's layer names, and the encryption layer's two names, which a
/// manifest's metadata holds beside the caller's own names.
const _layerNames = ['generation', 'chunkCount', 'totalSize'];
const _encryptionNames = ['encrypted', 'originalSize'];

/// A store that no public 1.0.0 call wrote: `bareStore` holds one raw record per
/// object, with no manifest and no chunk, and its `multi` record is 65,636 bytes,
/// above the 64 KiB chunk size. The inventory (D2) finds no public path that wrote
/// it, so its raw names are not held to the format 1 names. Its record is still
/// checked.
const _notWrittenByPublicCall = 'bareStore';

/// The store of the committed dump [seed], read from disk on the VM.
StoreFixture _dumped(String seed) {
  final store = StoreFixture(seed);
  fillStoreFromDump(
    store,
    utf8.decode(
      gzip.decode(
        File('test/fixtures/compat/v1.0.0/$seed.idb.json.gz').readAsBytesSync(),
      ),
    ),
  );
  return store;
}

/// The metadata of [metadata] under [names], as a record's map.
Map<String, Object?> _named(
  Map<String, Object?> metadata,
  List<String> names,
) => {
  for (final name in names)
    if (metadata[name] != null) name: metadata[name],
};

/// The problems of one file-system store at 1.0.0, under the file system's
/// sidecar spec and the chunked layer's names.
({List<String> problems, int names}) _fileSystemStore(String path) {
  final root = Directory(path);
  final files = [
    for (final entity in root.listSync(recursive: true))
      if (entity is File) packPathOf(entity.path, folder: root.path),
  ]..sort();
  final problems = <String>[];
  final objectNames = <String>[];
  for (final name in files) {
    if (name.endsWith('.meta.json')) {
      final json = (jsonDecode(
        File('${root.path}/$name').readAsStringSync(),
      ) as Map).cast<String, Object?>();
      problems.addAll(
        recordProblems(fileSystemSidecar1_0, json).map((p) => '$name: $p'),
      );
      final verdict = validateNames(fileSystemFormat1_0, [
        name,
      ], reservedPrefixes: const []);
      problems.addAll(verdict.problems);
      if (verdict.foreign.isNotEmpty) {
        problems.add('$name matches no file-system rule');
      }
      final object = name.substring(0, name.length - '.meta.json'.length);
      if (object.endsWith('__manifest')) {
        final metadata = (json['metadata'] as Map).cast<String, Object?>();
        problems.addAll(
          recordProblems(
            chunkedManifestMetadata1_0,
            _named(metadata, _layerNames),
          ).map((p) => '$name: $p'),
        );
        problems.addAll(
          recordProblems(
            encryptedObjectMetadata1_0,
            _named(metadata, _encryptionNames),
          ).map((p) => '$name: $p'),
        );
      }
    } else {
      objectNames.add(name);
    }
  }
  final verdict = validateNames(
    chunkedFormat1_0,
    objectNames,
    reservedPrefixes: const [],
  );
  problems.addAll(verdict.problems);
  if (verdict.foreign.isNotEmpty) {
    problems.add('names matching no chunked rule: ${verdict.foreign}');
  }
  return (problems: problems, names: files.length);
}

void registerFormat1FixtureTests() {
  group('the 1.0.0 stores in the tree validate against format 1', () {
    for (final (stack, seed) in [('chunked', 1), ('chunkedEncrypted', 303)]) {
      test(
        '$stack seed $seed: every name and record matches format 1',
        () async {
          final result = _fileSystemStore(await committedBucket(stack, seed));
          expect(result.names, greaterThan(0));
          expect(result.problems, isEmpty, reason: result.problems.join('\n'));
        },
      );
    }

    test(
      'chunkedEncrypted empty object: its inline record validates',
      () async {
        // No committed seed holds an empty object; this record is one tag v1.0.0's
        // chunk layer under encryption wrote for a 0-byte body.
        final folder = await makeTempDir('cellar_format_empty_');
        addTearDown(() => folder.delete(recursive: true));
        File('${folder.path}/empty__g0__c0').writeAsBytesSync(
          base64Decode('RkFLRQAAAAAAAAAAQAAAAE1lbHN6gYiPlp2kq7K5wcgAAAkZ'),
        );
        File('${folder.path}/empty__manifest').writeAsBytesSync(Uint8List(0));
        File('${folder.path}/empty__manifest.meta.json').writeAsStringSync(
          jsonEncode({
            'contentType': null,
            'metadata': {
              'generation': '0',
              'chunkCount': '1',
              'totalSize': '36',
              'encrypted': 'true',
              'originalSize': '0',
            },
          }),
        );
        final result = _fileSystemStore(folder.path);
        expect(result.names, 3);
        expect(result.problems, isEmpty, reason: result.problems.join('\n'));
      },
    );

    test('the IndexedDB fixture: every row name matches format 1, and every '
        'row and manifest validates', () {
      final problems = <String>[];
      final stores = {
        'defaultStackStore': _dumped(defaultStackSeed),
        _notWrittenByPublicCall: _dumped(bareStoreSeed),
      };
      for (final entry in stores.entries) {
        final rows = entry.value.records;
        for (final row in rows) {
          final envelope = {
            'contentType': row.contentType,
            'metadata': row.metadata,
            'writtenAt': row.writtenAt,
          };
          problems.addAll(
            recordProblems(
              indexedDbFilesRow1_0,
              envelope,
            ).map((p) => '${entry.key}/${row.key}: $p'),
          );
          if (row.key.endsWith('__manifest')) {
            problems.addAll(
              recordProblems(
                chunkedManifestMetadata1_0,
                _named(row.metadata, _layerNames),
              ).map((p) => '${entry.key}/${row.key}: $p'),
            );
          }
        }
      }
      expect(problems, isEmpty, reason: problems.join('\n'));
    });

    test('the IndexedDB fixture row names match format 1 for the public store, '
        'and bareStore is excluded as not written by a public call', () {
      final rows = _dumped(defaultStackSeed).records
          .map((r) => 'files/${r.key}');
      final verdict = validateNames(
        indexedDbFormat1_0,
        rows.toList(),
        reservedPrefixes: const [],
      );
      expect(verdict.problems, isEmpty);
      expect(verdict.foreign, isEmpty);
      // bareStore's names are raw keys, which format 1 does not list: the
      // reason it is excluded from the name check.
      final bare = _dumped(bareStoreSeed).records.map((r) => 'files/${r.key}');
      final bareVerdict = validateNames(
        indexedDbFormat1_0,
        bare.toList(),
        reservedPrefixes: const [],
      );
      expect(bareVerdict.foreign, isNotEmpty);
    });

    test(
      'red sample: a field the sidecar spec does not list is named',
      () async {
        final bucket = await committedBucket('chunked', 1);
        final json = (jsonDecode(
          File('$bucket/k3__manifest.meta.json').readAsStringSync(),
        ) as Map).cast<String, Object?>();
        final tampered = {...json, 'x': 1};
        expect(
          recordProblems(fileSystemSidecar1_0, tampered),
          contains('sidecar: field x is not in the spec'),
        );
      },
    );
  });
}
