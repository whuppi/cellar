/// Web: today's IndexedDB writes, read back from the browser, validate against
/// the IndexedDB spec. The rows of `objects` and `reserved` are read with plain
/// IndexedDB calls; the databases come from `indexedDB.databases()` and the OPFS
/// folders from the origin's root. A listing a browser lacks is skipped by a
/// capability check, and only that listing. Invoked only by the web suite.
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/format/specs/indexed_db/format_2_0.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../format/store_validator.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

String _name(String label) => 'cellar_spec_idb_${label}_${_databases++}';

/// The names of every database the browser lists, or null when this browser has
/// no `indexedDB.databases()`.
Future<List<String>?> _databaseNames() async {
  final factory = web.window.indexedDB as JSObject;
  if (!factory.has('databases')) return null;
  final infos = await factory
      .callMethod<JSPromise<JSArray<JSObject>>>('databases'.toJS)
      .toDart;
  return [
    for (final info in infos.toDart)
      info.getProperty<JSString>('name'.toJS).toDart,
  ];
}

/// The origin's OPFS root, or null when this browser has no `getDirectory`.
Future<JSObject?> _opfsRoot() async {
  final navigator = web.window.navigator as JSObject;
  final storage = navigator.getProperty<JSAny?>('storage'.toJS);
  if (storage.isUndefinedOrNull) return null;
  final manager = storage! as JSObject;
  if (!manager.has('getDirectory')) return null;
  return manager.callMethod<JSPromise<JSObject>>('getDirectory'.toJS).toDart;
}

Future<List<JSObject>> _children(JSObject directory) async {
  final children = <JSObject>[];
  final iterator = directory.callMethod<JSObject>('values'.toJS);
  while (true) {
    final step = await iterator
        .callMethod<JSPromise<JSObject>>('next'.toJS)
        .toDart;
    if (step.getProperty<JSBoolean>('done'.toJS).toDart) break;
    children.add(step.getProperty<JSObject>('value'.toJS));
  }
  return children;
}

/// Every file under [directory], named `prefix/<path below it>`.
Future<List<(String, JSObject)>> _files(
  JSObject directory,
  String prefix,
) async {
  final files = <(String, JSObject)>[];
  for (final child in await _children(directory)) {
    final path = '$prefix/${child.getProperty<JSString>('name'.toJS).toDart}';
    if (child.getProperty<JSString>('kind'.toJS).toDart == 'directory') {
      files.addAll(await _files(child, path));
    } else {
      files.add((path, child));
    }
  }
  return files;
}

/// The OPFS files of the volume and handle folders of [database], named
/// `opfs/<top>/d-<database>/<path>`. Empty when the origin has no OPFS.
Future<List<String>> _opfsNames(String database) async {
  final root = await _opfsRoot();
  if (root == null) return const [];
  final folder = 'd-${Uri.encodeComponent(database)}';
  final names = <String>[];
  for (final top in const ['cellar-volumes', 'cellar-handles']) {
    final JSObject topHandle;
    try {
      topHandle = await root
          .callMethod<JSPromise<JSObject>>('getDirectoryHandle'.toJS, top.toJS)
          .toDart;
    } on Object {
      continue;
    }
    final JSObject dbHandle;
    try {
      dbHandle = await topHandle
          .callMethod<JSPromise<JSObject>>(
            'getDirectoryHandle'.toJS,
            folder.toJS,
          )
          .toDart;
    } on Object {
      continue;
    }
    for (final (path, _) in await _files(dbHandle, 'opfs/$top/$folder')) {
      names.add(path);
    }
  }
  return names;
}

/// Every problem of the bucket database [name] against the IndexedDB spec: its
/// names, and each row a name holds.
Future<List<String>> _problems(String name) async {
  final values = <String, Object?>{};
  for (final key in await rawStringKeys(name, 'objects')) {
    values['objects/$key'] = await rawObjectRecord(name, key);
  }
  for (final key in await rawStringKeys(name, 'reserved')) {
    values['reserved/$key'] = (await rawGet(
      name,
      'reserved',
      key.toJS,
    ))?.dartify();
  }
  final databases = await _databaseNames();
  final databaseNames = [
    for (final database in databases ?? const <String>[])
      if (database == name || database.startsWith('${name}__volume__'))
        'databases/$database',
  ];
  final names = [...values.keys, ...databaseNames, ...await _opfsNames(name)];
  final verdict = validateNames(
    indexedDbFormat2_0,
    names,
    reservedPrefixes: const ['reserved/'],
  );
  final problems = [
    ...verdict.problems,
    for (final foreign in verdict.foreign) '$foreign is foreign to the spec',
  ];
  for (final entry in verdict.matched.entries) {
    final record = entry.value.record;
    if (record == null) continue;
    final value = values[entry.key];
    if (value == null) {
      problems.add('${entry.key} holds no row');
      continue;
    }
    problems.addAll(
      validateRecord(record, value).map((p) => '${entry.key}: $p'),
    );
  }
  return problems;
}

/// Writes every operation IndexedDB offers to a bucket named [name].
Future<void> _scenario(String name) async {
  final backend = IndexedDbBackend(databaseName: name);
  addTearDown(backend.dispose);
  final bytes = Uint8List.fromList(List.filled(300, 7));
  const type = WriteOptions(contentType: 'text/plain', metadata: {'m': '1'});
  await backend.write('a', bytes, type);
  await backend.writeStream('s', Stream.value(bytes));
  await backend.write('dir/k', bytes);
  await backend.copy('a', 'c');
  await backend.capabilities.mover!.move('c', 'moved');
  await backend.write('onto', bytes);
  await backend.capabilities.mover!.move('moved', 'onto');
  await backend.replaceMetadata('a', metadata: {'m': '2'});
  await backend.capabilities.ageStamps!.stamp(
    'a',
    agedFrom: DateTime.utc(2024),
    ifMatch: (await backend.head('a'))!.etag!,
  );
  await backend.delete('s');
  await backend.capabilities.volumes!.create('db/gone');
  await backend.capabilities.volumes!.delete('db/gone');
  await backend.capabilities.volumes!.create('db/kept');
  final handle = await backend.capabilities.materializer!.materialize('a');
  await handle.dispose();
}

void registerIndexedDbSpecTests() {
  group('IndexedDB format 2.0: today\'s writes validate', () {
    test('a bucket written by every operation validates', () async {
      final name = _name('every');
      await _scenario(name);
      final problems = await _problems(name);
      expect(problems, isEmpty, reason: problems.join('\n'));
    }, timeout: t(60));
  });
}
