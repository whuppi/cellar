/// A mark a later build wrote is kept byte for byte through a write and a
/// clear that a power cut stops at any mutation, under both durability levels.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/contract/durability.dart';
import 'package:test/test.dart';

import '../../harness/kill_points.dart';

const _mark = '/store/.cellar/format';
const _injected = '{"v":2,"born":2,"minor":1}';

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

void registerFileSystemClearCrashTests() {
  for (final level in [Durability.strict, Durability.relaxed]) {
    group('a later build\'s mark under a power cut, ${level.name}', () {
      Future<void> injectMark(dynamic disk) async {
        await disk.createFolder('/store/.cellar');
        await disk.writeFile(_mark, _bytes(_injected));
      }

      test(
        'a clear cut at every mutation keeps the mark byte for byte',
        () async {
          await forEveryCrashState(
            level: level,
            arrange: (backend) async {
              await backend.capabilities.otherWriters!.commitToken();
            },
            arrangeOnDisk: injectMark,
            act: (backend) => backend.capabilities.clearer!.clear(),
            oneOff: true,
            check: (fresh, returned) async {
              await fresh.capabilities.otherWriters!.commitToken();
            },
            checkDisk: (state, returned) async {
              expect(
                utf8.decode(await state.readFile(_mark)),
                _injected,
                reason: 'the mark changed; returned: $returned',
              );
            },
          );
        },
      );

      test(
        'a write cut at every mutation keeps the mark byte for byte',
        () async {
          await forEveryCrashState(
            level: level,
            arrange: (backend) async {
              await backend.capabilities.otherWriters!.commitToken();
            },
            arrangeOnDisk: injectMark,
            act: (backend) => backend.write('b', _bytes('two')),
            // Under relaxed the full set of crash states is over the cap, so
            // each unflushed unit is checked alone, as the crash model allows.
            oneOff: level == Durability.relaxed,
            check: (fresh, returned) async {
              await fresh.capabilities.otherWriters!.commitToken();
            },
            checkDisk: (state, returned) async {
              expect(
                utf8.decode(await state.readFile(_mark)),
                _injected,
                reason: 'the mark changed; returned: $returned',
              );
            },
          );
        },
      );
    });
  }
}
