// Laws of plan A5: a move keeps its time and a key's identity only rises; what
// `checksum` promises for a whole read.

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';
import '../../harness/whole_second_disk.dart';

final DateTime _fixed = DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456);

Uint8List _text(String s) => Uint8List.fromList(s.codeUnits);

void registerFileSystemA5Tests() {
  group('A5 section 1: a move keeps its time; a key\'s identity only rises', () {
    for (final rounding in [false, true]) {
      final disk = rounding ? 'rounding' : 'plain';
      test('(a) a move keeps lastModified on the $disk disk', () async {
        final d = rounding
            ? wholeSecondDisk(_fixed)
            : VolatileFileSystem(now: () => _fixed);
        final store = fileSystemBackendWithSeams('/s', os: d);
        await store.write('k', _text('aaaaaaaa'));
        final before = (await store.head('k'))!.lastModified;
        await store.capabilities.mover!.move('k', 'j');
        expect((await store.head('j'))!.lastModified, before);
      });
    }

    test(
      '(b) two bodies of one rounded time and one size, moved in turn onto one '
      'key, give two etags',
      () async {
        final d = wholeSecondDisk(_fixed);
        final store = fileSystemBackendWithSeams('/s', os: d);
        await store.write('a', _text('aaaa'));
        await store.write('b', _text('bbbb'));
        await store.capabilities.mover!.move('a', 'k');
        final first = (await store.head('k'))!.etag;
        await store.capabilities.mover!.move('b', 'k');
        expect((await store.head('k'))!.etag, isNot(first));
      },
    );

    test('(c) an older body moved over a newer object gives a new etag, and a clear '
        'afterwards keeps the sidecar', () async {
      final d = wholeSecondDisk(_fixed);
      final store = fileSystemBackendWithSeams('/s', os: d);
      await store.write('a', _text('aaaa'));
      await store.write('k', _text('kkkk'), WriteOptions(metadata: {'n': '1'}));
      final before = (await store.head('k'))!.etag;
      await store.capabilities.mover!.move('a', 'k');
      expect((await store.head('k'))!.etag, isNot(before));
      await store.replaceMetadata('k', metadata: const {});
      expect(await d.fileExists('/s/k.meta.json'), isTrue);
    });

    test('ruling 3: clock file lost and set back; a source with no sidecar, '
        'timed at or below what the destination held, moved onto it: the new '
        'etag differs from every etag the key had', () async {
      final clock = [_fixed];
      final d = VolatileFileSystem(now: () => clock[0]);
      final store = fileSystemBackendWithSeams('/s', os: d);
      await store.write('a', _text('aaaa'));
      await store.write('k', _text('kkkk'), WriteOptions(metadata: {'n': '1'}));
      final seen = {(await store.head('k'))!.etag!};
      await d.deleteFile('/s/.cellar/clock');
      clock[0] = clock[0].subtract(const Duration(days: 365));
      await store.capabilities.mover!.move('a', 'k');
      expect(seen, isNot(contains((await store.head('k'))!.etag)));
    });

    test(
      'ruling 3, plain destination: a source timed below a plain destination, '
      'after the clock is lost and set back, gives a new etag',
      () async {
        final clock = [_fixed];
        final d = VolatileFileSystem(now: () => clock[0]);
        final store = fileSystemBackendWithSeams('/s', os: d);
        await store.write('a', _text('aaaa'));
        clock[0] = clock[0].add(const Duration(seconds: 5));
        await store.write('k', _text('kkkk'));
        final seen = {(await store.head('k'))!.etag!};
        await d.deleteFile('/s/.cellar/clock');
        clock[0] = clock[0].subtract(const Duration(days: 365));
        await store.capabilities.mover!.move('a', 'k');
        expect(seen, isNot(contains((await store.head('k'))!.etag)));
      },
    );

    test('(d) an older body moved onto a newer key on the plain disk has a '
        'sidecar', () async {
      final clock = [_fixed];
      final d = VolatileFileSystem(now: () => clock[0]);
      final store = fileSystemBackendWithSeams('/s', os: d);
      await store.write('a', _text('aaaa'));
      clock[0] = clock[0].add(const Duration(seconds: 5));
      await store.write('k', _text('kkkk'));
      await store.capabilities.mover!.move('a', 'k');
      expect(await d.fileExists('/s/k.meta.json'), isTrue);
    });

    test(
      '(b) no two successive states of a key share an etag, over a generated '
      'sequence on a rounding disk with a lost clock',
      () async {
        final clock = [_fixed];
        final d = VolatileFileSystem(
          now: () => clock[0],
          roundTo: Duration.microsecondsPerSecond,
        );
        final store = fileSystemBackendWithSeams('/s', os: d);
        var seed = 5;
        int next(int n) {
          seed = (seed * 1103515245 + 12345) & 0x7fffffff;
          return seed % n;
        }

        await store.write('k', _text('state-0'));
        var content = 'state-0';
        var metadata = <String, String>{};
        var previousState = '';
        var previousEtag = '';
        for (var step = 0; step < 200; step++) {
          clock[0] = clock[0].add(Duration(milliseconds: next(50)));
          if (next(4) == 0) {
            await d.deleteFile('/s/.cellar/clock');
            clock[0] = clock[0].subtract(Duration(seconds: next(20)));
          }
          switch (next(3)) {
            case 0:
              content = 'state-${next(4)}';
              metadata = {'n': '${next(3)}'};
              await store.write(
                'k',
                _text(content),
                WriteOptions(metadata: metadata),
              );
            case 1:
              metadata = {'n': '${next(3)}'};
              await store.replaceMetadata('k', metadata: metadata);
            default:
              await store.write('a', _text('aaaa'));
              await store.capabilities.mover!.move('a', 'k');
              content = 'aaaa';
              metadata = {};
          }
          final state = '$content ${jsonEncode(metadata)}';
          final etag = (await store.head('k'))!.etag!;
          if (state != previousState) {
            expect(etag, isNot(previousEtag), reason: 'step $step');
          }
          previousState = state;
          previousEtag = etag;
        }
      },
    );

    test('(c) with the clock intact, no key repeats an etag over a generated '
        'sequence with deletes: a repeat is the same state', () async {
      final clock = [_fixed];
      final d = VolatileFileSystem(now: () => clock[0]);
      final store = fileSystemBackendWithSeams('/s', os: d);
      var seed = 9;
      int next(int n) {
        seed = (seed * 1103515245 + 12345) & 0x7fffffff;
        return seed % n;
      }

      final seen = <String, String>{};
      // The content and the metadata the key holds, so a state's label names
      // both: two different contents never share a label.
      var content = 'state-0';
      var metadata = <String, String>{};
      for (var step = 0; step < 200; step++) {
        clock[0] = clock[0].add(Duration(milliseconds: 1 + next(50)));
        switch (next(4)) {
          case 0:
            content = 'state-${next(4)}';
            metadata = {'n': '${next(3)}'};
            await store.write(
              'k',
              _text(content),
              WriteOptions(metadata: metadata),
            );
          case 1:
            final wanted = {'n': '${next(3)}'};
            if (await store.head('k') == null) {
              content = 'state-0';
              metadata = {};
              await store.write('k', _text(content));
            }
            metadata = wanted;
            await store.replaceMetadata('k', metadata: metadata);
          case 2:
            content = 'aaaa';
            metadata = {};
            await store.write('a', _text(content));
            await store.capabilities.mover!.move('a', 'k');
          default:
            await store.delete('k');
            continue;
        }
        final state = '$content ${jsonEncode(metadata)}';
        final etag = (await store.head('k'))!.etag!;
        expect(
          seen.putIfAbsent(etag, () => state),
          state,
          reason: 'step $step: etag $etag names two states',
        );
      }
    });

    test('(d) a temp written and moved on the plain disk has a sidecar at its '
        'destination, and none at its source', () async {
      final d = VolatileFileSystem(now: () => _fixed);
      final store = fileSystemBackendWithSeams('/s', os: d);
      await store.write('tmp', _text('tmpt'));
      await store.capabilities.mover!.move('tmp', 'k');
      expect(await d.fileExists('/s/k.meta.json'), isTrue);
      expect(await d.fileExists('/s/tmp.meta.json'), isFalse);
    });

    test('(e) a generated sequence of fills, moves and metadata changes on one key '
        'of a rounding disk: no two states share an etag', () async {
      final d = wholeSecondDisk(_fixed);
      final store = fileSystemBackendWithSeams('/s', os: d);
      final seen = <String, String>{};
      var seed = 7;
      int next(int n) {
        seed = (seed * 1103515245 + 12345) & 0x7fffffff;
        return seed % n;
      }

      await store.write('k', _text('state-0'));
      for (var step = 0; step < 200; step++) {
        final content = 'state-${next(4)}';
        final meta = {'n': '${next(3)}'};
        switch (next(3)) {
          case 0:
            await store.write(
              'k',
              _text(content),
              WriteOptions(metadata: meta),
            );
          case 1:
            await store.replaceMetadata('k', metadata: meta);
          default:
            await store.capabilities.mover!.move('k', 'j');
            await store.capabilities.mover!.move('j', 'k');
        }
        final info = (await store.head('k'))!;
        final state = '$content ${jsonEncode(info.metadata)}';
        expect(
          seen.putIfAbsent(info.etag!, () => state),
          state,
          reason: 'step $step: etag ${info.etag} names two states',
        );
      }
    });
  });

  group('A5 section 2: what checksum promises', () {
    test(
      '(2) a restore with no damage: every read succeeds, with its metadata',
      () async {
        final d = VolatileFileSystem(now: () => _fixed);
        await fileSystemBackendWithSeams(
          '/s',
          os: d,
          checksum: true,
        ).write('k', _text('aaaaaaaa'), WriteOptions(metadata: {'n': '1'}));
        d.remount();
        final read = fileSystemBackendWithSeams(
          '/s',
          os: d,
          checksum: true,
          verifyReads: true,
        );
        expect(String.fromCharCodes(await read.read('k')), 'aaaaaaaa');
        expect((await read.head('k'))!.metadata, {'n': '1'});
      },
    );

    test('(3) a body cut short with its time kept: the read throws', () async {
      final d = VolatileFileSystem(now: () => _fixed);
      await fileSystemBackendWithSeams(
        '/s',
        os: d,
        checksum: true,
      ).write('k', _text('aaaaaaaa'));
      await d.writeFile('/s/k', _text('aaaa'));
      await d.setModified('/s/k', _fixed);
      await expectLater(
        fileSystemBackendWithSeams(
          '/s',
          os: d,
          checksum: true,
          verifyReads: true,
        ).read('k'),
        throwsA(isA<CorruptedObjectError>()),
      );
    });

    test(
      '(4a) an outside writer of another size in a checksum bucket: the read '
      'throws, and a write through the store makes it read',
      () async {
        final d = VolatileFileSystem(now: () => _fixed);
        final store = fileSystemBackendWithSeams('/s', os: d, checksum: true);
        await store.write('k', _text('aaaaaaaa'));
        await d.writeFile('/s/k', _text('bbbbbbbbbbbb'));
        final read = fileSystemBackendWithSeams(
          '/s',
          os: d,
          checksum: true,
          verifyReads: true,
        );
        await expectLater(read.read('k'), throwsA(isA<CorruptedObjectError>()));
        await store.write('k', _text('cccccccccccc'));
        expect(String.fromCharCodes(await read.read('k')), 'cccccccccccc');
      },
    );

    test('(4b) an outside writer of the same size in a checksum bucket: the read throws', () async {
      final d = VolatileFileSystem(now: () => _fixed);
      await fileSystemBackendWithSeams(
        '/s',
        os: d,
        checksum: true,
      ).write('k', _text('aaaaaaaa'));
      await d.writeFile('/s/k', _text('bbbbbbbb'));
      await d.setModified('/s/k', _fixed);
      await expectLater(
        fileSystemBackendWithSeams(
          '/s',
          os: d,
          checksum: true,
          verifyReads: true,
        ).read('k'),
        throwsA(isA<CorruptedObjectError>()),
      );
    });

    test('(7) an object written before checksum was on reads unchecked, restored or not', () async {
      final d = VolatileFileSystem(now: () => _fixed);
      await fileSystemBackendWithSeams(
        '/s',
        os: d,
      ).write('k', _text('aaaaaaaa'));
      final bytes = Uint8List.fromList(await d.readFile('/s/k'));
      bytes[0] = bytes[0] ^ 0x01;
      await d.writeFile('/s/k', bytes);
      await d.setModified('/s/k', _fixed);
      final read = fileSystemBackendWithSeams(
        '/s',
        os: d,
        checksum: true,
        verifyReads: true,
      );
      expect((await read.read('k')).length, 8);
    });

    test('(8) head after a restore reads no body', () async {
      final d = VolatileFileSystem(now: () => _fixed);
      await fileSystemBackendWithSeams(
        '/s',
        os: d,
        checksum: true,
      ).write('k', _text('aaaaaaaa'));
      d.remount();
      final read = fileSystemBackendWithSeams(
        '/s',
        os: d,
        checksum: true,
        verifyReads: true,
      );
      d.resetCounts();
      await read.head('k');
      expect(d.calls['openRead'] ?? 0, 0);
      expect(d.calls['readFileRange'] ?? 0, 0);
    });

    test('(9) a bucket without checksum accepts an outside writer', () async {
      final d = VolatileFileSystem(now: () => _fixed);
      await fileSystemBackendWithSeams(
        '/s',
        os: d,
      ).write('k', _text('aaaaaaaa'));
      await d.writeFile('/s/k', _text('bbbbbbbbbbbb'));
      expect(
        String.fromCharCodes(
          await fileSystemBackendWithSeams('/s', os: d).read('k'),
        ),
        'bbbbbbbbbbbb',
      );
    });

    test('(6) a cut between the sidecar commit and the body rename, times rounded: '
        'every cut reads whole bytes and does not throw', () async {
      for (var at = 1; at <= 200; at++) {
        final run = wholeSecondDisk(_fixed);
        final store = fileSystemBackendWithSeams('/s', os: run, checksum: true);
        await store.write('k', _text('aaaaaaaa'));
        run.failAt(at);
        var completed = true;
        try {
          await store.write('k', _text('bbbbbbbb'));
        } on Object {
          completed = false;
        }
        final read = fileSystemBackendWithSeams(
          '/s',
          os: run.afterKill(),
          checksum: true,
          verifyReads: true,
        );
        final body = String.fromCharCodes(await read.read('k'));
        expect(body, anyOf('aaaaaaaa', 'bbbbbbbb'), reason: 'cut at $at');
        if (completed) break;
      }
    });
  });
}
