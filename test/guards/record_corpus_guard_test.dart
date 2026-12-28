// vm-only: reads the record corpus with dart:io.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:cellar/src/backends/file_system/format/sidecar.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_record.dart';
import 'package:cellar/src/decorators/encrypted/encrypted_geometry.dart';
import 'package:cellar/src/decorators/encrypted/store/encrypted_names.dart'
    show namedOriginalSize;
import 'package:cellar/src/rules/reserved_metadata.dart' show metaOriginalSize;
import 'package:test/test.dart';

import 'encryption_geometry_record.dart';
import 'release_tag.dart';

const _root = 'test/fixtures/records';

final List<String> _files = [
  for (final entity in Directory(_root).listSync(recursive: true))
    if (entity is File && entity.path.endsWith('.json'))
      entity.path.replaceAll(r'\', '/'),
]..sort();

Map<String, Object?> _load(String path) =>
    (jsonDecode(File(path).readAsStringSync()) as Map).cast<String, Object?>();

String? _crcText(int? crc) => crc?.toRadixString(16).padLeft(8, '0');

Map<String, Object?> _entryJson(SidecarEntry entry) => {
  'contentType': entry.contentType,
  'metadata': entry.metadata,
  'body': entry.body == null
      ? null
      : {
          'size': entry.body!.size,
          'modified': entry.body!.modified,
          'crc32': _crcText(entry.body!.crc32),
          'extra': entry.body!.carried.fields,
        },
  'rev': entry.rev,
  'agedFrom': entry.agedFrom?.microsecondsSinceEpoch,
  'extra': entry.carried.fields,
};

Map<String, Object?> _sidecarJson(Sidecar sidecar) => {
  'current': _entryJson(sidecar.current),
  'previous': sidecar.previous == null ? null : _entryJson(sidecar.previous!),
};

Map<String, Object?> _recordJson(IndexedDbObjectRecord record) => {
  'key': record.key,
  'size': record.size,
  'etag': record.etag,
  'contentType': record.contentType,
  'metadata': record.metadata,
  'writtenAt': record.writtenAt.toUtc().millisecondsSinceEpoch,
  'agedFrom': record.agedFrom?.toUtc().microsecondsSinceEpoch,
  'generation': record.generation,
  'lease': record.lease,
  'partCount': record.partCount,
  'crc32': record.crc32,
  'extra': record.carried.fields,
};

/// Parses the record at [path] through its form's codec.
Map<String, Object?> _parse(String form, String path) {
  switch (form) {
    case 'sidecar':
      final record = _load(path)['record']! as Map;
      final sidecar = Sidecar.parse(utf8.encode(jsonEncode(record)));
      expect(sidecar, isNotNull, reason: '$path: sidecar codec refused');
      return _sidecarJson(sidecar!);
    case 'indexed_db_objects_row':
      final wrapper = _load(path);
      final record = parseIndexedDbObjectRecord(
        wrapper['key']! as String,
        wrapper['record'],
      );
      return _recordJson(record);
    case 'encryption_geometry':
      final record = parseEncryptedGeometryRecord(
        (_load(path)['record']! as Map).cast<String, Object?>(),
      );
      // A corpus record is one a store born before 2.0.0 wrote, so its size is
      // named by the bare name, as the layer reads it.
      final size = namedOriginalSize(record.metadata, 1);
      final named = namedEncryptedGeometrySize(
        metadata: {if (size != null) metaOriginalSize: size},
        storedSize: record.storedSize,
        headerSize: record.headerSize,
        macSize: record.macSize,
      );
      final resolved = resolveEncryptedGeometry(
        headerOriginalSize: record.headerOriginalSize,
        headerChunkSize: record.headerChunkSize,
        headerChunkCount: record.headerChunkCount,
        headerSize: record.headerSize,
        storedSize: record.storedSize,
        macSize: record.macSize,
      );
      return {
        'namedSize': named.originalSize,
        'resolved': resolved == null
            ? null
            : {
                'originalSize': resolved.originalSize,
                'chunkCount': resolved.chunkCount,
                'source': resolved.source,
              },
      };
    default:
      fail('$path: unknown record form "$form"');
  }
}

/// Parses [record] with an unknown top-level field, rewrites it, and answers
/// whether the field survived.
bool _unknownSurvives(String form, Map<String, Object?> record) {
  final withUnknown = <String, Object?>{
    ...record,
    'futureField': <String, Object?>{'kept': true},
  };
  switch (form) {
    case 'sidecar':
      final parsed = Sidecar.parse(utf8.encode(jsonEncode(withUnknown)))!;
      final rewritten = jsonDecode(
        utf8.decode(
          Sidecar(current: parsed.current, previous: parsed.previous).encode(),
        ),
      );
      return const DeepCollectionEquality().equals(
        (rewritten as Map)['futureField'],
        {'kept': true},
      );
    case 'indexed_db_objects_row':
      final parsed = parseIndexedDbObjectRecord('k', withUnknown);
      final rewritten = rewriteIndexedDbObjectRecord(parsed);
      return const DeepCollectionEquality().equals(rewritten['futureField'], {
        'kept': true,
      });
    case 'encryption_geometry':
      final parsed = parseEncryptedGeometryRecord(withUnknown);
      final rewritten = encodeEncryptedGeometryRecord(parsed);
      return const DeepCollectionEquality().equals(rewritten['futureField'], {
        'kept': true,
      });
    default:
      fail('unknown record form "$form"');
  }
}

final class DeepCollectionEquality {
  const DeepCollectionEquality();

  bool equals(Object? a, Object? b) {
    if (a is Map<Object?, Object?> && b is Map<Object?, Object?>) {
      if (a.length != b.length) return false;
      for (final key in a.keys) {
        if (!b.containsKey(key) || !equals(a[key], b[key])) return false;
      }
      return true;
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!equals(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b;
  }
}

void main() {
  test('the record corpus names every form and a source for every record', () {
    expect(_files, isNotEmpty);
    final forms = <String>{};
    for (final path in _files) {
      final wrapper = _load(path);
      expect(wrapper['form'], isA<String>(), reason: path);
      expect(wrapper['shape'], isA<String>(), reason: path);
      expect(
        wrapper['source'],
        isA<String>().having((s) => s.trim(), 'source', isNotEmpty),
        reason: path,
      );
      expect(wrapper['record'], isA<Map<Object?, Object?>>(), reason: path);
      expect(wrapper['expect'], isA<Map<Object?, Object?>>(), reason: path);
      forms.add(wrapper['form']! as String);
    }
    expect(
      forms,
      equals({'sidecar', 'indexed_db_objects_row', 'encryption_geometry'}),
      reason: 'every record form the codecs hold has its corpus folder',
    );
  });

  test(
    'the record corpus only grows from the last release that shipped it',
    () {
      String? tag;
      var baselineFiles = const <String>[];
      for (final candidate in releaseTags()) {
        final files = filesUnderTag(
          candidate,
          _root,
        ).where((path) => path.endsWith('.json')).toList();
        if (files.isNotEmpty) {
          tag = candidate;
          baselineFiles = files;
          break;
        }
      }
      if (tag == null) return; // No release has shipped the corpus yet.
      expect(baselineFiles, isNotEmpty);
      final problems = <String>[];
      for (final path in baselineFiles) {
        final file = File(path);
        if (!file.existsSync()) {
          problems.add('removed: $path');
          continue;
        }
        final old = fileAtTag(tag, path);
        if (old == null) {
          problems.add('cannot read $path at $tag');
          continue;
        }
        if (file.readAsStringSync() != old) {
          problems.add('changed: $path');
        }
      }
      expect(problems, isEmpty, reason: problems.join('\n'));
    },
  );

  test('every corpus record parses to the value it must parse to', () {
    for (final path in _files) {
      final wrapper = _load(path);
      final form = wrapper['form']! as String;
      final actual = _parse(form, path);
      expect(
        actual,
        equals(wrapper['expect']),
        reason: '$path (${wrapper['shape']})',
      );
    }
  });

  test('every corpus record keeps an unknown field on a rewrite (F3)', () {
    for (final path in _files) {
      final wrapper = _load(path);
      final form = wrapper['form']! as String;
      final record = (wrapper['record']! as Map).cast<String, Object?>();
      expect(
        _unknownSurvives(form, record),
        isTrue,
        reason: '$path (${wrapper['shape']})',
      );
    }
  });
}
