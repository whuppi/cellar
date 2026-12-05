/// A process killed at any mutation of a body write leaves the key with the
/// old object or the new one, whole, and never a write temp in a listing.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart' show WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../harness/kill_points.dart';
import '../../harness/volatile_file_system.dart';

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

final oldBody = bytes('old body, longer than the new one');
final newBody = bytes('new body');

/// The key holds the old body or the new one, whole, and `head` agrees.
Future<void> expectOldOrNew(
  FileSystemBackend fresh,
  String key,
  int killedAt,
) async {
  final read = await fresh.read(key);
  final isOld = _same(read, oldBody);
  final isNew = _same(read, newBody);
  expect(
    isOld || isNew,
    isTrue,
    reason:
        'killed at $killedAt: $key holds ${read.length} bytes '
        '"${String.fromCharCodes(read)}"',
  );
  expect((await fresh.head(key))!.size, read.length);
}

/// The key is absent, or holds the new body whole.
Future<void> expectAbsentOrNew(
  FileSystemBackend fresh,
  String key,
  int killedAt,
) async {
  final info = await fresh.head(key);
  if (info == null) return;
  final read = await fresh.read(key);
  expect(
    _same(read, newBody),
    isTrue,
    reason:
        'killed at $killedAt: $key holds ${read.length} bytes '
        '"${String.fromCharCodes(read)}"',
  );
  expect(info.size, read.length);
}

Future<void> expectNoTempListed(FileSystemBackend fresh) async {
  for (final info in await fresh.list('')) {
    expect(
      info.key,
      isNot(contains(FileSystemBackend.writeTempSuffix)),
      reason: 'a write temp was listed',
    );
  }
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Stream<List<int>> threeChunks() async* {
  yield newBody.sublist(0, 3);
  yield newBody.sublist(3, 6);
  yield newBody.sublist(6);
}

void main() {
  group('write', () {
    test('over an older object', () async {
      await forEveryKillPoint(
        arrange: (b) => b.write('k', oldBody),
        act: (b) => b.write('k', newBody),
        check: (fresh, at) async {
          await expectOldOrNew(fresh, 'k', at);
          await expectNoTempListed(fresh);
        },
      );
    });

    test('of a new key', () async {
      await forEveryKillPoint(
        arrange: (b) => b.write('other', oldBody),
        act: (b) => b.write('k', newBody),
        check: (fresh, at) async {
          await expectAbsentOrNew(fresh, 'k', at);
          await expectNoTempListed(fresh);
        },
      );
    });
  });

  group('writeStream', () {
    test('over an older object', () async {
      await forEveryKillPoint(
        arrange: (b) => b.write('k', oldBody),
        act: (b) => b.writeStream('k', threeChunks()),
        check: (fresh, at) async {
          await expectOldOrNew(fresh, 'k', at);
          await expectNoTempListed(fresh);
        },
      );
    });

    test('of a new key', () async {
      await forEveryKillPoint(
        arrange: (b) => b.write('other', oldBody),
        act: (b) => b.writeStream('k', threeChunks()),
        check: (fresh, at) async {
          await expectAbsentOrNew(fresh, 'k', at);
          await expectNoTempListed(fresh);
        },
      );
    });
  });

  group('a conditional change', () {
    Future<String> versionOf(FileSystemBackend b) async =>
        (await b.head('k'))!.version!;

    test('write over the version it names', () async {
      await forEveryKillPoint(
        arrange: (b) => b.write('k', oldBody),
        act: (b) async =>
            b.write('k', newBody, WriteOptions(ifMatch: await versionOf(b))),
        check: (fresh, at) async {
          await expectOldOrNew(fresh, 'k', at);
          await expectNoTempListed(fresh);
        },
      );
    });

    test('write of a key that is absent', () async {
      await forEveryKillPoint(
        arrange: (b) => b.write('other', oldBody),
        act: (b) => b.write('k', newBody, const WriteOptions(ifAbsent: true)),
        check: (fresh, at) async {
          await expectAbsentOrNew(fresh, 'k', at);
          await expectNoTempListed(fresh);
        },
      );
    });

    test('streamed write over the version it names', () async {
      await forEveryKillPoint(
        arrange: (b) => b.write('k', oldBody),
        act: (b) async => b.writeStream(
          'k',
          threeChunks(),
          WriteOptions(ifMatch: await versionOf(b)),
        ),
        check: (fresh, at) async {
          await expectOldOrNew(fresh, 'k', at);
          await expectNoTempListed(fresh);
        },
      );
    });

    test('delete of the version it names', () async {
      await forEveryKillPoint(
        arrange: (b) =>
            b.write('k', oldBody, const WriteOptions(contentType: 'c/t')),
        act: (b) async => b.delete('k', ifMatch: await versionOf(b)),
        check: (fresh, at) async {
          final info = await fresh.head('k');
          if (info != null) {
            expect(await fresh.read('k'), oldBody, reason: 'killed at $at');
          }
          await expectNoTempListed(fresh);
        },
      );
    });

    test('metadata change of the version it names', () async {
      await forEveryKillPoint(
        arrange: (b) => b.write(
          'k',
          oldBody,
          const WriteOptions(contentType: 'old/type', metadata: {'m': 'old'}),
        ),
        act: (b) async => b.updateMetadata(
          'k',
          contentType: 'new/type',
          metadata: {'m': 'new'},
          ifMatch: await versionOf(b),
        ),
        check: (fresh, at) async {
          final info = (await fresh.head('k'))!;
          expect(
            (info.contentType, info.metadata['m']),
            anyOf(('old/type', 'old'), ('new/type', 'new')),
            reason: 'killed at $at',
          );
          expect(await fresh.read('k'), oldBody);
          await expectNoTempListed(fresh);
        },
      );
    });
  });

  test('two streamed writes of one key started together both complete, '
      'and the key holds one body whole', () async {
    final disk = VolatileFileSystem();
    var names = 0;
    final backend = FileSystemBackend(
      '/store',
      os: disk,
      tempName: () => (names++).toRadixString(16).padLeft(16, '0'),
    );
    final first = StreamController<List<int>>();
    final second = StreamController<List<int>>();
    final writes = Future.wait([
      backend.writeStream('k', first.stream),
      backend.writeStream('k', second.stream),
    ]);
    first.add(bytes('aaaa'));
    second.add(bytes('bbbbbbbb'));
    first.add(bytes('aaaa'));
    await first.close();
    await second.close();
    await writes;

    final read = String.fromCharCodes(await backend.read('k'));
    expect(read, anyOf('aaaaaaaa', 'bbbbbbbb'));
    expect([for (final info in await backend.list('')) info.key], ['k']);
    expect(names, 2);
  });

  group('copy', () {
    test('over an older object', () async {
      await forEveryKillPoint(
        arrange: (b) async {
          await b.write('src', newBody);
          await b.write('dst', oldBody);
        },
        act: (b) => b.copy('src', 'dst'),
        check: (fresh, at) async {
          await expectOldOrNew(fresh, 'dst', at);
          expect(await fresh.read('src'), newBody);
          await expectNoTempListed(fresh);
        },
      );
    });

    test('to a new key', () async {
      await forEveryKillPoint(
        arrange: (b) => b.write('src', newBody),
        act: (b) => b.copy('src', 'dst'),
        check: (fresh, at) async {
          await expectAbsentOrNew(fresh, 'dst', at);
          expect(await fresh.read('src'), newBody);
          await expectNoTempListed(fresh);
        },
      );
    });
  });

  group('copyDatabaseFile', () {
    test('over an older file', () async {
      await forEveryKillPoint(
        arrange: (b) async {
          await b.write('src', newBody);
          await b.write('dst', oldBody);
        },
        act: (b) => b.copyDatabaseFile('src', b, 'dst'),
        check: (fresh, at) async {
          await expectOldOrNew(fresh, 'dst', at);
          expect(await fresh.read('src'), newBody);
          await expectNoTempListed(fresh);
        },
      );
    });

    test('to a new key', () async {
      await forEveryKillPoint(
        arrange: (b) => b.write('src', newBody),
        act: (b) => b.copyDatabaseFile('src', b, 'dst'),
        check: (fresh, at) async {
          await expectAbsentOrNew(fresh, 'dst', at);
          expect(await fresh.read('src'), newBody);
          await expectNoTempListed(fresh);
        },
      );
    });
  });
}
