/// The walk of every stack: once per object, pages that are cuts of the walk,
/// nothing held between entries. No order is promised on a walk or a page, so
/// no law here compares one with an order except `Cellar.list`, which sorts by
/// UTF-16 code unit.
///
/// Each runner passes the stacks it hosts: the VM runner the in-memory and
/// the file system ones, the web suite the in-memory and the IndexedDB ones.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../harness/head_replacing_backend.dart';
import '../harness/step_log.dart';

/// The keys of the chunk layer's hard cases. `a` and `a/b` cannot both be
/// objects, so `a` is kept out of the set; the rest is the report's list.
const _hardCases = [
  'a-1',
  'a-2',
  'a.txt',
  'a/b',
  'aA',
  'a_b',
  'aa',
  'a__x',
  'b',
  'a\u{1F600}',
];

Uint8List _bytes(String key) =>
    Uint8List.fromList([for (final unit in key.codeUnits) unit & 0xFF]);

Future<void> _writeAll(StorageBackend backend, Iterable<String> keys) async {
  for (final key in keys) {
    await backend.write(key, _bytes(key));
  }
}

Future<List<String>> _keysOf(
  StorageBackend backend, {
  String prefix = '',
}) async => [
  for (final entry in await backend.walk(prefix).toList()) entry.key,
];

Future<List<String>> _pagesOf(
  StorageBackend backend, {
  required String prefix,
  required int limit,
}) async {
  final keys = <String>[];
  String? cursor;
  do {
    final page = await backend.listPage(prefix, cursor: cursor, limit: limit);
    keys.addAll([for (final entry in page.entries) entry.key]);
    cursor = page.cursor;
  } while (cursor != null);
  return keys;
}

/// The walk of one stack, named [label]: once per object, pages that are cuts
/// of the walk, and nothing held between entries. [create] builds the stack, a
/// new one for each law.
void runWalkBattery(
  String label,
  StorageBackend Function(String bucket) create,
) {
  group('walk over $label', () {
    test('two full walks of an unchanged store yield the same keys', () async {
      final backend = create('b');
      await _writeAll(backend, _hardCases);
      expect(await _keysOf(backend), unorderedEquals(await _keysOf(backend)));
    });

    test('each object of the hard cases is yielded once, and a prefix '
        'selects its keys', () async {
      final backend = create('b');
      await _writeAll(backend, _hardCases);
      final all = await _keysOf(backend);
      expect(all.toSet(), _hardCases.toSet());
      expect(all, hasLength(_hardCases.length));
      expect(
        (await _keysOf(backend, prefix: 'a')).toSet(),
        _hardCases.where((k) => k.startsWith('a')).toSet(),
      );
      expect((await _keysOf(backend, prefix: 'a-')).toSet(), {'a-1', 'a-2'});
    });

    test(
      'pages of 1, 2, 3 and 1,000 joined cover the walk once each',
      () async {
        final backend = create('b');
        await _writeAll(backend, _hardCases);
        final walked = await _keysOf(backend);
        for (final limit in [1, 2, 3, 1000]) {
          expect(
            await _pagesOf(backend, prefix: '', limit: limit),
            unorderedEquals(walked),
            reason: 'limit $limit',
          );
        }
      },
    );

    test('pausing a walk holds nothing: writes and deletes complete, the '
        'resume lists nothing that is gone', () async {
      final backend = create('b');
      await _writeAll(backend, _hardCases);
      final entries = <String>[];
      final done = Completer<void>();
      final paused = Completer<void>();
      late StreamSubscription<ObjectEntry> sub;
      sub = backend
          .walk('')
          .listen(
            (entry) {
              entries.add(entry.key);
              if (entries.length == 1) {
                sub.pause();
                if (!paused.isCompleted) paused.complete();
              }
            },
            onError: done.completeError,
            onDone: done.complete,
          );
      await paused.future.boundedStep(
        const Duration(seconds: 5),
        'the walk pauses after its first entry',
      );
      await backend.write('new', _bytes('new'));
      await backend.delete('b');
      sub.resume();
      await done.future;
      await sub.cancel();
      // An object removed during the walk may still be listed: its entry
      // describes the object as it was, so only the keys are checked.
      expect(entries.toSet().difference({..._hardCases, 'new'}), isEmpty);
    });

    test('an entry and its info describe one version when a head reads a '
        'replacement, in a page and in a walk', () async {
      final backend = create('b');
      await _writeAll(backend, _hardCases);
      final paged = await HeadReplacingBackend(
        backend,
        (key) => _bytes(key * 3),
      ).listPage('', limit: 1000, withInfo: true);
      final walked = await HeadReplacingBackend(
        backend,
        (key) => _bytes(key * 4),
      ).walk('', withInfo: true).toList();
      for (final entry in [...paged.entries, ...walked]) {
        final info = entry.info;
        if (info == null) continue;
        expect(entry.storedBytes, info.storedBytes, reason: entry.key);
        expect(entry.lastModified, info.lastModified, reason: entry.key);
      }
    });

    group('Cellar.list and listKeys sort by UTF-16 code unit', () {
      test('with a key outside the basic plane', () async {
        final backend = create('b');
        final cellar = Cellar.withBackends({'b': backend}, defaultBucket: 'b');
        await cellar.open();
        await _writeAll(backend, _hardCases);
        final keys = await cellar.listKeys('');
        final infos = await cellar.list('');
        expect(keys, [..._hardCases]..sort((a, b) => a.compareTo(b)));
        expect(infos.map((info) => info.key), keys);
        await cellar.dispose();
      });

      test('with an emoji against U+FF71, which UTF-8 would order the other '
          'way', () async {
        final backend = create('b');
        final cellar = Cellar.withBackends({'b': backend}, defaultBucket: 'b');
        await cellar.open();
        // U+1F600 is the surrogate pair D83D DE00, which sorts before U+FF71
        // in UTF-16 code units; in UTF-8 (code point order) U+FF71 comes
        // first. The list is sorted by code unit, whatever a backend's order.
        const keys = ['a\u{1F600}', 'a\uFF71'];
        await _writeAll(backend, keys);
        final listed = await cellar.listKeys('');
        expect(listed, ['a\u{1F600}', 'a\uFF71']);
        expect(listed, [...keys]..sort((a, b) => a.compareTo(b)));
        final infos = await cellar.list('');
        expect(infos.map((info) => info.key), listed);
        await cellar.dispose();
      });
    });
  });
}
