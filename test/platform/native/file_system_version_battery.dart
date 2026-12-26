// Laws for the etag of a stored object on the filesystem: an etag is what a
// commit stamped, never a file's modification time alone, so a disk that keeps
// whole seconds cannot make two contents one etag.

import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';
import '../../harness/whole_second_disk.dart';

Uint8List _bytes(int i) => Uint8List.fromList('body-${i % 10}'.codeUnits);

Uint8List _text(String s) => Uint8List.fromList(s.codeUnits);

/// The paths of the files under [folder], leaving out the reserved folder.
Future<Set<String>> _files(VolatileFileSystem disk, String folder) async {
  final out = <String>{};
  await for (final entry in disk.listFolder(folder, recursive: true)) {
    if (entry.isFile && !entry.path.contains('/.cellar')) out.add(entry.path);
  }
  return out;
}

void registerFileSystemVersionTests() {
  group('an etag is a commit\'s own stamp, never a file time', () {
    final fixed = DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456);
    late VolatileFileSystem disk;
    late FileSystemBackend fs;

    setUp(() {
      disk = wholeSecondDisk(fixed);
      fs = fileSystemBackendWithSeams('/s', os: disk);
    });

    // ── law 1: an etag is unique per write, metadata change and move ──────

    test('law 1: 50 writes of one key, same size, one time: 50 etags, '
        'no metadata', () async {
      final etags = <String?>{};
      for (var i = 0; i < 50; i++) {
        await fs.write('k', _bytes(i));
        etags.add((await fs.head('k'))!.etag);
      }
      expect(etags, hasLength(50));
    });

    test('law 1: 50 writes of one key, same size, one time: 50 etags, '
        'with metadata', () async {
      final etags = <String?>{};
      for (var i = 0; i < 50; i++) {
        await fs.write('k', _bytes(i), WriteOptions(metadata: {'n': '$i'}));
        etags.add((await fs.head('k'))!.etag);
      }
      expect(etags, hasLength(50));
    });

    test('law 1: 50 writes of one key, same size, one time: 50 etags, '
        'through move', () async {
      final etags = <String?>{};
      for (var i = 0; i < 50; i++) {
        await fs.write('k', _bytes(i));
        etags.add((await fs.head('k'))!.etag);
        await fs.capabilities.mover!.move('k', 'j');
        await fs.capabilities.mover!.move('j', 'k');
      }
      expect(etags, hasLength(50));
    });

    test('law 1: 50 metadata-only changes give 50 etags', () async {
      await fs.write('k', _bytes(0));
      final etags = <String?>{(await fs.head('k'))!.etag};
      for (var i = 1; i <= 50; i++) {
        await fs.replaceMetadata('k', metadata: {'n': '$i'});
        etags.add((await fs.head('k'))!.etag);
      }
      expect(etags, hasLength(51));
    });

    test('law 1: the destination of a move has an etag no earlier version of '
        'the destination had', () async {
      final destination = <String?>{};
      for (var i = 0; i < 50; i++) {
        await fs.write('k', _bytes(i));
        await fs.capabilities.mover!.move('k', 'j');
        destination.add((await fs.head('j'))!.etag);
      }
      expect(destination, hasLength(50));
    });

    // ── law 4: a conditional write on the etag it read ────────────────────

    test('law 4: a second ifMatch write on the etag the first writer read '
        'fails', () async {
      await fs.write('k', _text('aaaaaaaa'));
      final v1 = (await fs.head('k'))!.etag;
      await fs.write('k', _text('bbbbbbbb'), WriteOptions(ifMatch: v1));
      await expectLater(
        fs.write('k', _text('cccccccc'), WriteOptions(ifMatch: v1)),
        throwsA(isA<PreconditionFailedError>()),
      );
    });

    // ── law 5: a body replaced from outside changes its etag ──────────────

    test('law 5: a body replaced behind the store with another size has '
        'another etag', () async {
      await fs.write('k', _text('aaaa'));
      final v1 = (await fs.head('k'))!.etag;
      await disk.writeFile('/s/k', _text('bbbbbbbb'));
      await disk.setModified('/s/k', fixed);
      final after = (await fs.head('k'))!;
      expect(after.size, 8);
      expect(after.etag, isNot(v1));
    });

    test('law 5: a body replaced behind the store with the same size and '
        'another time has another etag', () async {
      await fs.write('k', _text('aaaa'));
      final v1 = (await fs.head('k'))!.etag;
      await disk.writeFile('/s/k', _text('bbbb'));
      await disk.setModified('/s/k', fixed.add(const Duration(seconds: 5)));
      expect((await fs.head('k'))!.etag, isNot(v1));
    });

    test('law 5: two outside replacements of different sizes in one second '
        'have two etags', () async {
      await fs.write('k', _text('aaaa'));
      final v1 = (await fs.head('k'))!.etag;
      await disk.writeFile('/s/k', _text('bbbbbb'));
      await disk.setModified('/s/k', fixed);
      final v2 = (await fs.head('k'))!.etag;
      await disk.writeFile('/s/k', _text('cccccccc'));
      await disk.setModified('/s/k', fixed);
      final v3 = (await fs.head('k'))!.etag;
      expect(v2, isNot(v1));
      expect(v3, isNot(v2));
    });

    // ── law 6: the exact disk keeps the cost where a rounding disk needs it

    // ── law 9: a sidecar of an earlier build has the time form of the etag ─

    test('law 9: a sidecar with no stamp parses and its object has the time '
        'form of the etag, with the size', () async {
      await disk.createFolder('/s');
      await disk.writeFile('/s/k', _text('stored-body'));
      await disk.setModified('/s/k', fixed);
      await disk.writeFile(
        '/s/k.meta.json',
        _text('{"contentType":null,"metadata":{"a":"b"}}'),
      );
      final info = (await fs.head('k'))!;
      expect(info.metadata, {'a': 'b'});
      expect(info.etag, isNot(startsWith('s')));
      expect(info.etag, endsWith('-${info.size.toRadixString(36)}'));
    });

    // ── law 11: a reader leaves no file and sees one etag ─────────────────

    test('law 11: an instance that only reads leaves no file, and its head '
        'sees the etag the writer made', () async {
      final plain = VolatileFileSystem(now: () => fixed);
      final writer = fileSystemBackendWithSeams('/r', os: plain);
      await writer.write('k', _text('readme'));
      final etag = (await writer.head('k'))!.etag;
      final before = await _files(plain, '/r');
      final reader = fileSystemBackendWithSeams('/r', os: plain);
      expect((await reader.head('k'))!.etag, etag);
      expect((await reader.head('k'))!.etag, etag);
      expect(await _files(plain, '/r'), before);
    });

    // ── law 8: a crash in a same-size rewrite never shares an etag ────────

    test('law 8: at every crash point of a same-size rewrite each state reads '
        'one whole body, and no two contents share an etag', () async {
      // A crash at each mutating call of the rewrite, from the first to the
      // last: the cut between the sidecar commit and the body rename is one.
      final contentOf = <String, String>{};
      var crashes = 0;
      for (var at = 1; at <= 200; at++) {
        final run = wholeSecondDisk(fixed);
        final store = fileSystemBackendWithSeams('/s', os: run);
        await store.write(
          'k',
          _text('aaaaaaaa'),
          WriteOptions(metadata: {'n': '1'}),
        );
        run.failAt(at);
        var completed = true;
        try {
          await store.write(
            'k',
            _text('bbbbbbbb'),
            WriteOptions(metadata: {'n': '2'}),
          );
        } on Object {
          completed = false;
          crashes++;
        }
        final reopened = fileSystemBackendWithSeams('/s', os: run.afterKill());
        final info = await reopened.head('k');
        if (info != null) {
          final body = String.fromCharCodes(await reopened.read('k'));
          expect(body, anyOf('aaaaaaaa', 'bbbbbbbb'), reason: 'cut at $at');
          expect(
            contentOf.putIfAbsent(info.etag!, () => body),
            body,
            reason: 'cut at $at: etag ${info.etag} names two contents',
          );
        }
        if (completed) break;
      }
      expect(crashes, greaterThan(0), reason: 'the sweep reached the rewrite');
    });
  });
}
