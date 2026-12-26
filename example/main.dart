// cellar showcase — every capability, one file.
//
// The whole tour lives in this one file because pub.dev renders it on the
// package's Example tab; splitting it would hide everything else from
// that page.
//
// Sections, each a function returning `label: value` lines:
//   store      write, read, head, list, copy, deletePrefix
//   stream     writeStream and readRange
//   buckets    lifecycle eviction and clearBucket
//   scope      keyPrefix tenant scoping
//   watch      the changes stream
//   encrypt    sealed objects: a range read, and play while it downloads
//   materialize  a real path for non-Dart code
//   volume     a space an engine rewrites in place
//   backend    a hand-built backend stack
//   errors     typed errors
//
// `test/example/test/example_test.dart` runs this exact showcase and pins
// every line, so each one is proven, not aspirational.
//
// To run it, see example/README.md: it needs `cellar_ciphers` beside `cellar`.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/testing.dart' show MemoryPartStore;
import 'package:cellar_ciphers/cellar_ciphers.dart';

/// Every section of the tour, as `label: value` lines. The example test
/// asserts on these — keep labels stable.
Future<List<String>> runShowcase() async {
  // A throwaway root so the tour cleans up after itself; real tools use
  // Cellar(name:, roots:) or a directory they own.
  final root = Directory.systemTemp.createTempSync('cellar_example_');
  try {
    return [
      ...await storeShowcase('${root.path}/store'),
      ...await streamShowcase('${root.path}/stream'),
      ...await bucketsShowcase('${root.path}/buckets'),
      ...await scopeShowcase('${root.path}/scope'),
      ...await watchShowcase('${root.path}/watch'),
      ...await encryptShowcase('${root.path}/encrypt'),
      ...await materializeShowcase('${root.path}/materialize'),
      ...await volumeShowcase('${root.path}/volume'),
      ...await backendShowcase('${root.path}/backend'),
      ...await errorShowcase('${root.path}/errors'),
    ];
  } finally {
    root.deleteSync(recursive: true);
  }
}

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

// ── store — bytes with a content type and metadata ─────────────────────

Future<List<String>> storeShowcase(String path) async {
  final backends = {'default': FileSystemBackend('$path/default')};
  final cellar = Cellar.withBackends(backends, defaultBucket: 'default');
  await cellar.open();
  await cellar.write(
    'docs/report',
    _bytes('Quarterly numbers'),
    contentType: 'text/plain',
    metadata: {'source': 'export', 'v': '2'},
  );
  final info = await cellar.head('docs/report');
  await cellar.copy('docs/report', 'docs/report_backup');
  final listed = await cellar.list('docs/');
  final copied = utf8.decode(await cellar.read('docs/report_backup'));
  await cellar.deletePrefix('docs/');
  final lines = [
    'store.copied: $copied',
    'store.size: ${info?.size}',
    'store.contentType: ${info?.contentType}',
    'store.metadata: ${info?.metadata['source']}/${info?.metadata['v']}',
    'store.listed: ${(listed.map((o) => o.key).toList()..sort()).join(',')}',
    'store.afterDeletePrefix: ${(await cellar.list('docs/')).length}',
  ];
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  return lines;
}

// ── stream — constant memory, byte ranges ──────────────────────────────

Future<List<String>> streamShowcase(String path) async {
  final backends = {'default': FileSystemBackend('$path/default')};
  final cellar = Cellar.withBackends(backends, defaultBucket: 'default');
  await cellar.open();
  await cellar.writeStream(
    'big/data',
    Stream.value(List<int>.generate(64 * 1024, (i) => i % 251)),
  );
  final slice = await cellar.readRange('big/data', start: 250, length: 4);
  var streamed = 0;
  await for (final chunk in cellar.readStream('big/data')) {
    streamed += chunk.length;
  }
  final lines = [
    'stream.range: $slice',
    'stream.bytes: $streamed',
    'stream.size: ${(await cellar.head('big/data'))?.size}',
  ];
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  return lines;
}

// ── buckets — rules per kind of data ───────────────────────────────────

Future<List<String>> bucketsShowcase(String path) async {
  final backends = {
    'main': FileSystemBackend('$path/main'),
    'cache': FileSystemBackend('$path/cache'),
  };
  final cellar = Cellar.withBackends(
    backends,
    defaultBucket: 'main',
    lifecycles: {
      'cache': const Lifecycle(maxBytes: 1024, runInterval: Duration(hours: 1)),
    },
  );
  await cellar.open();
  await cellar.write('keep/a', _bytes('kept'));
  await cellar.write('junk/a', Uint8List(2048), bucket: 'cache');
  await cellar.runLifecycle();
  final evicted = !await cellar.exists('junk/a', bucket: 'cache');
  await cellar.write('junk/b', _bytes('cleared'), bucket: 'cache');
  await cellar.clearBucket('cache');
  final lines = [
    'buckets.evicted: $evicted',
    'buckets.cleared: ${!await cellar.exists('junk/b', bucket: 'cache')}',
    'buckets.mainSurvives: ${await cellar.exists('keep/a')}',
  ];
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  return lines;
}

// ── scope — one prefix per tenant ──────────────────────────────────────

Future<List<String>> scopeShowcase(String path) async {
  final adaBackends = {'default': FileSystemBackend('$path/default')};
  final ada = Cellar.withBackends(
    adaBackends,
    defaultBucket: 'default',
    keyPrefix: 'user/ada',
  );
  await ada.open();
  await ada.write('photos/cat', _bytes('meow'));
  final scoped = await ada.listKeys('');
  await ada.dispose();
  for (final backend in adaBackends.values) {
    await backend.dispose();
  }

  // The same directory without the prefix sees the key where it rests.
  final wholeBackends = {'default': FileSystemBackend('$path/default')};
  final whole = Cellar.withBackends(wholeBackends, defaultBucket: 'default');
  await whole.open();
  final stored = await whole.listKeys('');
  await whole.dispose();
  for (final backend in wholeBackends.values) {
    await backend.dispose();
  }
  return [
    'scope.scoped: ${scoped.join(',')}',
    'scope.stored: ${stored.join(',')}',
  ];
}

// ── watch — every change this cellar makes, as it lands ────────────────

Future<List<String>> watchShowcase(String path) async {
  final backends = {'default': FileSystemBackend('$path/default')};
  final cellar = Cellar.withBackends(backends, defaultBucket: 'default');
  await cellar.open();
  final events = <CellarChange>[];
  final heard = Completer<void>();
  final subscription = cellar.changes.listen((change) {
    events.add(change);
    if (events.length == 2 && !heard.isCompleted) heard.complete();
  });
  await cellar.write('avatars/ada', _bytes('v1'));
  await cellar.deletePrefix('avatars/');
  await heard.future;
  await subscription.cancel();
  final key = events.whereType<KeyChanged>().first;
  final prefix = events.whereType<PrefixChanged>().first;
  final lines = [
    'watch.events: ${events.length}',
    'watch.key: ${key.key}',
    'watch.keyTouches: ${key.touches('avatars/ada', bucket: cellar.defaultBucket)}',
    'watch.prefix: ${prefix.prefix}',
  ];
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  return lines;
}

// ── encrypt — sealed objects that still stream ─────────────────────────

Future<List<String>> encryptShowcase(String path) async {
  // 32 random bytes, made one time. A real app keeps them in the system's
  // keystore: whoever has them can read the objects, and nobody else can.
  final random = Random.secure();
  final wrappingKey = Uint8List.fromList([
    for (var i = 0; i < 32; i++) random.nextInt(256),
  ]);
  Cellar open(Uint8List key) => Cellar(
    name: 'journal',
    roots: StorageRoots(persistent: '$path/data', purgeable: '$path/cache'),
    encryption: CellarEncryption.withKey(aes256Gcm, key),
  );
  final cellar = open(wrappingKey);
  await cellar.open();

  await cellar.write('diary/today', _bytes('Dear diary'));
  final back = utf8.decode(await cellar.read('diary/today'));
  final diary = (await cellar.head('diary/today'))!;

  // A large object: written from a stream, and any part of it read alone. A
  // range reads the chunk that holds it, 64 KiB here, not the whole object.
  final megabyte = Uint8List.fromList([
    for (var i = 0; i < 1024 * 1024; i++) i % 251,
  ]);
  await cellar.writeStream('video/trip', Stream.value(megabyte));
  final range = await cellar.readRange('video/trip', start: 700000, length: 4);

  // Play while it downloads: each part of the download is an object of its
  // own, so the player reads a part as soon as it is stored. This download
  // sends its last part only after the player has read the first one.
  final firstPartPlayed = Completer<void>();
  Stream<Uint8List> download() async* {
    yield _bytes('beginning, ');
    yield _bytes('middle, ');
    await firstPartPlayed.future;
    yield _bytes('end');
  }

  final played = cellar.changes
      .where((change) => change is KeyChanged && change.key.startsWith('live/'))
      .take(3)
      .asyncMap((change) async {
        final bytes = await cellar.read((change as KeyChanged).key);
        if (!firstPartPlayed.isCompleted) firstPartPlayed.complete();
        return utf8.decode(bytes);
      })
      .join();
  var index = 0;
  await for (final part in download()) {
    await cellar.write('live/${index++}', part);
  }

  final lines = [
    'encrypt.read: $back',
    'encrypt.size: ${diary.size}',
    'encrypt.stored: ${diary.storedBytes}',
    'encrypt.range: $range',
    'encrypt.played: ${await played}',
  ];
  await cellar.dispose();

  // Another key opens nothing.
  final stranger = open(Uint8List(32));
  await stranger.open();
  try {
    await stranger.read('diary/today');
  } on EncryptionKeyRejectedError catch (error) {
    lines.add('encrypt.otherKey: ${error.runtimeType}');
  }
  await stranger.dispose();
  return lines;
}

// ── materialize — a real path for FFI and plugins ──────────────────────

/// The filesystem path of a native handle. A browser hands out a
/// [MaterializedUri], which has no path.
String _fileOf(MaterializedObject handle) => switch (handle) {
  MaterializedFile(:final path) => path,
  MaterializedUri(:final uri) => throw StateError('no file for $uri'),
};

Future<List<String>> materializeShowcase(String path) async {
  final backends = {'default': FileSystemBackend('$path/default')};
  final cellar = Cellar.withBackends(backends, defaultBucket: 'default');
  await cellar.open();
  await cellar.write('models/tiny.bin', _bytes('weights'));
  final handle = await cellar.materialize('models/tiny.bin');
  final file = _fileOf(handle);
  final lines = [
    'materialize.exists: ${File(file).existsSync()}',
    'materialize.contents: ${File(file).readAsStringSync()}',
  ];
  await handle.dispose();
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  return lines;
}

// ── volume — a space an engine rewrites in place ───────────────────────

Future<List<String>> volumeShowcase(String path) async {
  final backends = {'default': FileSystemBackend('$path/default')};
  final cellar = Cellar.withBackends(backends, defaultBucket: 'default');
  await cellar.open();
  final volume = await cellar.volumes.create('profiles/ada');
  final folder = switch (volume) {
    VolumeDirectory(:final path) => path,
    _ => throw UnsupportedError(
      'this example runs on the native file system, where a volume is a folder',
    ),
  };
  // An engine owns what it keeps here; cellar only gives it a place.
  File('$folder/profile.db')
    ..createSync()
    ..writeAsBytesSync([1, 2, 3, 4]);
  final lines = [
    'volume.form: ${volume.runtimeType}',
    'volume.listed: ${(await cellar.volumes.listKeys('')).join(',')}',
    'volume.size: ${await cellar.volumes.size('profiles/ada')}',
    'volume.objects: ${(await cellar.listKeys('')).length}',
  ];
  await cellar.volumes.delete('profiles/ada');
  lines.add('volume.deleted: ${!Directory(folder).existsSync()}');
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  return lines;
}

// ── backend — hand-built stacks ────────────────────────────────────────

Future<List<String>> backendShowcase(String path) async {
  final store = MemoryPartStore(maxValueBytes: 64 * 1024);
  final backend = PartStoreBackend(store: store, partSize: 1024);
  final cellar = Cellar.withBackends(
    {'main': backend},
    defaultBucket: 'main',
    keyPrefix: 'user/alice',
  );
  await cellar.open();
  await cellar.write('blob', Uint8List(3000));
  final lines = [
    'backend.size: ${(await cellar.head('blob'))?.size}',
    'backend.keys: ${(await cellar.listKeys('')).join(',')}',
  ];
  await cellar.dispose();
  await backend.dispose();
  return lines;
}

// ── errors — typed, each one a StorageError ────────────────────────────

Future<List<String>> errorShowcase(String path) async {
  final backends = {'default': FileSystemBackend('$path/default')};
  final cellar = Cellar.withBackends(backends, defaultBucket: 'default');
  await cellar.open();
  var caught = 'none';
  try {
    await cellar.read('missing');
  } on ObjectNotFoundError catch (e) {
    caught = e.runtimeType.toString();
  }
  var rejected = 'none';
  try {
    validateKey('../escape');
  } on InvalidKeyError catch (e) {
    rejected = e.runtimeType.toString();
  }
  await cellar.dispose();
  for (final backend in backends.values) {
    await backend.dispose();
  }
  return ['errors.missing: $caught', 'errors.badKey: $rejected'];
}

Future<void> main() async {
  for (final line in await runShowcase()) {
    stdout.writeln(line);
  }
}
