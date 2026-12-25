/// A power cut at any point of a write, copy or delete leaves every key with
/// an object that was whole, and a call that returned is stored.
///
/// The rules checked over every disk state a cut can leave
/// (`forEveryCrashState`): a key holds the old object whole, the new object
/// whole, or, where there was none before, nothing; never a short, empty or
/// mixed object. Each rule runs at `strict` and at `relaxed`. In a state after
/// a call returned, a written key holds the new object and a deleted key holds
/// nothing at `strict`; at `relaxed` the returned call may have left the old
/// object.
///
/// Every object is written with no content type and no metadata: the
/// sidecar has its own commit step, which these cases do not cover.
library;

import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:test/test.dart';

import '../../harness/kill_points.dart';

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

final oldBody = bytes('old body, longer than the new one');
final newBody = bytes('new body');

Stream<List<int>> threeChunks() async* {
  yield newBody.sublist(0, 3);
  yield newBody.sublist(3, 6);
  yield newBody.sublist(6);
}

/// What [key] holds in [fresh]: its bytes, or null when it is absent.
Future<Uint8List?> held(FileSystemBackend fresh, String key) async {
  if (await fresh.head(key) == null) return null;
  return fresh.read(key);
}

bool same(Uint8List? a, Uint8List? b) {
  if (a == null || b == null) return a == b;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

String describe(Uint8List? body) => body == null
    ? 'nothing'
    : '${body.length} bytes "${String.fromCharCodes(body)}"';

/// [key] holds one of [allowed] (null stands for nothing), and [must] once
/// the call returned.
Future<void> expectHeld(
  FileSystemBackend fresh,
  String key, {
  required List<Uint8List?> allowed,
  required Uint8List? must,
  required bool returned,
}) async {
  final body = await held(fresh, key);
  expect(
    allowed.any((a) => same(a, body)),
    isTrue,
    reason: '$key holds ${describe(body)}, a body that was never written whole',
  );
  if (returned) {
    expect(
      same(body, must),
      isTrue,
      reason:
          'the call returned, and $key holds ${describe(body)} '
          'instead of ${describe(must)}',
    );
  }
}

typedef Write = Future<void> Function(FileSystemBackend b, String key);

final writes = <String, Write>{
  'write': (b, key) => b.write(key, newBody),
  'writeStream': (b, key) => b.writeStream(key, threeChunks()),
  'copy': (b, key) => b.copy('src', key),
};

void registerFileSystemPowerCutTests() {
  for (final level in [Durability.strict, Durability.relaxed]) {
    group('at ${level.name}', () {
      // At relaxed a returned call may have left the old object.
      bool stored(bool returned) => returned && level == Durability.strict;

      for (final MapEntry(key: name, value: act) in writes.entries) {
        group(name, () {
          // Copies read this object; the writes ignore it.
          Future<void> source(FileSystemBackend b) => b.write('src', newBody);

          test('onto a new key in a new folder', () async {
            const key = 'new/folder/k';
            await forEveryCrashState(
              level: level,
              arrange: source,
              act: (b) => act(b, key),
              check: (fresh, returned) => expectHeld(
                fresh,
                key,
                allowed: [null, newBody],
                must: newBody,
                returned: stored(returned),
              ),
            );
          });

          test('onto a new key in an existing folder', () async {
            const key = 'dir/k';
            await forEveryCrashState(
              level: level,
              arrange: (b) async {
                await source(b);
                await b.write('dir/other', oldBody);
              },
              act: (b) => act(b, key),
              check: (fresh, returned) async {
                await expectHeld(
                  fresh,
                  key,
                  allowed: [null, newBody],
                  must: newBody,
                  returned: stored(returned),
                );
                expect(await fresh.read('dir/other'), oldBody);
              },
            );
          });

          test('over an older object', () async {
            const key = 'dir/k';
            await forEveryCrashState(
              level: level,
              arrange: (b) async {
                await source(b);
                await b.write(key, oldBody);
              },
              act: (b) => act(b, key),
              check: (fresh, returned) => expectHeld(
                fresh,
                key,
                allowed: [oldBody, newBody],
                must: newBody,
                returned: stored(returned),
              ),
            );
          });
        });
      }

      group('delete', () {
        test('of an existing object', () async {
          const key = 'dir/k';
          await forEveryCrashState(
            level: level,
            arrange: (b) async {
              await b.write(key, oldBody);
              await b.write('dir/other', oldBody);
            },
            act: (b) => b.delete(key),
            check: (fresh, returned) async {
              await expectHeld(
                fresh,
                key,
                allowed: [oldBody, null],
                must: null,
                returned: stored(returned),
              );
              expect(await fresh.read('dir/other'), oldBody);
            },
          );
        });
      });
    });
  }
}
