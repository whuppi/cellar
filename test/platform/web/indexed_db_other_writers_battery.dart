/// What an IndexedDB store knows of other instances on its database: the
/// count of commits, the order of it among an instance's own commits, and the
/// reserved record that holds it. Invoked ONLY by the web runner.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/cellar.dart' show Lifecycle;
import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/cellar/lifecycle_runner.dart';
import 'package:test/test.dart';

import '../../harness/planted_objects.dart';

var _databases = 0;

const Duration _bound = Duration(seconds: 20);

Uint8List _bytes(int length, [int value = 1]) =>
    Uint8List.fromList(List.filled(length, value));

/// The stored bytes of every object the scope lists, by a fresh walk.
Future<int> _walk(StorageScope scope) async {
  var total = 0;
  String? cursor;
  for (var i = 0; i < 10000; i++) {
    final page = await scope.listPage('', cursor: cursor, limit: 4);
    for (final entry in page.entries) {
      total += entry.storedBytes;
    }
    cursor = page.cursor;
    if (cursor == null) return total;
  }
  fail('a walk did not end');
}

/// Two `IndexedDbBackend`s on one database, as two tabs are.
({IndexedDbBackend a, IndexedDbBackend b}) _twoTabs([String? database]) {
  final name = database ?? 'cellar_other_writers_${_databases++}';
  final a = IndexedDbBackend(databaseName: name, chunkSize: 64);
  final b = IndexedDbBackend(databaseName: name, chunkSize: 64);
  addTearDown(() async {
    await a.dispose();
    await b.dispose();
  });
  return (a: a, b: b);
}

OtherWriters _writers(IndexedDbBackend backend) =>
    backend.capabilities.otherWriters!;

/// Runs the tests of the commit count over IndexedDB.
void runIndexedDbOtherWritersBattery() {
  group('IndexedDbBackend beside another instance', () {
    test('countBytes equals a fresh walk after every change of the other '
        'instance', () async {
      final (:a, :b) = _twoTabs();
      final runner = LifecycleRunner();
      addTearDown(runner.dispose);
      final scopeA = StorageScope(a);
      runner.register(
        'm',
        scopeA,
        const Lifecycle(maxBytes: 1 << 30, runInterval: Duration(days: 30)),
      );
      await scopeA.write('a1', _bytes(100));
      await runner.evaluate('m').timeout(_bound);
      expect(runner.knownBytes('m'), await _walk(scopeA));

      await b.write('b1', _bytes(50));
      expect(await runner.countBytes('m'), await _walk(scopeA));
      await b.write('a1', _bytes(200));
      expect(await runner.countBytes('m'), await _walk(scopeA));
      await b.delete('b1');
      expect(await runner.countBytes('m'), await _walk(scopeA));
      await b.write('c1', _bytes(70));
      await b.deletePrefix('');
      expect(await runner.countBytes('m'), 0);
      expect(await _walk(scopeA), 0);
    });

    test('a walk beside this instance\'s own overwrites ends known', () async {
      final (:a, b: _) = _twoTabs();
      final runner = LifecycleRunner();
      addTearDown(runner.dispose);
      final scope = StorageScope(a);
      runner.register(
        'm',
        scope,
        const Lifecycle(maxBytes: 1 << 30, runInterval: Duration(days: 30)),
      );
      await scope.write('k', _bytes(40));
      await runner.evaluate('m').timeout(_bound);
      await scope.write('k', _bytes(90));
      await scope.write('j', _bytes(10));
      await runner.evaluate('m').timeout(_bound);
      expect(runner.knownBytes('m'), await _walk(scope));
      expect(runner.knownBytes('m'), isNotNull);
    });
  });

  group('the count of commits in IndexedDB', () {
    test(
      'own commits move no mark, however many are in flight or fail',
      () async {
        final (:a, :b) = _twoTabs();
        final writers = _writers(a);
        final raw = a.inner.capabilities.chunkStore!;
        await a.write('seed', _bytes(10));
        final before = await writers.mark();
        final random = Random(7);
        var failed = 0;
        final answers = <int>[];
        Future<void> failing() => raw
            .applyAtomically(
              puts: {
                'dropped': (bytes: _bytes(3), options: const WriteOptions()),
              },
              deletes: const [],
              present: const ['not-there'],
            )
            .then<void>((_) {}, onError: (Object _) => failed++);
        for (var batch = 0; batch < 25; batch++) {
          await Future.wait([
            for (var i = 0; i < 8; i++)
              switch (random.nextInt(4)) {
                0 => failing(),
                1 => a.delete('k${random.nextInt(5)}'),
                _ => a.write('k${random.nextInt(5)}', _bytes(10 + i * 40)),
              },
            // Marks taken while commits are in flight, or have failed.
            writers.mark().then<void>(answers.add),
            writers.mark().then<void>(answers.add),
          ]).timeout(_bound);
        }
        expect(failed, greaterThan(0), reason: 'some commits failed');
        expect(answers, hasLength(50));
        expect(answers.toSet(), {before}, reason: 'no mark moved');
        expect(await writers.mark(), before);

        // The control: a commit of the other instance moves the mark.
        await b.write('other', _bytes(5));
        expect(await writers.mark(), isNot(before));
      },
    );

    test('the state record does not count', () async {
      final (:a, :b) = _twoTabs();
      await a.write('k', _bytes(5));
      final mark = await _writers(a).mark();
      await StorageScope(b).writeState(_bytes(12));
      await StorageScope(b, keyPrefix: 'p').writeState(_bytes(12));
      expect(await _writers(a).mark(), mark);
      await b.write('o', _bytes(1));
      expect(await _writers(a).mark(), isNot(mark));
    });

    test('the record that holds the count is in no listing and hides no other '
        'record, and a wipe keeps it', () async {
      final (:a, :b) = _twoTabs();
      for (var i = 0; i < 5; i++) {
        await a.write('o$i', _bytes(100 + i));
      }
      // The record of the lifecycle runner at the root: its records sort
      // before every object's, as the count's key must not hide.
      await StorageScope(a).writeState(_bytes(40));
      const stateManifest = '.cellar-state__manifest';
      final raw = a.inner;
      final store = raw.capabilities.chunkStore!;

      Future<void> pagesOf(
        Future<ListPage> Function(String? cursor) page,
        List<String> into,
      ) async {
        String? cursor;
        for (var i = 0; i < 100; i++) {
          final got = await page(cursor);
          into.addAll([for (final entry in got.entries) entry.key]);
          cursor = got.cursor;
          if (cursor == null) return;
        }
        fail('a walk did not end');
      }

      Future<void> expectListings() async {
        // The five objects and the state record, as the layer lists them; the
        // scope hides the state record.
        expect(await a.list(''), hasLength(6));
        expect(await StorageScope(a).list(''), hasLength(5));
        // The count's key is the empty string: in no listing of the raw store.
        expect([
          for (final info in await raw.list('')) info.key,
        ], allOf(isNot(contains('')), contains(stateManifest)));
        final paged = <String>[];
        await pagesOf(
          (cursor) => raw.listPage('', cursor: cursor, limit: 3),
          paged,
        );
        expect(paged, allOf(isNot(contains('')), contains(stateManifest)));
        final keys = await store.listKeys('');
        expect(keys, allOf(isNot(contains('')), contains(stateManifest)));
        // A page of keys is never one short: a hidden record costs no slot.
        expect(await store.listKeys('', limit: 2), [keys[0], keys[1]]);
        final listed = <String>[];
        await pagesOf(
          (cursor) => a.listPage('', cursor: cursor, limit: 2),
          listed,
        );
        expect(listed, hasLength(6));
      }

      await expectListings();

      // A chunk record under the state key that no manifest names is garbage
      // like any other, and the sweep, which walks the raw listing, finds it.
      final garbage = a.chunkKeyFor('.cellar-state', 999999999999999, 0);
      await raw.write(garbage, _bytes(8));
      expect(await store.listKeys(''), contains(garbage));
      final stop = DateTime.now().add(_bound);
      while ((await store.listKeys('')).contains(garbage)) {
        if (DateTime.now().isAfter(stop)) fail('the sweep never removed it');
        await a.sweep();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await expectListings();

      final before = await _writers(b).mark();
      await a.deletePrefix('');
      expect(await a.list(''), isEmpty);
      expect(await store.listKeys(''), isEmpty);
      expect(
        await _writers(b).mark(),
        before + 1,
        reason: 'a wipe counts as one commit and never resets the count',
      );
      await a.write('after', _bytes(3));
      expect(await _writers(b).mark(), before + 2);
    });

    test('a store written before the count existed opens and counts from '
        'zero', () async {
      final name = 'cellar_other_writers_old_${_databases++}';
      final planter = IndexedDbBackend(databaseName: name, chunkSize: 64);
      await plantChunkedObject(planter.inner, 'old', _bytes(30));
      await planter.dispose();

      final backend = IndexedDbBackend(databaseName: name, chunkSize: 64);
      addTearDown(backend.dispose);
      expect(await _writers(backend).mark(), 0);
      expect([for (final info in await backend.list('')) info.key], ['old']);
      await backend.write('new', _bytes(5));
      expect(await _writers(backend).mark(), 0);
    });
  });
}
