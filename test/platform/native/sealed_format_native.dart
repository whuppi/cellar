// vm-only: the stores of sealed objects on a real folder: what one object is on
// disk, and the stores that tool/compat/make_sealed_fixtures.dart writes.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../../../tool/compat/core/pack.dart';
import '../../../tool/compat/make_sealed_fixtures.dart';
import '../../../tool/compat/native/pack_io.dart';
import '../../../tool/compat/sealed/sealed_plan.dart';
import '../../batteries/sealed_fixtures_shared.dart';
import '../../batteries/sealed_on_disk_shared.dart';
import '../../guards/pack_manifest.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';

/// The sidecar of a sealed object.
const String _sidecar =
    '{"v":1,"contentType":"image/jpeg",'
    '"metadata":{"album":"x","cellar.enc.seal":"<seal>"},'
    '"body":{"size":4145,"modified":<time>,"crc32":"<crc>"},"rev":"<rev 32>",'
    '"previous":{"v":1,"contentType":null,"metadata":{},"body":null}}';

/// A stamp drops `previous`, the entry a sidecar keeps for a commit that is cut
/// between its two files: that commit is complete.
String _withoutPrevious(String sidecar) {
  final at = sidecar.indexOf(',"previous":');
  return '${sidecar.substring(0, at)}}';
}

void registerSealedFormatNativeTests() {
  runSealEntryPins();
  runSealedOnDiskBattery(
    'a part store record',
    openSealedParts,
    pinned: sealedPartRecord,
  );

  group('on a real folder', () {
    late Directory root;
    var counter = 0;
    setUp(() async => root = await makeTempDir('sealed_format_'));
    tearDown(() => root.delete(recursive: true));

    String fresh() => '${root.path}/${counter++}';

    runSealedOnDiskBattery(
      'a sidecar',
      () async {
        final folder = fresh();
        final files = FileSystemBackend(folder);
        return (
          store: files,
          record: (String key) => File('$folder/$key.meta.json').readAsString(),
          close: files.dispose,
        );
      },
      pinned: _sidecar,
      stamped: _withoutPrevious,
    );

    for (final stack in sealedNativeStacks) {
      runSealedFixtureBattery('$stack, as the generator writes it', () async {
        final folder = fresh();
        await unpackInto(
          await sealedPack(stack, Directory(fresh())..createSync()),
          folder,
        );
        return openSealedStack(stack, folder).store;
      });
    }

    for (final tag in sealedFixtureTags) {
      for (final stack in sealedNativeStacks) {
        runSealedFixtureBattery('$stack of $tag', () async {
          final folder = fresh();
          final pack = File('${sealedFixturePath(tag, stack)}.cellarpack.gz');
          await unpackInto(pack.readAsBytesSync(), folder);
          return openSealedStack(stack, folder).store;
        });
      }
    }

    test('every committed store of sealed objects is opened here', () {
      const fixtures = 'test/fixtures/compat';
      expect(
        [
          for (final folder in Directory(fixtures).listSync())
            for (final stack in [...sealedNativeStacks, sealedWebStack])
              if (Directory('${folder.path}/$stack').existsSync())
                sealedFixturePath(
                  packPathOf(folder.path, folder: fixtures),
                  stack,
                ),
        ],
        unorderedEquals([
          for (final tag in sealedFixtureTags)
            for (final stack in [...sealedNativeStacks, sealedWebStack])
              sealedFixturePath(tag, stack),
        ]),
        reason: 'sealedFixtureTags names each folder that holds one',
      );
    });

    test('a manifest has the same rows in the same order, whatever the system '
        'puts between the names of a path', () {
      const folder = 'test/fixtures/compat/v9.9.9';
      const packs = [
        'sealed/seed_0.cellarpack.gz',
        'sealed/seed_1.cellarpack.gz',
        'sealedParts/seed_0.cellarpack.gz',
        'webSealed/seed_0.idb.json.gz',
      ];
      Map<String, String> rows(String separator) => packRows(folder, {
        for (final (i, pack) in packs.indexed.toList().reversed)
          '$folder$separator${pack.replaceAll('/', separator)}':
              Uint8List.fromList([i]),
      });
      expect(rows(r'\').keys, packs);
      expect('${rows(r'\').entries.toList()}', '${rows('/').entries.toList()}');
    });

    test('the manifest of each committed folder has the rows this system '
        'reads there', () {
      for (final tag in sealedFixtureTags) {
        final folder = 'test/fixtures/compat/$tag';
        final committed = File('$folder/$manifestName').readAsStringSync();
        final rows = (jsonDecode(committed) as Map)['packs'] as Map;
        expect(
          packHashes(folder).entries.map((row) => '$row'),
          rows.entries.map((row) => '$row'),
        );
        expect(withNewRows(committed, packHashes(folder)), committed);
      }
    }, timeout: t(30));

    test('the generator writes the two files of each stack, and then skips '
        'them', () async {
      final out = fresh();
      expect(await makeSealedFixtures(out), [
        for (final stack in sealedNativeStacks) startsWith('$stack: written, '),
      ]);
      final before = _files(out);
      expect(before.keys, [
        for (final stack in sealedNativeStacks) ...[
          '$stack/seed_0.cellarpack.gz',
          '$stack/seed_0.json',
        ],
      ]);
      for (final MapEntry(key: path, value: bytes) in before.entries) {
        expect(bytes.length, lessThan(64 * 1024), reason: path);
      }
      expect(utf8.decode(before['sealed/seed_0.json']!), sealedPlanRecord());

      expect(await makeSealedFixtures(out), [
        for (final stack in sealedNativeStacks)
          '$stack: already there, skipped',
      ]);
      expect(_files(out), before);
    }, timeout: t(30));

    test('a store with one of its two files fails', () async {
      final out = fresh();
      File('$out/sealed/seed_0.json').createSync(recursive: true);
      await expectLater(makeSealedFixtures(out), throwsStateError);
      expect(_files(out).keys, ['sealed/seed_0.json']);
    }, timeout: t(30));

    test('a folder store holds the body and its sidecar for each object, and '
        'nothing beside them but cellar\'s own', () async {
      final pack = await sealedPack('sealed', Directory(fresh())..createSync());
      final files = [
        for (final entry in decodePack(Uint8List.fromList(gzip.decode(pack))))
          if (!entry.isFolder && !entry.path.startsWith('.cellar')) entry.path,
      ];
      expect(
        files,
        unorderedEquals([
          for (final object in sealedPlan) ...[
            object.key,
            '${object.key}.meta.json',
          ],
        ]),
      );
    }, timeout: t(30));
  });
}

/// The files under [folder], by their path below it, in order.
Map<String, Uint8List> _files(String folder) {
  final files = {
    for (final file in Directory(
      folder,
    ).listSync(recursive: true).whereType<File>())
      packPathOf(file.path, folder: folder): file,
  };
  return {
    for (final path in files.keys.toList()..sort())
      path: files[path]!.readAsBytesSync(),
  };
}
