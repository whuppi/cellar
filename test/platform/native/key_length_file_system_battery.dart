/// The key length limit on the file system: 320 characters land, and 321 is
/// refused before the disk is called. The disk is the volatile one, so this
/// runs on the VM only.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

String _chars(int n) => 'a' * n;

void registerKeyLengthFileSystemTests() {
  group('a key of at most 320 characters on the file system', () {
    test(
      '320 characters land and 321 is refused before the disk is called',
      () async {
        final disk = VolatileFileSystem();
        final files = StorageScope(
          fileSystemBackendWithSeams('/store', os: disk),
        );
        await files.write(_chars(320), _bytes('x'));
        expect(await files.read(_chars(320)), _bytes('x'));

        final mutations = disk.mutations;
        await expectLater(
          files.write(_chars(321), _bytes('y')),
          throwsA(
            isA<KeyTooLongError>()
                .having((e) => e.length, 'length', 321)
                .having((e) => e.limit, 'limit', 320),
          ),
        );
        expect(disk.mutations, mutations);
      },
    );

    test('a copy of a prefix whose volume target is over the limit moves no '
        'object, though every object target fits', () async {
      final cellar = Cellar.withBackends({
        'main': fileSystemBackendWithSeams('/store', os: VolatileFileSystem()),
      }, defaultBucket: 'main');
      addTearDown(cellar.dispose);
      await cellar.open();
      await cellar.write('src/a', _bytes('a'));
      await cellar.volumes.create('src/${'v' * 310}');

      await expectLater(
        cellar.copyPrefix('src/', '${'y' * 15}/'),
        throwsA(isA<KeyTooLongError>()),
      );
      expect(await cellar.exists('src/a'), isTrue);
      expect(await cellar.exists('${'y' * 15}/a'), isFalse);
    });

    test('a move of a prefix whose volume target is over the limit moves no '
        'object', () async {
      final cellar = Cellar.withBackends({
        'main': fileSystemBackendWithSeams('/store', os: VolatileFileSystem()),
      }, defaultBucket: 'main');
      addTearDown(cellar.dispose);
      await cellar.open();
      await cellar.write('src/a', _bytes('a'));
      await cellar.volumes.create('src/${'v' * 310}');

      await expectLater(
        cellar.movePrefix('src/', '${'y' * 15}/'),
        throwsA(isA<KeyTooLongError>()),
      );
      expect(await cellar.exists('src/a'), isTrue);
    });

    test('a volume created under a key over the limit is refused, and no '
        'folder is made', () async {
      final disk = VolatileFileSystem();
      final cellar = Cellar.withBackends({
        'main': fileSystemBackendWithSeams('/store', os: disk),
      }, defaultBucket: 'main');
      addTearDown(cellar.dispose);
      await cellar.open();
      final mutations = disk.mutations;

      await expectLater(
        cellar.volumes.create('y' * 321),
        throwsA(isA<KeyTooLongError>()),
      );
      expect(disk.mutations, mutations);
    });

    test('a copy of a volume onto a key over the limit is refused and the '
        'source volume stays', () async {
      final cellar = Cellar.withBackends({
        'main': fileSystemBackendWithSeams('/store', os: VolatileFileSystem()),
      }, defaultBucket: 'main');
      addTearDown(cellar.dispose);
      await cellar.open();
      await cellar.volumes.create('src/v');

      await expectLater(
        cellar.volumes.copy('src/v', 'z' * 321),
        throwsA(isA<KeyTooLongError>()),
      );
      expect(await cellar.volumes.list(prefix: 'src/'), ['src/v']);
    });

    test('a move of a volume onto a key over the limit is refused, and the '
        'source volume stays', () async {
      final cellar = Cellar.withBackends({
        'main': fileSystemBackendWithSeams('/store', os: VolatileFileSystem()),
      }, defaultBucket: 'main');
      addTearDown(cellar.dispose);
      await cellar.open();
      await cellar.volumes.create('src/v');

      await expectLater(
        cellar.volumes.move('src/v', 'z' * 321),
        throwsA(isA<KeyTooLongError>()),
      );
      expect(await cellar.volumes.list(prefix: 'src/'), ['src/v']);
    });

    test('an object of 500 characters stored by an older build, straight into '
        'the backend, stays readable through the front API: read, head, listed, '
        'overwritten, metadata replaced, copied and moved to short keys, its '
        'copy onto another long key refused, and deleted', () async {
      final disk = VolatileFileSystem();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      final old = 'o' * 500;
      final other = 'p' * 500;
      await backend.write(old, _bytes('old'));
      await backend.write(other, _bytes('other'));
      final cellar = Cellar.withBackends({
        'main': backend,
      }, defaultBucket: 'main');
      addTearDown(cellar.dispose);
      await cellar.open();

      expect(await cellar.read(old), _bytes('old'));
      expect((await cellar.head(old))!.size, 3);
      expect([
        for (final e in (await cellar.listPage('', limit: 10)).entries) e.key,
      ], containsAll([old, other]));
      await cellar.write(old, _bytes('new'));
      expect(await cellar.read(old), _bytes('new'));
      await cellar.replaceMetadata(old, contentType: 'a/b');
      expect((await cellar.head(old))!.contentType, 'a/b');
      await cellar.copy(old, 'short-copy');
      await cellar.move(old, 'short-moved');
      expect(await cellar.read('short-moved'), _bytes('new'));
      expect(await cellar.exists(old), isFalse);
      // A new key over the limit is refused; the source stays whole. An
      // existing one, like `other`, may be overwritten (the rule of the
      // overwrite): that is not refused.
      await expectLater(
        cellar.copy('short-copy', 'q' * 500),
        throwsA(isA<KeyTooLongError>()),
      );
      expect(await cellar.read('short-copy'), _bytes('new'));
      await cellar.delete(other);
      expect(await cellar.exists(other), isFalse);
    });
  });
}
