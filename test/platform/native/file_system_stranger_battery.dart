/// The stranger test of the reserved-space standard (S2, S4) on the
/// filesystem:
/// files and folders with unknown names inside the reserved folder are
/// skipped whole by every operation, stay byte for byte, and a whole-bucket
/// clear deletes them. Invoked ONLY by the native file-system runner.
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';

Uint8List _bytes(int length, int salt) => Uint8List.fromList([
  for (var i = 0; i < length; i++) (i * 31 + salt) % 251,
]);

String _hex(Random rng, int bytes) => [
  for (var i = 0; i < bytes; i++)
    rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
].join();

void registerFileSystemStrangerTests() {
  test('a clear and an empty prefix delete leave at the root the files that '
      'are not cellar\'s, and nothing it can name', () async {
    const strangers = ['.DS_Store', '.config/x', 'Notes.txt'];
    for (final clears in [true, false]) {
      final temp = await makeTempDir('cellar_left_');
      addTearDown(() => temp.delete(recursive: true));
      final backend = FileSystemBackend(temp.path);
      addTearDown(backend.dispose);
      for (final key in ['a', 'p/b', '.cellar-later']) {
        await backend.write(key, _bytes(10, 1));
      }
      await backend.capabilities.volumes!.create('v');
      for (final stranger in strangers) {
        final file = File('${temp.path}/$stranger');
        file.parent.createSync(recursive: true);
        file.writeAsBytesSync(_bytes(10, 2));
      }
      if (clears) {
        await backend.capabilities.clearer!.clear();
      } else {
        await backend.deletePrefix('');
      }
      expect([
        for (final entry in temp.listSync())
          entry.uri.pathSegments.lastWhere((part) => part.isNotEmpty),
      ], unorderedEquals(['.cellar', '.DS_Store', '.config', 'Notes.txt']));
      expect(await backend.capabilities.volumes!.keys(''), [if (!clears) 'v']);
      for (final stranger in strangers) {
        expect(File('${temp.path}/$stranger').readAsBytesSync(), _bytes(10, 2));
      }
    }
  }, timeout: t(60));

  test('strangers in the reserved folder survive every object operation and '
      'clearBucket, which removes the objects and cellar\'s own reserved files', () async {
    final temp = await makeTempDir('cellar_stranger_');
    addTearDown(() => temp.delete(recursive: true));
    final bucket = Directory('${temp.path}/main')..createSync(recursive: true);
    final reserved = Directory('${bucket.path}/.cellar')
      ..createSync(recursive: true);

    final rng = Random(20261218);
    final fileA = '${_hex(rng, 6)}.bin';
    final bigName = '${_hex(rng, 6)}.large';
    final folder = _hex(rng, 5);
    final child = _hex(rng, 4);
    final deep = _hex(rng, 4);
    final leaf = _hex(rng, 4);
    final strangers = <String, Uint8List>{
      fileA: _bytes(128, 1),
      '$folder/$child': _bytes(64, 2),
      '$folder/$deep/$leaf': _bytes(33, 3),
      bigName: _bytes(1024 * 1024, 4),
    };
    final folders = {folder, '$folder/$deep'};
    for (final entry in strangers.entries) {
      final file = File('${reserved.path}/${entry.key}');
      file.parent.createSync(recursive: true);
      file.writeAsBytesSync(entry.value);
    }

    Future<void> expectStrangersIntact() async {
      for (final entry in strangers.entries) {
        final file = File('${reserved.path}/${entry.key}');
        expect(file.existsSync(), isTrue, reason: '${entry.key} is gone');
        expect(
          file.readAsBytesSync(),
          entry.value,
          reason: '${entry.key} changed',
        );
      }
      for (final folderPath in folders) {
        expect(
          Directory('${reserved.path}/$folderPath').existsSync(),
          isTrue,
          reason: '$folderPath is gone',
        );
      }
    }

    final backend = FileSystemBackend(bucket.path);
    addTearDown(backend.dispose);
    final cellar = Cellar.withBackends(
      {'main': backend},
      defaultBucket: 'main',
      lifecycles: {
        'main': const Lifecycle(maxBytes: 25, runInterval: Duration(days: 30)),
      },
    );
    await cellar.open();
    addTearDown(cellar.dispose);

    await cellar.write('keep', _bytes(10, 5));
    await cellar.write('p/a', _bytes(10, 6));

    // Listing and walking show the objects only.
    expect((await cellar.listKeys(''))..sort(), ['keep', 'p/a']);
    expect([for (final info in await cellar.list('')) info.key]..sort(), [
      'keep',
      'p/a',
    ]);
    expect([await for (final entry in cellar.walk('')) entry.key]..sort(), [
      'keep',
      'p/a',
    ]);

    // Counting stored bytes leaves the large stranger out.
    expect(await cellar.storedBytes(), 20);
    expect(await cellar.storedBytes(prefix: ''), 20);

    // A small size limit counts no stranger: the two objects stay.
    await cellar.runLifecycle();
    expect((await cellar.listKeys(''))..sort(), ['keep', 'p/a']);
    expect(await cellar.storedBytes(), 20);
    await expectStrangersIntact();

    // A prefix delete and an empty-prefix delete touch objects only.
    await cellar.deletePrefix('p/');
    expect(await cellar.listKeys(''), ['keep']);
    expect(await cellar.storedBytes(), 10);
    await expectStrangersIntact();

    await cellar.deletePrefix('');
    expect(await cellar.listKeys(''), isEmpty);
    expect(await cellar.storedBytes(), 0);
    await expectStrangersIntact();

    await backend.capabilities.leftovers!.sweep();
    await expectStrangersIntact();

    // The explicit clear of the whole bucket removes the objects and the whole
    // reserved space, strangers included, except the lock files and the owners
    // folder that live instances hold. The commit counter is kept: a clear
    // raises it, so no instance reads an older count again.
    await cellar.clearBucket('main');
    await expectLater(cellar.listKeys(''), completion(isEmpty));
    for (final entry in strangers.entries) {
      expect(
        File('${reserved.path}/${entry.key}').existsSync(),
        isFalse,
        reason: '${entry.key} survived clearBucket',
      );
    }
    for (final folderPath in folders) {
      expect(
        Directory('${reserved.path}/$folderPath').existsSync(),
        isFalse,
        reason: '$folderPath survived clearBucket',
      );
    }
    expect(
      File('${reserved.path}/clock').existsSync(),
      isTrue,
      reason: 'the commit counter was removed by clearBucket',
    );
    expect(
      Directory('${reserved.path}/locks').existsSync(),
      isTrue,
      reason: 'the lock files were removed by clearBucket',
    );
  }, timeout: t(60));
}
