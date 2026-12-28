/// The 1.0.0 downgrade law: for each native store shape the current build
/// writes or drains, cellar 1.0.0 from pub.dev
/// (`test/downgrade_100`) opens the store and is held to what that released
/// build actually does, then the current 2.0.0 build opens it again.
///
/// What 1.0.0 does on native, asserted here: `listKeys('')` contains names
/// under `.cellar/`; `list('')` throws `InvalidKeyError`; `list` under a
/// prefix that holds objects works; its lifecycle pass evicts nothing; by
/// key it reads every object byte for byte with its content type and
/// metadata, and writes, replaces and deletes. Then 2.0.0 opens the store:
/// every object 1.0.0 did not delete or replace is byte for byte, 1.0.0's
/// writes are there, a volume's files are byte for byte, the etags of the
/// objects 1.0.0 rewrote are the weak form, and there is no error.
///
/// Not asserted (it holds from 2.0 on, never in 1.0.0): that no cellar-owned
/// name is listed. 1.0.0's `listKeys('')` is expected to name `.cellar/`.
///
/// On the web 1.0.0's `open` fails with its `StateError` (the browser refuses
/// the version 2 database); this VM package runs the native law.
///
/// The 2.x downgrade law uses this package shape against the previous
/// release P from the registry beside the current release N, run at
/// every release from 2.0.1 on, for each fixture on each backend. For 2.0.0
/// the previous release is 1.0.0, and this package is that law.
///
/// usage: `dart tool/downgrade_driver.dart <old-package-dir> <work-dir> -- <dart> [args...]`
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    show pathOf;
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:cellar/src/rules/reserved_metadata.dart' show metaSeal;

import '../test/harness/test_encryption.dart';
import '../test/harness/reserved_stores_1_0.dart';
import 'compat/api_2/adapter.dart';
import 'compat/api_2/encryptor.dart';
import 'compat/core/dump.dart';
import 'compat/core/test_encryptor.dart';
import 'compat/native/pack_io.dart';

/// The path of [key]'s body in a store folder. 1.0.0 takes that path for the
/// key, so it finds a key only when the two are the same: one with a capital
/// is stored under an escaped name that 1.0.0 lists, cannot read by its key and
/// refuses to delete.
String _nameOnDisk(String key) => pathOf(key).join('/');

bool _foundBy100(String key) => _nameOnDisk(key) == key;

Uint8List _bytes(int n, int salt) =>
    Uint8List.fromList([for (var i = 0; i < n; i++) (i * 7 + salt) % 251]);

final class _Expected {
  const _Expected(this.bytes, this.contentType, this.metadata, {this.carried});
  final Uint8List bytes;
  final String? contentType;
  final Map<String, String> metadata;

  /// The etag the object had before the drain, which the drain carried in its
  /// record's `cellar.carriedEtag`, or null for an object the drain did not move.
  final String? carried;
}

bool _sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// The metadata 1.0.0 shows for [expected]. A drained object's carried etag is
/// taken out of it, and must be the etag the object had before the drain.
Map<String, Object?> _shownMeta(
  Map<String, Object?> got,
  _Expected expected,
  String where,
  List<String> failures,
) {
  final shown = Map<String, Object?>.of(got);
  final carried = expected.carried;
  if (carried != null && shown.remove('cellar.carriedEtag') != carried) {
    failures.add(
      '$where: the carried etag is not the one the object had before the drain, '
      '$carried',
    );
  }
  return shown;
}

bool _sameMeta(Map<String, Object?> a, Map<String, String> b) =>
    a.length == b.length && b.entries.every((e) => a[e.key] == e.value);

const String _volumeKey = 'vol/db';
final Map<String, Uint8List> _volumeFiles = {
  'f.dat': _bytes(50, 21),
  'nested/journal.dat': _bytes(70, 22),
};

/// Holds the files of `reservedStores1_0`, which the native suite opens, to
/// what cellar 1.0.0 from pub.dev writes for the same calls.
Future<void> _reservedNames({
  required List<String> dart,
  required String oldDir,
  required Directory work,
  required List<String> failures,
}) async {
  final root = Directory('${work.absolute.path}/reserved')
    ..createSync(recursive: true);
  final run = await Process.run(dart.first, [
    ...dart.skip(1),
    'run',
    'bin/reserved_names.dart',
    root.path,
  ], workingDirectory: oldDir);
  if (run.exitCode != 0) {
    failures.add('reserved: 1.0.0 did not write the stores: ${run.stderr}');
    return;
  }
  for (final MapEntry(key: name, value: files) in reservedStores1_0.entries) {
    final bucket = Directory('${root.path}/$name/default');
    final written = {
      for (final entity in bucket.listSync(recursive: true))
        if (entity is File)
          entity.path.substring(bucket.path.length + 1): utf8.decode(
            entity.readAsBytesSync(),
          ),
    };
    for (final path in {...written.keys, ...files.keys}) {
      if (written[path] == files[path]) continue;
      failures.add(
        'reserved: $name/$path is ${written[path]} from 1.0.0, and '
        '${files[path]} in reserved_stores_1_0.dart',
      );
    }
  }
}

Future<void> main(List<String> args) async {
  final dash = args.indexOf('--');
  if (args.length < 4 || dash != 2 || dash == args.length - 1) {
    stderr.writeln(
      'usage: downgrade_driver <old-package-dir> <work-dir> -- <dart> [args...]',
    );
    exit(2);
  }
  final oldDir = args[0];
  final work = Directory(args[1])..createSync(recursive: true);
  final dart = args.sublist(dash + 1);
  final failures = <String>[];

  final plainObjects = <String, _Expected>{
    'photos/sunset': _Expected(_bytes(30, 1), 'image/png', {'album': 'trip'}),
    'notes/a': _Expected(_bytes(12, 2), 'text/plain', const {}),
    'notes/b': _Expected(_bytes(40, 3), null, {'n': '1'}),
    'data/replaced': _Expected(_bytes(21, 4), 'c/old', {'m': 'old'}),
    'data/deleted': _Expected(_bytes(9, 5), null, const {}),
  };

  final only = Platform.environment['DOWNGRADE_ONLY'];
  if (only == null || only == 'plain') {
    await _plainShape(
      dart: dart,
      oldDir: oldDir,
      work: work,
      objects: plainObjects,
      deleteKey: 'data/deleted',
      replaceKey: 'data/replaced',
      prefixes: const ['photos/', 'data/'],
      failures: failures,
    );
  }
  if (only == null || only == 'chunked') {
    await _chunkedFixtureShape(
      dart: dart,
      oldDir: oldDir,
      work: work,
      failures: failures,
    );
  }
  if (only == null || only == 'born') {
    await _bornShape(
      dart: dart,
      oldDir: oldDir,
      work: work,
      failures: failures,
    );
  }
  if (only == null || only == 'conflict') {
    await _conflictShape(
      dart: dart,
      oldDir: oldDir,
      work: work,
      failures: failures,
    );
  }
  if (only == null || only == 'reserved') {
    await _reservedNames(
      dart: dart,
      oldDir: oldDir,
      work: work,
      failures: failures,
    );
  }

  if (failures.isEmpty) {
    stdout.writeln('downgrade law: PASS');
    return;
  }
  stderr.writeln('downgrade law: FAILED');
  for (final failure in failures) {
    stderr.writeln(' - $failure');
  }
  exit(1);
}

Future<void> _writeVolume(Cellar cellar) async {
  final volume = await cellar.volumes.create(_volumeKey) as VolumeDirectory;
  for (final entry in _volumeFiles.entries) {
    final file = File('${volume.path}/${entry.key}');
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(entry.value);
  }
}

Future<void> _prepareNative(
  Directory root,
  Map<String, _Expected> objects,
) async {
  final appRoot = Directory('${root.path}/app')..createSync(recursive: true);
  final storeDir = Directory('${appRoot.path}/default');
  final backend = FileSystemBackend(storeDir.path);
  final cellar = Cellar.withBackends(
    {'default': backend},
    defaultBucket: 'default',
    lifecycles: {
      'default': const Lifecycle(
        maxBytes: 1 << 30,
        runInterval: Duration(days: 30),
      ),
    },
  );
  await cellar.open();
  try {
    for (final entry in objects.entries) {
      await cellar.write(
        entry.key,
        entry.value.bytes,
        contentType: entry.value.contentType,
        metadata: entry.value.metadata,
      );
    }
    await _writeVolume(cellar);
    await cellar.runLifecycle();
    await backend.capabilities.leftovers!.sweep();
  } finally {
    await cellar.dispose();
    await backend.dispose();
  }
}

/// The shape the current native default stack writes: a `Cellar(name: 'app')`
/// over a fresh root, written by the current build.
Future<void> _plainShape({
  required List<String> dart,
  required String oldDir,
  required Directory work,
  required Map<String, _Expected> objects,
  required String deleteKey,
  required String replaceKey,
  required List<String> prefixes,
  required List<String> failures,
}) async {
  final root = Directory('${work.path}/plain')..createSync(recursive: true);
  await _prepareNative(root, objects);
  await _runShape(
    label: 'current native store',
    dart: dart,
    oldDir: oldDir,
    work: work,
    root: root,
    original: objects,
    deleteKey: deleteKey,
    replaceKey: replaceKey,
    prefixes: prefixes,
    failures: failures,
  );
}

/// The first line of [got] that differs from [want], or null when they are equal.
String? _firstDifference(String want, String got) {
  final wanted = want.split('\n');
  final actual = got.split('\n');
  for (var i = 0; i < wanted.length || i < actual.length; i++) {
    final a = i < wanted.length ? wanted[i] : '<no line>';
    final b = i < actual.length ? actual[i] : '<no line>';
    if (a != b) return 'line ${i + 1}: recorded "$a", now "$b"';
  }
  return null;
}

/// A key that 1.0.0 and 2.0.0 both name plainly: one lower-case segment.
final RegExp _plainRootKey = RegExp(r'^[a-z][a-z0-9]*$');

/// The 1.0.0 chunk fixture over the file system, drained by the current
/// build's [ChunkedBackendUpgrade] into plain files before 1.0.0 opens it. The
/// store is the committed seed 1 of tag v1.0.0; its dump is the recorded one.
Future<void> _chunkedFixtureShape({
  required List<String> dart,
  required String oldDir,
  required Directory work,
  required List<String> failures,
}) async {
  final root = Directory('${work.path}/chunked')..createSync(recursive: true);
  final appRoot = Directory('${root.path}/app')..createSync(recursive: true);
  final storeDir = Directory('${appRoot.path}/default');
  final seed = 'test/fixtures/compat/v1.0.0/chunked/seed_1';
  await unpackInto(File('$seed.cellarpack.gz').readAsBytesSync(), appRoot.path);
  final recorded =
      jsonDecode(File('$seed.json').readAsStringSync())['dump'] as String;

  final oldStore = FileSystemBackend(storeDir.path);
  final currentStore = FileSystemBackend(storeDir.path);
  final upgrade = ChunkedBackendUpgrade(
    oldStore: oldStore,
    current: currentStore,
  );
  final etagsBefore = {
    for (final entry in await upgrade.walk('', withInfo: true).toList())
      entry.key: entry.info?.etag,
  };
  try {
    await chunkedBackendUpgradeDrained(upgrade);
  } finally {
    await upgrade.dispose();
    await oldStore.dispose();
    await currentStore.dispose();
  }

  final objects = <String, _Expected>{};
  final backend = FileSystemBackend(storeDir.path);
  final cellar = Cellar.withBackends(
    {'default': backend},
    defaultBucket: 'default',
    lifecycles: {
      'default': const Lifecycle(
        maxBytes: 1 << 30,
        runInterval: Duration(days: 30),
      ),
    },
  );
  await cellar.open();
  try {
    final store = CellarCompatStore(cellar);
    final drained = await StoreDump.of(store);
    final difference = _firstDifference(recorded, drained);
    if (difference != null) {
      failures.add(
        'chunked fixture: the drained store differs from the recorded dump, '
        '$difference',
      );
    }
    for (final key in await store.listKeys('')) {
      final bytes = (await store.read(key))!;
      final facts = (await store.head(key))!;
      objects[key] = _Expected(
        bytes,
        facts.contentType,
        facts.metadata,
        carried: etagsBefore[key],
      );
    }
    await _writeVolume(cellar);
    await cellar.runLifecycle();
    await backend.capabilities.leftovers!.sweep();
  } finally {
    await cellar.dispose();
    await backend.dispose();
  }

  // The keys the 1.0.0 app acts on are picked from the store's own keys: the
  // first two plain root keys, and up to two prefixes of objects.
  final keys = objects.keys.toList();
  final rootKeys = [
    for (final key in keys)
      if (_plainRootKey.hasMatch(key)) key,
  ];
  final deleteKey = rootKeys.first;
  final replaceKey = rootKeys[1];
  final prefixes = <String>{
    for (final key in keys)
      if (key.contains('/')) key.substring(0, key.indexOf('/') + 1),
  }.take(2).toList();

  await _runShape(
    label: 'drained chunked 1.0.0 fixture',
    dart: dart,
    oldDir: oldDir,
    work: work,
    root: root,
    original: objects,
    deleteKey: deleteKey,
    replaceKey: replaceKey,
    prefixes: prefixes,
    failures: failures,
  );
}

/// Runs the 1.0.0 app over [root] with [plan], and answers its report, or null
/// after a failure was recorded.
Future<Map<String, Object?>?> _runOld({
  required List<String> dart,
  required String oldDir,
  required Directory root,
  required String label,
  required Map<String, Object?> plan,
  required List<String> failures,
}) async {
  final appRoot = Directory('${root.path}/app')..createSync(recursive: true);
  final planFile = File('${root.path}-${_slug(label)}-plan.json')
    ..writeAsStringSync(jsonEncode(plan));
  final reportFile = File('${root.path}-${_slug(label)}-report.json');
  final result = await Process.run(dart.first, [
    ...dart.skip(1),
    'run',
    'bin/old_app.dart',
    appRoot.path,
    planFile.path,
    reportFile.path,
  ], workingDirectory: oldDir);
  if (result.exitCode != 0) {
    failures.add(
      '$label: the 1.0.0 app failed (exit ${result.exitCode}): ${result.stderr}',
    );
    return null;
  }
  try {
    return (jsonDecode(reportFile.readAsStringSync()) as Map)
        .cast<String, Object?>();
  } catch (error) {
    failures.add('$label: the 1.0.0 app wrote no report: $error');
    return null;
  }
}

/// A 2.0.0 write over a key the current store cannot take, in the old layout.
///
/// 1.0.0 writes a two-chunk object under a key shaped like one of its chunk
/// records, so the current store cannot take the key: 2.0.0 replaces the object
/// in the old layout, in chunks of the size the object had (64 KiB), and 1.0.0
/// must read the 200 KiB it wrote, whole and by ranges past 64 KiB. A range it
/// cannot serve must be refused with a typed error, never answered with other
/// bytes.
Future<void> _conflictShape({
  required List<String> dart,
  required String oldDir,
  required Directory work,
  required List<String> failures,
}) async {
  const key = 'conflict__g0__c0';
  const replacedLength = 204800;
  final root = Directory('${work.path}/conflict')..createSync(recursive: true);
  final first = _bytes(102400, 21);
  final replaced = _bytes(replacedLength, 22);

  final written = await _runOld(
    dart: dart,
    oldDir: oldDir,
    root: root,
    label: 'conflict: 1.0.0 writes',
    plan: {
      'read': const <String>[],
      'listPrefixes': const <String>[],
      'writes': [
        {
          'key': key,
          'bytes': base64Encode(first),
          'contentType': 'c/one',
          'metadata': const <String, String>{},
        },
      ],
      'deletes': const <String>[],
      'ranges': const <Map<String, Object?>>[],
      'chunked': true,
      'readOnly': true,
    },
    failures: failures,
  );
  if (written == null) return;
  final writes = (written['writes']! as Map).cast<String, Object?>();
  if (writes[key] != 'ok') {
    failures.add('conflict: 1.0.0 could not write $key: ${writes[key]}');
    return;
  }
  final manifests = [
    for (final file in root.listSync(recursive: true).whereType<File>())
      if (file.path.endsWith('__manifest')) file,
  ];
  if (manifests.isEmpty) {
    failures.add(
      'conflict: 1.0.0 wrote no manifest for $key; the shape cannot express '
      'a chunked 1.0.0 object here',
    );
    return;
  }
  final storeDir = manifests.single.parent;

  final backend = FileSystemBackend(storeDir.path);
  final upgrade = ChunkedBackendUpgrade(oldStore: backend, current: backend);
  try {
    await upgrade.write(
      key,
      replaced,
      const WriteOptions(contentType: 'c/two'),
    );
    if (!_sameBytes(await upgrade.read(key), replaced)) {
      failures.add(
        'conflict: 2.0.0 reads back different bytes after its write',
      );
    }
    final chunk0 = await backend.head('${key}__g1__c0');
    if (chunk0 == null || chunk0.size != 65536) {
      failures.add(
        'conflict: 2.0.0 wrote chunk 0 of $key with ${chunk0?.size} bytes, '
        'not 65536 (the size 1.0.0 reads a range by)',
      );
    }
  } finally {
    await upgrade.dispose();
    await backend.dispose();
  }

  final read = await _runOld(
    dart: dart,
    oldDir: oldDir,
    root: root,
    label: 'conflict: 1.0.0 reads',
    plan: {
      'read': [key],
      'listPrefixes': const <String>[],
      'writes': const <Map<String, Object?>>[],
      'deletes': const <String>[],
      'chunked': true,
      'readOnly': true,
      'ranges': [
        {'key': key, 'start': 65536 - 16, 'length': 64},
        {'key': key, 'start': 100000, 'length': 5000},
        {'key': key, 'start': replacedLength - 10, 'length': 100},
      ],
    },
    failures: failures,
  );
  if (read == null) return;

  final whole = ((read['read']! as Map)[key]! as Map).cast<String, Object?>();
  if (whole['bytes'] != base64Encode(replaced)) {
    failures.add(
      'conflict: 1.0.0 read of $key is not the 200 KiB 2.0.0 wrote: '
      '${whole['error'] ?? 'different bytes'}',
    );
  }
  const ranges = [(65536 - 16, 64), (100000, 5000), (replacedLength - 10, 100)];
  final answers = (read['ranges']! as List).cast<Map<String, Object?>>();
  for (var i = 0; i < ranges.length; i++) {
    final (start, length) = ranges[i];
    final end = start + length < replacedLength
        ? start + length
        : replacedLength;
    final expected = replaced.sublist(start, end);
    final answer = answers[i];
    if (answer['error'] != null) {
      final error = '${answer['error']}';
      if (!error.contains('Error')) {
        failures.add(
          'conflict: 1.0.0 range $start+$length failed untyped: $error',
        );
      } else {
        stdout.writeln(
          'conflict: 1.0.0 refused range $start+$length cleanly: $error',
        );
      }
    } else if (answer['bytes'] != base64Encode(expected)) {
      failures.add(
        'conflict: 1.0.0 range $start+$length returned other bytes than 2.0.0 wrote',
      );
    }
  }

  final again = FileSystemBackend(storeDir.path);
  final reopened = ChunkedBackendUpgrade(oldStore: again, current: again);
  try {
    if (!_sameBytes(await reopened.read(key), replaced)) {
      failures.add(
        'conflict: 2.0.0 reads different bytes after 1.0.0 read the store',
      );
    }
  } finally {
    await reopened.dispose();
    await again.dispose();
  }
}

/// A store 2.0.0 is born with: the record of its encrypted object holds the
/// seal entry, never the bare name. 1.0.0 opens it read-only and
/// reads the object as its stored bytes, changing no byte; then 1.0.0 writes
/// an encrypted object, which 2.0.0 hands out as the stored bytes it is, since
/// the store's birth is 2 and the bare name is not the layer's there.
Future<void> _bornShape({
  required List<String> dart,
  required String oldDir,
  required Directory work,
  required List<String> failures,
}) async {
  const secret = 'secret';
  const fromOld = 'fromold';
  final root = Directory('${work.path}/born')..createSync(recursive: true);
  final appRoot = Directory('${root.path}/app')..createSync(recursive: true);
  final storeDir = Directory('${appRoot.path}/default');
  final plain = _bytes(3000, 31);
  final newer = _bytes(2000, 32);

  // The bucket reads plain objects too: what 1.0.0 writes here is one for it.
  Cellar encrypted() => Cellar.withBackends({
    'default': encryptedOver(
      FileSystemBackend(storeDir.path),
      bucket: 'default',
      encryption: testEncryption(
        encryptorFormat: testEncryptorFormat(
          encryptor: const TestObjectEncryptorV2(),
          key: testEncryptionKey,
        ),
      ),
    ),
  }, defaultBucket: 'default');

  final born = encrypted();
  await born.open();
  try {
    await born.write(secret, plain, contentType: 'c/s', metadata: {'k': 'v'});
  } finally {
    await born.dispose();
  }
  final raw = FileSystemBackend(storeDir.path);
  final rawInfo = await raw.head(secret);
  final stored = await raw.read(secret);
  if (rawInfo == null ||
      !rawInfo.metadata.containsKey(metaSeal) ||
      rawInfo.metadata.containsKey('cellar.encrypted') ||
      rawInfo.metadata.containsKey('encrypted')) {
    failures.add(
      'born: 2.0.0 wrote $secret with metadata ${rawInfo?.metadata}; a store '
      'born at 2.0.0 writes $metaSeal and never the names of an older format',
    );
  }

  final beforeRead = _treeDigest(_fileBytes(storeDir));
  final readReport = await _runOld(
    dart: dart,
    oldDir: oldDir,
    root: root,
    label: 'born: 1.0.0 reads',
    plan: {
      'read': [secret],
      'listPrefixes': const <String>[],
      'writes': const <Map<String, Object?>>[],
      'deletes': const <String>[],
      'ranges': const <Map<String, Object?>>[],
      'readOnly': true,
    },
    failures: failures,
  );
  if (readReport == null) return;
  if (_treeDigest(_fileBytes(storeDir)) != beforeRead) {
    failures.add('born: 1.0.0 reading $secret changed a byte of the store');
  }
  final got = ((readReport['read']! as Map)[secret]! as Map)
      .cast<String, Object?>();
  if (got['error'] != null) {
    failures.add('born: 1.0.0 read of $secret threw: ${got['error']}');
  } else {
    if (got['bytes'] != base64Encode(stored)) {
      failures.add('born: 1.0.0 read of $secret is not the stored bytes');
    }
    if (got['size'] != stored.length) {
      failures.add(
        'born: 1.0.0 reports $secret with size ${got['size']}, the stored size '
        'is ${stored.length}',
      );
    }
  }

  final writeReport = await _runOld(
    dart: dart,
    oldDir: oldDir,
    root: root,
    label: 'born: 1.0.0 writes',
    plan: {
      'read': const <String>[],
      'listPrefixes': const <String>[],
      'writes': [
        {
          'key': fromOld,
          'bytes': base64Encode(newer),
          'contentType': 'c/old',
          'metadata': const <String, String>{},
        },
      ],
      'deletes': const <String>[],
      'ranges': const <Map<String, Object?>>[],
      'encrypt': true,
      'readOnly': true,
    },
    failures: failures,
  );
  if (writeReport == null) return;
  final writes = (writeReport['writes']! as Map).cast<String, Object?>();
  if (writes[fromOld] != 'ok') {
    failures.add('born: 1.0.0 could not write $fromOld: ${writes[fromOld]}');
    return;
  }
  final oldStored = await raw.read(fromOld);
  if (String.fromCharCodes(oldStored.take(4)) != 'DGX1') {
    failures.add(
      'born: 1.0.0 did not encrypt $fromOld: the stored bytes lack its magic',
    );
  }

  final again = encrypted();
  await again.open();
  try {
    final handed = await again.read(fromOld);
    if (!_sameBytes(handed, oldStored)) {
      failures.add(
        'born: 2.0.0 handed out $fromOld as other bytes than 1.0.0 stored',
      );
    }
  } finally {
    await again.dispose();
  }
}

/// Every file under [root] whose store-relative path starts with [prefix],
/// with its bytes as base64.
Map<String, String> _fileBytes(Directory root, {String prefix = ''}) => {
  for (final file in root.listSync(recursive: true).whereType<File>())
    if (file.path
        .substring(root.path.length + 1)
        .replaceAll(r'\', '/')
        .startsWith(prefix))
      file.path.substring(root.path.length + 1).replaceAll(r'\', '/'):
          base64Encode(file.readAsBytesSync()),
};

/// A 64-bit FNV-1a digest of [files] by relative path and bytes.
String _treeDigest(Map<String, String> files) {
  final keys = files.keys.toList()..sort();
  var hash = BigInt.parse('cbf29ce484222325', radix: 16);
  final prime = BigInt.parse('100000001b3', radix: 16);
  final mask = (BigInt.one << 64) - BigInt.one;
  void add(Iterable<int> bytes) {
    for (final byte in bytes) {
      hash = ((hash ^ BigInt.from(byte)) * prime) & mask;
    }
  }

  for (final key in keys) {
    add(utf8.encode(key));
    add(const [0]);
    add(base64Decode(files[key]!));
    add(const [0]);
  }
  return hash.toRadixString(16).padLeft(16, '0');
}

bool _sameFileBytes(Map<String, String> a, Map<String, String> b) {
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    if (b[entry.key] != entry.value) return false;
  }
  return true;
}

Future<void> _runShape({
  required String label,
  required List<String> dart,
  required String oldDir,
  required Directory work,
  required Directory root,
  required Map<String, _Expected> original,
  required String deleteKey,
  required String replaceKey,
  required List<String> prefixes,
  required List<String> failures,
}) async {
  const writeKey = '100/written';
  final written = _Expected(_bytes(48, 9), 'text/plain', const {'by': '1.0.0'});
  final replaced = _Expected(_bytes(33, 11), 'c/from-100', const {'m': '100'});
  final present = original.keys.toList()..sort();
  final plan = {
    'read': present,
    'listPrefixes': prefixes,
    'writes': [
      {
        'key': replaceKey,
        'bytes': base64Encode(replaced.bytes),
        'contentType': replaced.contentType,
        'metadata': replaced.metadata,
      },
      {
        'key': writeKey,
        'bytes': base64Encode(written.bytes),
        'contentType': written.contentType,
        'metadata': written.metadata,
      },
    ],
    'deletes': [deleteKey],
  };
  final planFile = File('${work.path}/plan-${_slug(label)}.json')
    ..writeAsStringSync(jsonEncode(plan));
  final reportFile = File('${work.path}/report-${_slug(label)}.json');
  final appRoot = Directory('${root.path}/app');
  final storeDir = Directory('${appRoot.path}/default');
  final cellarBefore = _fileBytes(storeDir, prefix: '.cellar/');
  final cellarDigestBefore = _treeDigest(cellarBefore);

  final result = await Process.run(dart.first, [
    ...dart.skip(1),
    'run',
    'bin/old_app.dart',
    appRoot.path,
    planFile.path,
    reportFile.path,
  ], workingDirectory: oldDir);
  if (result.exitCode != 0) {
    failures.add(
      '$label: the 1.0.0 app failed (exit ${result.exitCode}): ${result.stderr}',
    );
    return;
  }
  final Map<String, Object?> report;
  try {
    report = (jsonDecode(reportFile.readAsStringSync()) as Map)
        .cast<String, Object?>();
  } catch (error) {
    failures.add('$label: the 1.0.0 app wrote no report: $error');
    return;
  }

  // What cellar 1.0.0 listed as keys: the objects, and cellar's own `.cellar/`
  // names. Not asserted here: that no cellar-owned name is listed — that
  // holds from 2.0 on, never in 1.0.0.
  final listed = (report['listed']! as List).cast<String>();
  for (final key in original.keys) {
    if (!listed.contains(_nameOnDisk(key))) {
      failures.add('$label: 1.0.0 listKeys did not contain $key');
    }
  }
  if (!listed.any((key) => key.startsWith('.cellar/'))) {
    failures.add('$label: 1.0.0 listKeys named no .cellar/ name');
  }

  // 1.0.0's list('') succeeds too and names the `.cellar/` entries as
  // objects: its `head` never validates a key. Measured truth, not report
  // 59's reading.
  final listError = report['listError'] as String?;
  final listedWithInfo = report['listedWithInfo'];
  if (listError != null || listedWithInfo is! List) {
    failures.add(
      '$label: 1.0.0 list(\'\') failed: $listError ${report['listedWithInfo']}',
    );
  } else {
    final infoKeys = listedWithInfo.cast<String>();
    if (!infoKeys.any((key) => key.startsWith('.cellar/'))) {
      failures.add('$label: 1.0.0 list(\'\') named no .cellar/ name');
    }
    final byList = listed.toSet();
    final byInfo = infoKeys.toSet();
    if (byList.length != listed.length ||
        byInfo.length != infoKeys.length ||
        !byList.containsAll(byInfo) ||
        !byInfo.containsAll(byList)) {
      failures.add(
        '$label: 1.0.0 list(\'\') keys differ from listKeys(\'\'): '
        '${infoKeys.length} vs ${listed.length}',
      );
    }
  }

  // A prefix list works under a prefix that holds objects.
  final prefixLists =
      (report['prefixLists'] as Map?)?.cast<String, Object?>() ?? const {};
  for (final prefix in prefixes) {
    final got = prefixLists[prefix];
    if (got is! List) {
      failures.add('$label: 1.0.0 list("$prefix") failed: $got');
      continue;
    }
    final byKey = {
      for (final infos in got.cast<Map<Object?, Object?>>())
        infos['key'] as String: infos.cast<String, Object?>(),
    };
    final expectedKeys = [
      for (final entry in original.entries)
        if (entry.key.startsWith(prefix)) entry.key,
    ]..sort();
    final gotKeys = byKey.keys.toList()..sort();
    if (gotKeys.join(',') != expectedKeys.join(',')) {
      failures.add(
        '$label: 1.0.0 list("$prefix") returned $gotKeys, expected '
        '$expectedKeys',
      );
    }
    for (final key in expectedKeys) {
      final expected = original[key]!;
      final row = byKey[key]!;
      if (row['size'] != expected.bytes.length) {
        failures.add(
          '$label: 1.0.0 list("$prefix") size of $key was ${row['size']}, '
          'expected ${expected.bytes.length}',
        );
      }
      if (row['contentType'] != expected.contentType) {
        failures.add(
          '$label: 1.0.0 list("$prefix") contentType of $key was '
          '${row['contentType']}, expected ${expected.contentType}',
        );
      }
      final meta = _shownMeta(
        (row['metadata'] as Map?)?.cast<String, Object?>() ?? const {},
        expected,
        '$label: 1.0.0 list("$prefix") $key',
        failures,
      );
      if (!_sameMeta(meta, expected.metadata)) {
        failures.add(
          '$label: 1.0.0 list("$prefix") metadata of $key was $meta, '
          'expected ${expected.metadata}',
        );
      }
    }
  }

  // A lifecycle limit above the store's total evicts nothing and reports no
  // error; every original object is then read back whole below.
  final hugeLifecycleError = report['hugeLifecycleError'] as String?;
  if (hugeLifecycleError != null) {
    failures.add(
      '$label: 1.0.0 lifecycle pass with a limit above the total failed: '
      '$hugeLifecycleError',
    );
  }
  final hugeErrors = (report['hugeErrors'] as List?) ?? const [];
  if (hugeErrors.isNotEmpty) {
    failures.add(
      '$label: 1.0.0 lifecycle pass with a limit above the total reported '
      'errors: $hugeErrors',
    );
  }

  // Every object it read came back whole, with its content type and metadata.
  final read = (report['read']! as Map).cast<String, Object?>();
  for (final entry in original.entries) {
    final expected = entry.value;
    final got = (read[entry.key] as Map?)?.cast<String, Object?>();
    if (!_foundBy100(entry.key)) {
      if (got?['error'] == null) {
        failures.add('$label: 1.0.0 read ${entry.key}, stored escaped');
      }
      continue;
    }
    if (got == null || got['error'] != null) {
      failures.add(
        '$label: 1.0.0 could not read ${entry.key}: ${got?['error']}',
      );
      continue;
    }
    if (!_sameBytes(base64Decode(got['bytes']! as String), expected.bytes)) {
      failures.add('$label: 1.0.0 read different bytes for ${entry.key}');
    }
    if (got['size'] != expected.bytes.length) {
      failures.add(
        '$label: 1.0.0 head size of ${entry.key} was ${got['size']}, '
        'expected ${expected.bytes.length}',
      );
    }
    if (got['contentType'] != expected.contentType) {
      failures.add(
        '$label: 1.0.0 read contentType ${got['contentType']} for '
        '${entry.key}, expected ${expected.contentType}',
      );
    }
    final gotMeta = _shownMeta(
      (got['metadata'] as Map?)?.cast<String, Object?>() ?? const {},
      expected,
      '$label: 1.0.0 read of ${entry.key}',
      failures,
    );
    if (!_sameMeta(gotMeta, expected.metadata)) {
      failures.add(
        '$label: 1.0.0 read metadata $gotMeta for ${entry.key}, '
        'expected ${expected.metadata}',
      );
    }
  }

  final writes = (report['writes']! as Map).cast<String, Object?>();
  for (final key in [replaceKey, writeKey]) {
    if (writes[key] != 'ok') {
      failures.add('$label: 1.0.0 could not write $key: ${writes[key]}');
    }
  }
  final deletes = (report['deletes']! as Map).cast<String, Object?>();
  if (deletes[deleteKey] != 'ok') {
    failures.add(
      '$label: 1.0.0 could not delete $deleteKey: ${deletes[deleteKey]}',
    );
  }
  final listedAfter = (report['listedAfter'] as List).cast<String>();
  for (final key in [...original.keys.where((k) => k != deleteKey), writeKey]) {
    if (!listedAfter.contains(_nameOnDisk(key))) {
      failures.add('$label: 1.0.0 listKeys after writes lacks $key');
    }
  }
  if (listedAfter.contains(deleteKey)) {
    failures.add('$label: 1.0.0 listKeys after delete still has $deleteKey');
  }

  // The tight-limit phase: every `.cellar/` entry's delete is refused with
  // InvalidKeyError and reaches onEvictionError; nothing under `.cellar/`
  // changes; volume files are byte for byte; only objects are evicted.
  final tightLifecycleError = report['tightLifecycleError'] as String?;
  if (tightLifecycleError != null) {
    failures.add(
      '$label: 1.0.0 lifecycle pass with a tight limit threw: '
      '$tightLifecycleError',
    );
  }
  final tightErrors = (report['tightErrors'] as List?) ?? const [];
  final errorKeys = <String>{};
  // Objects stored under an escaped name: 1.0.0 refuses to delete one, so each
  // is still there, whole, for the current build.
  final hiddenKeys = [
    for (final key in original.keys)
      if (!_foundBy100(key)) key,
  ];
  final hidden = {for (final key in hiddenKeys) _nameOnDisk(key)};
  for (final raw in tightErrors) {
    final map = (raw as Map).cast<String, Object?>();
    final key = map['key'] as String?;
    final error = '${map['error']}';
    if (hidden.contains(key) && error.startsWith('InvalidKeyError')) continue;
    if (key == null || !key.startsWith('.cellar/')) {
      failures.add('$label: tight lifecycle tried a non-.cellar key $key');
      continue;
    }
    errorKeys.add(key);
    if (!error.startsWith('InvalidKeyError')) {
      failures.add(
        '$label: tight lifecycle delete of $key failed with $error, not '
        'InvalidKeyError',
      );
    }
  }
  final expectedCellarKeys = cellarBefore.keys.toSet();
  for (final key in expectedCellarKeys.difference(errorKeys)) {
    failures.add('$label: tight lifecycle did not attempt .cellar key $key');
  }
  for (final key in errorKeys.difference(expectedCellarKeys)) {
    failures.add('$label: tight lifecycle attempted unknown .cellar key $key');
  }

  final cellarAfter = _fileBytes(storeDir, prefix: '.cellar/');
  final cellarDigestAfter = _treeDigest(cellarAfter);
  if (cellarDigestAfter != cellarDigestBefore ||
      !_sameFileBytes(cellarAfter, cellarBefore)) {
    failures.add(
      '$label: .cellar changed under 1.0.0: digest '
      '$cellarDigestBefore -> $cellarDigestAfter',
    );
  }
  final volumeDir = Directory('${storeDir.path}/.cellar/volumes/$_volumeKey');
  final incarnations = volumeDir.existsSync()
      ? volumeDir.listSync().whereType<Directory>().toList()
      : <Directory>[];
  if (incarnations.length != 1) {
    failures.add(
      '$label: the volume folder has ${incarnations.length} incarnations '
      'after 1.0.0',
    );
  } else {
    for (final entry in _volumeFiles.entries) {
      final file = File('${incarnations.single.path}/data/${entry.key}');
      if (!file.existsSync() ||
          !_sameBytes(file.readAsBytesSync(), entry.value)) {
        failures.add('$label: volume file ${entry.key} changed under 1.0.0');
      }
    }
  }
  // Only objects (and their sidecars) were evicted: no file outside
  // `.cellar/` remains after the tight pass.
  final outsideAfter = _fileBytes(storeDir)
    ..removeWhere(
      (key, _) =>
          key.startsWith('.cellar/') ||
          hidden.contains(key) ||
          hidden.any((name) => key == '$name.meta.json'),
    );
  if (outsideAfter.isNotEmpty) {
    failures.add(
      '$label: files outside .cellar survived the tight pass: '
      '${outsideAfter.keys.toList()..sort()}',
    );
  }

  // The current build opens the store again: every object 1.0.0 did not
  // delete is intact (none: the tight pass evicted every object it read),
  // the volume's files are byte for byte, and its state is unchanged.
  final storeRoot = root.path;
  final cellar = Cellar(
    name: 'app',
    roots: StorageRoots(persistent: storeRoot, purgeable: '$storeRoot-purge'),
  );
  try {
    await cellar.open();
    final after = (await cellar.listKeys('')).toSet();
    if (after.length != hiddenKeys.length || !after.containsAll(hiddenKeys)) {
      failures.add(
        '$label: after 1.0.0 the tight pass evicted every object it can name, '
        'but the current build lists $after, expected $hiddenKeys',
      );
    }
    for (final key in hiddenKeys) {
      final expected = original[key]!;
      final info = await cellar.head(key);
      if (!_sameBytes(await cellar.read(key), expected.bytes) ||
          info?.contentType != expected.contentType ||
          !_sameMeta({...?info?.metadata}, expected.metadata)) {
        failures.add('$label: $key changed under 1.0.0');
      }
    }
    final volume = await cellar.volumes.create(_volumeKey) as VolumeDirectory;
    for (final entry in _volumeFiles.entries) {
      final file = File('${volume.path}/${entry.key}');
      if (!file.existsSync() ||
          !_sameBytes(file.readAsBytesSync(), entry.value)) {
        failures.add(
          '$label: the volume file ${entry.key} did not survive 1.0.0',
        );
      }
    }
    final cellarNow = _fileBytes(storeDir, prefix: '.cellar/');
    if (_treeDigest(cellarNow) != cellarDigestBefore) {
      failures.add(
        '$label: .cellar changed after the current build reopened the store',
      );
    }
    final again = _bytes(20, 13);
    await cellar.write('current/after', again);
    if (!_sameBytes(await cellar.read('current/after'), again)) {
      failures.add('$label: the current build cannot write after 1.0.0');
    }
  } on Object catch (error) {
    failures.add(
      '$label: the current build failed to reopen the store: $error',
    );
  } finally {
    await cellar.dispose();
  }
}

String _slug(String label) => label.replaceAll(RegExp(r'[^a-z0-9]+'), '-');
