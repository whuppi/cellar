// Laws of plan A8, group 1: every object carries a sidecar with a random rev,
// the etag is that rev, and nothing reads the clock to decide what an object is.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart' hide FileSystemBackend;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

Uint8List _text(String s) => Uint8List.fromList(s.codeUnits);

/// The state of one object: its bytes, content type and metadata. Two states
/// under one etag are a repeat.
Future<String> _stateOf(
  VolatileFileSystem d,
  FileSystemBackend store,
  String key,
) async {
  final info = (await store.head(key))!;
  final bytes = await d.readFile('/s/$key');
  return '${String.fromCharCodes(bytes)}|${info.contentType}|'
      '${jsonEncode(info.metadata)}';
}

void registerFileSystemIdentityTests() {
  final when = DateTime.utc(2026, 12, 16, 12);

  group('A8 group 1: the etag is a random token in the sidecar', () {
    test('L1 the clock is not read: with the clock throwing on every call, '
        'writes, moves, metadata changes, heads, listings, conditional writes '
        'and deletes all succeed', () async {
      final d = VolatileFileSystem(now: () => when);
      final store = fileSystemBackendWithSeams('/s', os: d);
      await store.write('a', _text('aaaa'));
      d.readsClock = () => throw StateError('the clock was read');
      await store.write('a', _text('bbbb'));
      await store.write('b', _text('bbbb'), WriteOptions(metadata: {'n': '1'}));
      await store.replaceMetadata(
        'b',
        contentType: 'text/plain',
        metadata: {'n': '2'},
      );
      await store.capabilities.mover!.move('a', 'c');
      final etag = (await store.head('c'))!.etag;
      await store.write('c', _text('cccc'), WriteOptions(ifMatch: etag));
      await store.listPage('', limit: 10);
      await store.delete('c');
    });

    test(
      'L2 no repeat, ever: a generated run of writes, metadata changes, moves, '
      'deletes and power cuts, with a wall clock that jumps per step, shows no '
      'key one etag for two states',
      () async {
        final random = Random(41);
        final clock = [when];
        var d = VolatileFileSystem(now: () => clock[0]);
        var store = fileSystemBackendWithSeams('/s', os: d);
        final keys = ['k0', 'k1', 'k2'];
        final seen = <String, String>{};
        for (var step = 0; step < 400; step++) {
          clock[0] = DateTime.utc(2000)
              .add(Duration(seconds: random.nextInt(60 * 365 * 24 * 3600)));
          final key = keys[random.nextInt(keys.length)];
          final other = keys[random.nextInt(keys.length)];
          final op = random.nextInt(10);
          if (op < 4) {
            await store.write(
              key,
              _text('s$step-${random.nextInt(5)}'),
              WriteOptions(metadata: {'m': '${random.nextInt(2)}'}),
            );
          } else if (op < 6) {
            if (await store.head(key) != null) {
              await store.replaceMetadata(
                key,
                metadata: {'m': '${random.nextInt(3)}'},
              );
            }
          } else if (op < 8) {
            if (key != other && await store.head(key) != null) {
              await store.capabilities.mover!.move(key, other);
            }
          } else if (op < 9) {
            if (await store.head(key) != null) await store.delete(key);
          } else {
            d = d.afterKill();
            store = fileSystemBackendWithSeams('/s', os: d);
          }
          for (final k in keys) {
            final info = await store.head(k);
            if (info == null) continue;
            final state = await _stateOf(d, store, k);
            expect(
              seen.putIfAbsent(info.etag!, () => state),
              state,
              reason: 'step $step: $k shows etag ${info.etag} for two states',
            );
          }
        }
      },
    );

    test('L3 a new etag at every change: a write, a metadata change, a move, a '
        'delete and a write of the same bytes', () async {
      final d = VolatileFileSystem(now: () => when);
      final store = fileSystemBackendWithSeams('/s', os: d);
      final etags = <String>[];
      Future<void> note(String key) async {
        etags.add((await store.head(key))!.etag!);
      }

      await store.write('a', _text('aaaa'));
      await note('a');
      await store.replaceMetadata('a', metadata: {'n': '1'});
      await note('a');
      await store.capabilities.mover!.move('a', 'b');
      await note('b');
      await store.write('b', _text('aaaa'));
      await note('b');
      await store.delete('b');
      await store.write('b', _text('aaaa'));
      await note('b');
      expect(etags.toSet(), hasLength(etags.length), reason: '$etags');
    });

    test(
      'L4 every object has a sidecar after its first write, bare or not',
      () async {
        final d = VolatileFileSystem(now: () => when);
        final store = fileSystemBackendWithSeams('/s', os: d);
        await store.write('bare', _text('bbbb'));
        expect(await d.fileExists('/s/bare.meta.json'), isTrue);
        await store.write(
          'meta',
          _text('mmmm'),
          WriteOptions(metadata: {'n': '1'}),
        );
        expect(await d.fileExists('/s/meta.meta.json'), isTrue);
      },
    );

    test(
      'L5 a 1.0.0 object, with no sidecar or with one that has no rev, opens '
      'with the weak form and gets a rev at its next write',
      () async {
        final d = VolatileFileSystem(now: () => when);
        final store = fileSystemBackendWithSeams('/s', os: d);
        await d.createFolder('/s');
        await d.writeFile('/s/old', _text('oooo'));
        final weak = (await store.head('old'))!.etag!;
        expect(weak.split('-'), hasLength(3), reason: 'the weak form: $weak');
        await d.writeFile('/s/norev', _text('nnnn'));
        await d.writeFile(
          '/s/norev.meta.json',
          _text('{"contentType":null,"metadata":{}}'),
        );
        final weakNoRev = (await store.head('norev'))!.etag!;
        expect(weakNoRev.split('-'), hasLength(3), reason: weakNoRev);
        await store.write('old', _text('pppp'));
        expect((await store.head('old'))!.etag, startsWith('r'));
        await store.write('norev', _text('qqqq'));
        expect((await store.head('norev'))!.etag, startsWith('r'));
      },
    );

    test(
      'L5b an age stamp keeps the weak etag of every object that has one: no '
      'sidecar, a sidecar with no rev, and a rev of another body',
      () async {
        final clock = [when];
        final d = VolatileFileSystem(now: () => clock[0]);
        final store = fileSystemBackendWithSeams('/s', os: d);
        await store.write(
          'changed',
          _text('cccc'),
          WriteOptions(metadata: {'n': '1'}),
        );
        clock[0] = when.add(const Duration(seconds: 5));
        await d.writeFile('/s/changed', _text('from outside'));
        await d.writeFile('/s/old', _text('oooo'));
        await d.writeFile('/s/norev', _text('nnnn'));
        await d.writeFile(
          '/s/norev.meta.json',
          _text('{"contentType":null,"metadata":{}}'),
        );
        for (final key in ['changed', 'old', 'norev']) {
          clock[0] = clock[0].add(const Duration(seconds: 5));
          final before = (await store.head(key))!;
          expect(before.etag!.split('-'), hasLength(3), reason: key);
          final agedFrom = DateTime.utc(2024, 5, 6);
          await store.capabilities.ageStamps!.stamp(
            key,
            agedFrom: agedFrom,
            ifMatch: before.etag!,
          );
          final after = (await store.head(key))!;
          expect(after.etag, before.etag, reason: key);
          expect(after.agedFrom, agedFrom, reason: key);
          expect(after.lastModified, before.lastModified, reason: key);
          expect(after.metadata, before.metadata, reason: key);
          await store.capabilities.ageStamps!.stamp(
            key,
            agedFrom: when,
            ifMatch: before.etag!,
          );
          expect((await store.head(key))!.etag, before.etag, reason: key);
        }
      },
    );

    test(
      'L6 the body time is the system\'s: nothing sets a file time, a move '
      'keeps it, and after 2030 and back a new object is dated today',
      () async {
        final clock = [DateTime.utc(2030, 1, 1)];
        final d = VolatileFileSystem(now: () => clock[0]);
        final store = fileSystemBackendWithSeams('/s', os: d);
        await store.write('a', _text('aaaa'));
        clock[0] = when;
        d.resetCounts();
        await store.write(
          'b',
          _text('bbbb'),
          WriteOptions(metadata: {'n': '1'}),
        );
        await store.capabilities.mover!.move('b', 'c');
        await store.replaceMetadata('c', metadata: {'n': '2'});
        expect(d.calls['setModified'] ?? 0, 0);
        expect((await store.head('c'))!.lastModified, when);
      },
    );

    test('L7 the crash twin: at every crash point of a replace, the etag read '
        'afterwards is the old one with the old bytes, or differs from the old '
        'one with the new bytes', () async {
      for (var n = 1; n <= 60; n++) {
        final d = VolatileFileSystem(now: () => when);
        final store = fileSystemBackendWithSeams(
          '/s',
          os: d,
          durability: Durability.strict,
        );
        await store.write(
          'k',
          _text('oldd'),
          WriteOptions(metadata: {'n': '1'}),
        );
        final oldEtag = (await store.head('k'))!.etag!;
        d.failAt(n);
        try {
          await store.write(
            'k',
            _text('newn'),
            WriteOptions(metadata: {'n': '2'}),
          );
        } catch (_) {
          // The crash of this point; the disk keeps what it had.
        }
        final cut = d.afterKill();
        final after = fileSystemBackendWithSeams('/s', os: cut);
        final etag = (await after.head('k'))!.etag!;
        final bytes = String.fromCharCodes(await cut.readFile('/s/k'));
        if (bytes == 'oldd') {
          expect(
            etag,
            oldEtag,
            reason: 'crash point $n: old bytes, other etag',
          );
        } else {
          expect(bytes, 'newn', reason: 'crash point $n: neither state');
          expect(
            etag,
            isNot(oldEtag),
            reason: 'crash point $n: old etag, new bytes',
          );
        }
      }
    });
  });
}
