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
/// Each case runs with objects that have no metadata and with objects that
/// have some, which must then be the metadata of the body the key holds.
///
/// A move that rewrites the metadata, and a stamp of cellar's own names, carry
/// a value that belongs to one key and one body: no state holds a body with
/// the value of another place. A stamp that is durable is stored when it
/// returned, whatever the level.
library;

import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:test/test.dart';

import '../../harness/kill_points.dart';
import '../../harness/timeouts.dart';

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
  required bool metadata,
}) async {
  final body = await held(fresh, key);
  if (body != null) {
    expect(
      (await fresh.head(key))!.metadata,
      optionsOf(body, metadata: metadata).metadata,
      reason: '$key holds ${describe(body)} without its own metadata',
    );
  }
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

/// The options every write of [body] is given.
WriteOptions optionsOf(Uint8List body, {required bool metadata}) =>
    WriteOptions(
      metadata: {if (metadata) 'body': same(body, newBody) ? 'new' : 'old'},
    );

typedef Write = Future<void> Function(
  FileSystemBackend b,
  String key,
  WriteOptions options,
);

final writes = <String, Write>{
  'write': (b, key, options) => b.write(key, newBody, options),
  'writeStream': (b, key, options) =>
      b.writeStream(key, threeChunks(), options),
  'copy': (b, key, options) => b.copy('src', key),
};

/// The name the rewriting calls change, and the metadata of an object that
/// holds one value under it.
const _name = 'cellar.test';
Map<String, String> _named(String value) => {'by': 'the caller', _name: value};

/// What [key] holds in [fresh], as `body / value`, or `nothing`. The caller's
/// own name must be there whenever a body is.
Future<String> _nameHeld(FileSystemBackend fresh, String key) async {
  final body = await held(fresh, key);
  if (body == null) return 'nothing';
  final metadata = (await fresh.head(key))!.metadata;
  expect(metadata, _named(metadata[_name] ?? 'missing'), reason: key);
  return '${String.fromCharCodes(body)} / ${metadata[_name]}';
}

void _registerRewrites(Durability level) {
  final moved = String.fromCharCodes(newBody);
  final replaced = String.fromCharCodes(oldBody);

  for (final (from, to) in [('k', 'l'), ('x/k', 'y/l')]) {
    for (final over in [false, true]) {
      test(
        'a move with a rewrite, $from ${over ? 'over' : 'to'} $to',
        () async {
          final seen = <String>{};
          await forEveryCrashState(
            level: level,
            arrange: (b) async {
              await b.write(
                from,
                newBody,
                WriteOptions(metadata: _named('at k')),
              );
              if (over) {
                await b.write(
                  to,
                  oldBody,
                  WriteOptions(metadata: _named('old')),
                );
              }
            },
            act: (b) => (b.capabilities.mover! as MetadataRewritingMover)
                .moveRewritingMetadata(
                  from,
                  to,
                  (metadata) => {...metadata, _name: 'at l'},
                ),
            check: (fresh, returned) async {
              final state =
                  '${await _nameHeld(fresh, from)}, '
                  '${await _nameHeld(fresh, to)}';
              seen.add(state);
              final before = over ? '$replaced / old' : 'nothing';
              final done = 'nothing, $moved / at l';
              expect(
                state,
                returned && level == Durability.strict
                    ? done
                    : anyOf(
                        '$moved / at k, $before',
                        // Both names of the one body, each with its own value.
                        '$moved / at k, $moved / at l',
                        done,
                      ),
              );
            },
          );
          expect(seen, hasLength(greaterThan(1)), reason: 'before and after');
        },
      );
    }
  }

  for (final durable in [true, false]) {
    test('a stamp of cellar\'s own names, durable: $durable', () async {
      final seen = <String>{};
      var returnedStates = 0;
      await forEveryCrashState(
        level: level,
        arrange: (b) =>
            b.write('dir/k', newBody, WriteOptions(metadata: _named('old'))),
        act: (b) =>
            (b.capabilities.ageStamps! as CellarNamesStamper).stampCellarNames(
              'dir/k',
              (metadata) => {...metadata, _name: 'new'},
              durable: durable,
            ),
        check: (fresh, returned) async {
          final state = await _nameHeld(fresh, 'dir/k');
          seen.add(state);
          if (returned) returnedStates++;
          expect(
            state,
            returned && (durable || level == Durability.strict)
                ? '$moved / new'
                : anyOf('$moved / old', '$moved / new'),
          );
        },
      );
      expect(seen, hasLength(2), reason: 'before and after');
      expect(returnedStates, greaterThan(0));
    });
  }
}

void registerFileSystemPowerCutTests() {
  for (final level in [Durability.strict, Durability.relaxed]) {
    for (final metadata in [false, true]) {
      group('at ${level.name}${metadata ? ' with metadata' : ''}', () {
        final newOptions = optionsOf(newBody, metadata: metadata);
        final oldOptions = optionsOf(oldBody, metadata: metadata);
        // At relaxed a returned call may have left the old object.
        bool stored(bool returned) => returned && level == Durability.strict;

        for (final MapEntry(key: name, value: act) in writes.entries) {
          group(name, () {
            // Copies read this object; the writes ignore it.
            Future<void> source(FileSystemBackend b) =>
                b.write('src', newBody, newOptions);

            test('onto a new key in a new folder', () async {
              const key = 'new/folder/k';
              await forEveryCrashState(
                level: level,
                arrange: source,
                act: (b) => act(b, key, newOptions),
                check: (fresh, returned) => expectHeld(
                  fresh,
                  key,
                  allowed: [null, newBody],
                  must: newBody,
                  returned: stored(returned),
                  metadata: metadata,
                ),
              );
            });

            test('onto a new key in an existing folder', () async {
              const key = 'dir/k';
              await forEveryCrashState(
                level: level,
                arrange: (b) async {
                  await source(b);
                  await b.write('dir/other', oldBody, oldOptions);
                },
                act: (b) => act(b, key, newOptions),
                check: (fresh, returned) async {
                  await expectHeld(
                    fresh,
                    key,
                    allowed: [null, newBody],
                    must: newBody,
                    returned: stored(returned),
                    metadata: metadata,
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
                  await b.write(key, oldBody, oldOptions);
                },
                act: (b) => act(b, key, newOptions),
                check: (fresh, returned) => expectHeld(
                  fresh,
                  key,
                  allowed: [oldBody, newBody],
                  must: newBody,
                  returned: stored(returned),
                  metadata: metadata,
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
                await b.write(key, oldBody, oldOptions);
                await b.write('dir/other', oldBody, oldOptions);
              },
              act: (b) => b.delete(key),
              check: (fresh, returned) async {
                await expectHeld(
                  fresh,
                  key,
                  allowed: [oldBody, null],
                  must: null,
                  returned: stored(returned),
                  metadata: metadata,
                );
                expect(await fresh.read('dir/other'), oldBody);
              },
            );
          });
        });
      }, timeout: metadata ? t(30) : null);
    }
    group('at ${level.name}', () => _registerRewrites(level), timeout: t(30));
  }
}
