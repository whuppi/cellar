/// The key length limit on the file system: 320 characters land, and 321 is
/// refused before the disk is called. The disk is the volatile one, so this
/// runs on the VM only.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:cellar/src/backends/file_system/format/file_system_format.dart'
    show formatMarkName;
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
      await cellar.copy('short-copy', other);
      expect(await cellar.read(other), _bytes('new'));
      await cellar.delete(other);
      expect(await cellar.exists(other), isFalse);
    });

    test(
      'a store of plain names from an older build, with a key of 320 capitals '
      'whose escaped path is over the limit of a whole path: the key reads, '
      'lists and deletes, a write of it is refused with the object whole, the '
      'other names are renamed, no mark is written, and a second open is the '
      'same',
      () async {
        // A name on disk holds 255 characters, and the sidecar adds ten, so the
        // key is 240 capitals. Under a bucket of 600 characters, three folders
        // deep, its plain path is 841 and its escaped one (two characters a
        // capital, cut into pieces) is over the 1,023 of the fake disk.
        final base = '/${'b' * 249}/${'c' * 249}/${'d' * 99}';
        final deep = 'A' * 240;
        final disk = VolatileFileSystem();
        await disk.createFolder('/${'b' * 249}');
        await disk.createFolder('/${'b' * 249}/${'c' * 249}');
        await disk.createFolder(base);
        await disk.createFolder('$base/Photos');
        await disk.writeFile('$base/$deep', _bytes('deep'));
        await disk.writeFile(
          '$base/$deep.meta.json',
          _bytes('{"contentType":"text/plain","metadata":{"d":"1"}}'),
        );
        await disk.writeFile('$base/aA', _bytes('upper'));
        await disk.writeFile('$base/Photos/IMG_1.JPG', _bytes('photo'));

        final backend = fileSystemBackendWithSeams(base, os: disk);
        expect(await backend.read(deep), _bytes('deep'));
        expect((await backend.head(deep))!.metadata, {'d': '1'});
        expect(
          [
            for (final info in (await backend.listPage('', limit: 10)).entries)
              info.key,
          ]..sort(),
          ['aA', 'Photos/IMG_1.JPG', deep]..sort(),
        );

        await expectLater(
          backend.write(deep, _bytes('new')),
          throwsA(
            isA<KeyTooLongError>().having((e) => e.limit, 'limit', isNull),
          ),
        );
        expect(await backend.read(deep), _bytes('deep'));
        expect((await backend.head(deep))!.metadata, {'d': '1'});

        expect(await disk.fileExists('$base/a!a'), isTrue);
        expect(await disk.fileExists('$base/aA'), isFalse);
        expect(await disk.fileExists('$base/.cellar/$formatMarkName'), isFalse);

        final again = fileSystemBackendWithSeams(base, os: disk);
        expect(await again.read(deep), _bytes('deep'));
        expect(await again.read('aA'), _bytes('upper'));
        expect(await disk.fileExists('$base/.cellar/$formatMarkName'), isFalse);

        await backend.delete(deep);
        expect(await backend.exists(deep), isFalse);
        expect(await backend.read('aA'), _bytes('upper'));
      },
    );
  });
}
