/// A volume is named by the names of its key, as an object is: two keys that a
/// folding disk takes for one folder, a key longer than a name, and a key whose
/// volume is in use keep their own volumes, listed and cleared as keys.
library;

import 'dart:io' show FileSystemException, OSError;
import 'dart:typed_data';

import 'package:cellar/backend.dart' show VolumeHost;
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

void registerFileSystemVolumeNamesTests() {
  group('volumes of keys that fold or are long', () {
    late VolatileFileSystem disk;
    late FileSystemBackend backend;
    late VolumeHost host;

    setUp(() {
      disk = VolatileFileSystem(foldsCase: true);
      backend = fileSystemBackendWithSeams('/store', os: disk);
      host = backend.capabilities.volumes!;
    });

    test('aA and aa are two volumes, and keys lists both', () async {
      final a = await host.create('aA') as VolumeDirectory;
      final b = await host.create('aa') as VolumeDirectory;

      expect(b.path, isNot(a.path));
      expect(await host.keys(''), ['aA', 'aa']);
    });

    test(
      'Db/x and db/y are two volumes, and keys gives each its own key',
      () async {
        await host.create('Db/x');
        await host.create('db/y');

        expect(await host.keys(''), ['Db/x', 'db/y']);
      },
    );

    test(
      'a key longer than a name has a volume, and a prefix lists it',
      () async {
        final long = 'a' * 300;
        await host.create(long);
        await host.create('k');

        expect(await host.keys('a'), [long]);
        expect(await host.keys(''), [long, 'k']);
      },
    );

    test(
      'deleting a long key\'s volume removes its piece folders too',
      () async {
        final long = 'a' * 300;
        await host.create(long);

        await host.delete(long);

        expect(await host.keys(''), isEmpty);
        final left = [
          await for (final entry in disk.listFolder(
            '/store/.cellar/volumes',
            recursive: true,
          ))
            entry.path,
        ];
        expect(left, isEmpty, reason: 'no folder of the volume stays');
      },
    );

    test('a prefix lists the keys that fold to one folder, each one', () async {
      await host.create('aA');
      await host.create('aa');

      expect(await host.keys('a'), ['aA', 'aa']);
      expect(await host.keys('aA'), ['aA']);
    });

    test(
      'copy of aA onto aa keeps both volumes, each with its own file',
      () async {
        final a = await host.create('aA') as VolumeDirectory;
        await disk.writeFile('${a.path}/f', _bytes('from aA'));

        await host.copyTo('aA', host, 'aa');

        expect(await host.keys(''), ['aA', 'aa']);
        final b = await host.create('aa') as VolumeDirectory;
        expect(await disk.readFile('${b.path}/f'), _bytes('from aA'));
      },
    );

    test('move of aA onto aa leaves aa and not aA', () async {
      final a = await host.create('aA') as VolumeDirectory;
      await disk.writeFile('${a.path}/f', _bytes('moved'));

      await host.moveTo('aA', host, 'aa');

      expect(await host.keys(''), ['aa']);
      final b = await host.create('aa') as VolumeDirectory;
      expect(await disk.readFile('${b.path}/f'), _bytes('moved'));
    });

    test('clear deletes aA and keeps aa, which is in use', () async {
      await host.create('aA');
      final b = await host.create('aa') as VolumeDirectory;
      final wrapper = b.path.substring(0, b.path.lastIndexOf('/'));
      disk.refuseRename(
        wrapper,
        FileSystemException('in use', wrapper, const OSError('in use', 32)),
      );

      await expectLater(
        backend.capabilities.clearer!.clear(),
        throwsA(isA<VolumeInUseError>()),
      );

      expect(await host.keys(''), ['aa']);
    });
  });
}
