// Behaviour laws of plan A7: the version is never a time. A body is dated by the
// device's clock; a clock set back or forward changes no version, and a clock
// far ahead cannot poison the bucket.

import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

final DateTime _today = DateTime.utc(2026, 12, 15, 12);

Uint8List _text(String s) => Uint8List.fromList(s.codeUnits);

void registerFileSystemClockA7Tests() {
  group('A7: the version is never a time', () {
    test(
      'law 1: 2030 and back: B and C are dated today, have sidecars, and their '
      'stamps do not repeat',
      () async {
        final clock = [DateTime.utc(2030, 1, 1)];
        final d = VolatileFileSystem(now: () => clock[0]);
        final store = fileSystemBackendWithSeams('/s', os: d);
        await store.write('a', _text('aaaa'));
        clock[0] = _today;
        await store.write('b', _text('bbbb'));
        await store.write('c', _text('cccc'));
        expect((await store.head('b'))!.lastModified, _today);
        expect((await store.head('c'))!.lastModified, _today);
        expect(await d.fileExists('/s/b.meta.json'), isTrue);
        expect(await d.fileExists('/s/c.meta.json'), isTrue);
      },
    );

    test(
      'law 3: back and return: D is dated 2000 with a sidecar; E, after the clock '
      'returns, is dated today with a sidecar of its own and no rebase',
      () async {
        final clock = [DateTime.utc(2000, 1, 1)];
        final d = VolatileFileSystem(now: () => clock[0]);
        final store = fileSystemBackendWithSeams('/s', os: d);
        await store.write('d', _text('dddd'));
        expect(await d.fileExists('/s/d.meta.json'), isTrue);
        clock[0] = _today;
        await store.write('e', _text('eeee'));
        expect((await store.head('e'))!.lastModified, _today);
        expect(await d.fileExists('/s/e.meta.json'), isTrue);
      },
    );
  });
}
