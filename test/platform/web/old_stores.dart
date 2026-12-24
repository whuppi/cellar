/// The 1.0.0 IndexedDB stores the batteries lay down, read from the committed
/// dumps of tag v1.0.0 (`test/fixtures/compat/v1.0.0`). Each store's data is
/// filled once, before any test body runs: [loadOldStores] in the browser, or
/// [fillStoreFromDump] on the VM. A test never reads data while registering.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';

import '../../../tool/compat/core/idb_dump.dart';
import '../../harness/sha256.dart';

const String _dumpRoot = 'test/fixtures/compat/v1.0.0';

/// The dump that holds the default 1.0.0 stack: plain objects, chunked by the
/// chunk layer, with an empty object, a multi-chunk object and a nested key.
const String defaultStackSeed = 'webPlain/seed_1';

/// The dump that holds raw records with no chunk layer, as the raw store
/// beneath 1.0.0's IndexedDB backend keeps them. No public call of 1.0.0 or
/// 1.0.0-dev.0 writes that shape; it is read because the raw store could hold it.
const String bareStoreSeed = 'webRaw/seed_0';

const _layerNames = ['generation', 'chunkCount', 'totalSize'];

final _chunkKey = RegExp(r'__g\d+__c\d+$');

/// One object store's records and the objects they hold.
final class StoreFixture {
  StoreFixture(this.name);

  /// A store written inline by a test, with the shape the batteries read.
  factory StoreFixture.inline({
    required String name,
    required int version,
    required List<String> stores,
    required List<RecordFixture> records,
    required List<ObjectFixture> objects,
  }) => StoreFixture(name)
    ..version = version
    ..stores = stores
    ..records = records
    ..objects = objects;

  final String name;
  late int version;
  late List<String> stores;
  late List<RecordFixture> records;
  late List<ObjectFixture> objects;

  /// The object of [objects] with no bytes.
  ObjectFixture get theEmptyOne => _one('an empty object', (o) => o.size == 0);

  /// The object of [objects] that spans more than one 64 KiB chunk.
  ObjectFixture get aMultiChunkOne =>
      _one('a multi-chunk object', (o) => o.size > 65536);

  /// A small object of one chunk, with bytes.
  ObjectFixture get aSmallOne =>
      _one('a small object of one chunk', (o) => o.size > 0 && o.size <= 64);

  /// The object whose key is nested.
  ObjectFixture get aNestedOne =>
      _one('a nested key', (o) => o.key.contains('/'));

  ObjectFixture _one(String what, bool Function(ObjectFixture) holds) {
    final found = [
      for (final object in objects)
        if (holds(object)) object,
    ];
    if (found.isEmpty) {
      throw StateError('$name holds no $what');
    }
    return found.first;
  }
}

/// One record of a 1.0.0 `files` store.
final class RecordFixture {
  const RecordFixture({
    required this.key,
    required this.bodyBase64,
    required this.contentType,
    required this.metadata,
    required this.writtenAt,
  });

  final String key;

  /// The record's body as base64.
  final String bodyBase64;
  final String? contentType;
  final Map<String, String> metadata;
  final int writtenAt;
}

/// One object as 1.0.0 read it back.
final class ObjectFixture {
  const ObjectFixture({
    required this.key,
    required this.size,
    required this.sha256,
    required this.contentType,
    required this.metadata,
    required this.lastModified,
    required this.etag,
  });

  final String key;
  final int size;
  final String sha256;
  final String? contentType;
  final Map<String, String> metadata;
  final int lastModified;
  final String etag;
}

final StoreFixture defaultStackStore = StoreFixture('defaultStackStore');
final StoreFixture bareStore = StoreFixture('bareStore');

Future<void>? _loading;

/// Fills [defaultStackStore] and [bareStore] from their committed dumps through
/// the hybrid channel, once per run.
Future<void> loadOldStores() => _loading ??= _loadOldStores();

Future<void> _loadOldStores() async {
  final channel = spawnHybridUri('../platform/web/idb_dump_hybrid.dart');
  final replies = StreamIterator<Object?>(channel.stream);
  for (final (store, seed) in [
    (defaultStackStore, defaultStackSeed),
    (bareStore, bareStoreSeed),
  ]) {
    channel.sink.add(<String, Object?>{
      'op': 'load',
      'path': '$_dumpRoot/$seed.idb.json.gz',
    });
    await replies.moveNext();
    final reply = replies.current! as Map<Object?, Object?>;
    fillStoreFromDump(
      store,
      utf8.decode(base64.decode(reply['bytes']! as String)),
    );
  }
  await replies.cancel();
}

/// Fills [store] from the dump [text]: the `files` store of its one database.
/// Each manifest with its chunk records makes one object; a record with no
/// manifest and no chunk key is an object of its own, as the raw store holds it.
void fillStoreFromDump(StoreFixture store, String text) {
  final database = decodeIdbDump(text).single;
  final files = database.stores.singleWhere((s) => s.name == 'files');
  final rows = <String, Map<String, Object?>>{
    for (final row in files.rows)
      row.key! as String: row.value! as Map<String, Object?>,
  };
  // Every release dump holds the same two chunk rows of an interrupted write,
  // `interrupted/new`, with no manifest. They are the F12 case, which has its
  // own inline test, so the store holds the objects and their rows only.
  bool isInterrupted(String key) =>
      _chunkKey.hasMatch(key) &&
      !rows.containsKey('${key.replaceFirst(_chunkKey, '')}__manifest');
  final records = [
    for (final entry in rows.entries)
      if (!isInterrupted(entry.key))
        RecordFixture(
          key: entry.key,
          bodyBase64: base64.encode(entry.value['body']! as Uint8List),
          contentType: entry.value['contentType'] as String?,
          metadata: _strings(entry.value['metadata']),
          writtenAt: entry.value['writtenAt']! as int,
        ),
  ];
  final objects = <ObjectFixture>[];
  for (final entry in rows.entries) {
    final key = entry.key;
    final row = entry.value;
    if (key.endsWith('__manifest')) {
      final base = key.substring(0, key.length - '__manifest'.length);
      final meta = _strings(row['metadata']);
      final bytes = BytesBuilder(copy: false);
      final chunks = int.parse(meta['chunkCount']!);
      for (var i = 0; i < chunks; i++) {
        final chunk = rows['${base}__g${meta['generation']}__c$i']!;
        bytes.add(chunk['body']! as Uint8List);
      }
      final content = bytes.takeBytes();
      final size = int.parse(meta['totalSize']!);
      if (content.length != size) {
        throw StateError('$base: chunks hold ${content.length}, not $size');
      }
      objects.add(
        _object(
          key: base,
          content: content,
          contentType: row['contentType'] as String?,
          metadata: {
            for (final e in meta.entries)
              if (!_layerNames.contains(e.key)) e.key: e.value,
          },
          writtenAt: row['writtenAt']! as int,
        ),
      );
    } else if (!_chunkKey.hasMatch(key) &&
        !rows.containsKey('${key}__manifest')) {
      objects.add(
        _object(
          key: key,
          content: row['body']! as Uint8List,
          contentType: row['contentType'] as String?,
          metadata: _strings(row['metadata']),
          writtenAt: row['writtenAt']! as int,
        ),
      );
    }
  }
  objects.sort((a, b) => a.key.compareTo(b.key));
  store
    ..version = database.version
    ..stores = [files.name]
    ..records = records
    ..objects = objects;
}

ObjectFixture _object({
  required String key,
  required Uint8List content,
  required String? contentType,
  required Map<String, String> metadata,
  required int writtenAt,
}) => ObjectFixture(
  key: key,
  size: content.length,
  sha256: sha256Hex(content),
  contentType: contentType,
  metadata: metadata,
  lastModified: writtenAt,
  etag: 't$writtenAt',
);

Map<String, String> _strings(Object? map) => {
  for (final entry in (map! as Map<String, Object?>).entries)
    entry.key: entry.value! as String,
};
