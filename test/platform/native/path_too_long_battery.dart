/// A path the system refuses as too long: the write is refused with the typed
/// error, nothing stays behind, and a read of the key finds nothing. Each case
/// runs on the real disk and on the fake, which must answer as the real disk
/// does: `dart:io` on a Mac, measured for a path of 1,102 characters, answers
/// `exists` false, `stat` not found, `readAsBytes` and a write with errno 63,
/// a recursive folder create with errno 63 after the folders above the limit
/// are made, and `delete` of a missing file with errno 2.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';
import '../../harness/volatile_file_system.dart';

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

/// The files on [disk], by path: the folders an empty write leaves are not
/// compared, see the comment in the group below.
Future<List<String>> _filesOn(VolatileFileSystem disk) async => [
  for (final entry in await disk.listFolder('/', recursive: true).toList())
    if (entry.isFile) entry.path,
];

/// A path longer than this is not probed: a disk that takes it has no limit
/// worth a test.
const int _probeBound = 8192;

/// The longest path a folder may have on the disk, by asking it, and a key
/// whose folders go over that path.
typedef _DiskLimit = ({int limit, String refused});

/// What the disk refuses, found by asking it. Nested folders of 200 characters
/// are made until one is refused; the length of the last name is then found
/// by bisection. Null when the disk takes a path of [_probeBound] characters.
final _DiskLimit? _diskLimit = _probeDiskLimit();

_DiskLimit? _probeDiskLimit() {
  final probe = Directory.systemTemp.createTempSync('cellar_probe_');
  // Every folder made, in order. A recursive delete cannot reach a path the
  // disk refuses, so they go one at a time, the deepest first.
  final made = <String>[];
  try {
    var path = probe.path;
    while (true) {
      final next = '$path/${'p' * 200}';
      if (next.length >= _probeBound) return null;
      try {
        Directory(next).createSync();
      } on FileSystemException {
        break;
      }
      made.add(next);
      path = next;
    }
    var taken = 0;
    var refused = 200;
    while (refused - taken > 1) {
      final middle = (taken + refused) ~/ 2;
      final name = '$path/${'p' * middle}';
      try {
        Directory(name).createSync();
        made.add(name);
        taken = middle;
      } on FileSystemException {
        refused = middle;
      }
    }
    final limit = taken == 0 ? path.length : path.length + 1 + taken;
    return (limit: limit, refused: _keyOver(limit));
  } finally {
    for (final folder in made.reversed) {
      Directory(folder).deleteSync();
    }
    probe.deleteSync();
  }
}

/// A key whose folders make a path longer than [limit]. Each folder is 241
/// characters, which the backend keeps in one piece, so only the path is over.
String _keyOver(int limit) =>
    List.filled(limit ~/ 242 + 2, 'a' * 241).join('/');

void registerPathTooLongTests() {
  final found = _diskLimit;
  group(
    'a path the system refuses as too long',
    skip: found == null
        ? 'the disk took a path of $_probeBound characters: no limit to test'
        : null,
    () {
      late Directory tempDir;

      setUp(() async {
        tempDir = await makeTempDir('cellar_long_');
      });

      tearDown(() async {
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });

      /// The backend and what it lives on: the real folder under the temp
      /// directory, or the fake disk, which holds the same path limit.
      ({FileSystemBackend backend, Future<List<String>> Function() listing})
      open({required bool real}) {
        if (real) {
          final root = '${tempDir.path}/store';
          return (
            backend: FileSystemBackend(root),
            listing: () async => [
              for (final entity in tempDir.listSync(recursive: true))
                if (entity is File) entity.path.substring(tempDir.path.length),
            ],
          );
        }
        final disk = VolatileFileSystem()..pathLimit = found!.limit;
        return (
          backend: fileSystemBackendWithSeams('/store', os: disk),
          listing: () async => [
            for (final entry
                in await disk.listFolder('/', recursive: true).toList())
              if (entry.isFile) entry.path,
          ],
        );
      }

      for (final real in [true, false]) {
        final disk = real ? 'the real disk' : 'the fake disk';

        test('on $disk, a write of a refused key throws KeyTooLongError with no '
            'limit, and leaves nothing it made', () async {
          final opened = open(real: real);
          await opened.backend.write('neighbour/x', _bytes('kept'));
          final before = await opened.listing();

          await expectLater(
            opened.backend.write(found!.refused, _bytes('x')),
            throwsA(
              isA<KeyTooLongError>().having((e) => e.limit, 'limit', isNull),
            ),
          );
          // The files are compared, not the folders: a refused write may leave
          // empty folders on its path, as any delete does. Removing them here
          // would race another write that is about to fill one, and fail it for
          // no reason of its own. An empty folder is harmless and is never listed.
          expect(await opened.listing(), before);
          expect(await opened.backend.read('neighbour/x'), _bytes('kept'));
        });

        test(
          'on $disk, a read of a refused key answers not there, and a delete '
          'does nothing',
          () async {
            final opened = open(real: real);

            await expectLater(
              opened.backend.read(found!.refused),
              throwsA(isA<ObjectNotFoundError>()),
            );
            expect(await opened.backend.exists(found.refused), isFalse);
            expect(await opened.backend.head(found.refused), isNull);
            await opened.backend.delete(found.refused);
            await expectLater(
              opened.backend.capabilities.materializer!.materialize(
                found.refused,
              ),
              throwsA(isA<ObjectNotFoundError>()),
            );
          },
        );
      }
    },
  );
}

/// 320 capitals under a bucket folder of exactly 250 characters, measured on
/// the fake disk (which takes 1,023 characters for a whole path). Each capital
/// takes two characters on disk (`!a`), so the key is 640 escaped characters,
/// cut into pieces of at most 241 with a marker of two characters on each piece
/// but the last. The object's path is the bucket folder (250 characters, a
/// leading `/` included) and then `/` and the pieces: 243, 245 and 170
/// characters, three separators among them, which is 250 + 1 + 243 + 1 + 245 +
/// 1 + 170 = 911. The sidecar, `.meta.json` (10 characters), goes under the same
/// last piece: 911 + 10 = 921, the longest path the write makes. The body's temp
/// is shorter (its name is 46 characters: the marker and 32 hex). A volume adds
/// its own folders of 35 characters and an engine's file of 60 characters inside.
/// The longest entry is asserted in the object test, and 400 capitals are
/// refused because their path passes 1,023.
void registerCapitalsPathTests() {
  group('320 capitals under a bucket folder of 250 characters', () {
    final capitals = 'A' * 320;
    final base = '/${'b' * 249}';

    test(
      'as an object, with metadata: written, read, listed, copied, moved and '
      'deleted, and the longest path is printed',
      () async {
        final disk = VolatileFileSystem();
        final backend = fileSystemBackendWithSeams(base, os: disk);
        await backend.write(
          capitals,
          _bytes('body'),
          const WriteOptions(contentType: 'a/b', metadata: {'m': '1'}),
        );
        expect(await backend.read(capitals), _bytes('body'));
        final info = await backend.head(capitals);
        expect(info!.contentType, 'a/b');
        expect(info.metadata, {'m': '1'});
        expect(
          [
            for (final e in (await backend.listPage('', limit: 10)).entries)
              e.key,
          ],
          [capitals],
        );
        await backend.copy(capitals, 'copied');
        await backend.capabilities.mover!.move(capitals, 'moved');
        expect(await backend.read('moved'), _bytes('body'));
        expect(await backend.exists(capitals), isFalse);
        await backend.delete('moved');
        await backend.delete('copied');
      },
    );

    test('as a volume, with a file of 60 characters inside: created, listed, '
        'copied, moved and deleted', () async {
      final disk = VolatileFileSystem();
      final backend = fileSystemBackendWithSeams(base, os: disk);
      final host = backend.capabilities.volumes!;
      final volume = await host.create(capitals) as VolumeDirectory;
      final file = '${volume.path}/${'f' * 60}';
      await disk.writeFile(file, _bytes('inside'));
      expect(await disk.readFile(file), _bytes('inside'));
      expect(await host.keys(''), [capitals]);
      await host.copyTo(capitals, host, 'copied');
      await host.moveTo('copied', host, 'moved');
      await host.delete(capitals);
      await host.delete('moved');
      expect(await host.keys(''), isEmpty);
    });

    test('400 capitals straight through the backend: refused with KeyTooLongError, '
        'and nothing is made', () async {
      final disk = VolatileFileSystem();
      final backend = fileSystemBackendWithSeams(base, os: disk);
      // The first write opens the store and makes its own folders: they are
      // in the listing before the refused call.
      await backend.write('neighbour', _bytes('x'));
      final before = await _filesOn(disk);
      await expectLater(
        backend.write('A' * 400, _bytes('x')),
        throwsA(isA<KeyTooLongError>().having((e) => e.limit, 'limit', isNull)),
      );
      expect(await _filesOn(disk), before);
    });
  });
}
