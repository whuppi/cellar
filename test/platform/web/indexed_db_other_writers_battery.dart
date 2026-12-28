/// What an IndexedDB store knows of other instances on its database: the
/// count of commits, the order of it among an instance's own commits, and the
/// reserved record that holds it. Invoked ONLY by the web suite.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart' show Lifecycle;
import 'package:cellar/src/cellar/lifecycle/lifecycle_runner.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/bytes_by.dart';
import '../../harness/step_log.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

const Duration _bound = Duration(seconds: 20);

Uint8List _bytes(int length, [int value = 1]) => bytesBy(length, (_) => value);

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
({String name, IndexedDbBackend a, IndexedDbBackend b}) _twoTabs([
  String? database,
]) {
  final name = database ?? 'cellar_other_writers_${_databases++}';
  final a = IndexedDbBackend(databaseName: name);
  final b = IndexedDbBackend(databaseName: name);
  addTearDown(() async {
    await a.dispose();
    await b.dispose();
  });
  return (name: name, a: a, b: b);
}

OtherWriters _writers(IndexedDbBackend backend) =>
    backend.capabilities.otherWriters!;

/// Runs the tests of the commit count over IndexedDB.
void runIndexedDbOtherWritersBattery() {
  group('IndexedDbBackend beside another instance', () {
    test('countBytes equals a fresh walk after every change of the other '
        'instance', () async {
      final tabs = _twoTabs();
      final a = tabs.a;
      final b = tabs.b;
      final runner = LifecycleRunner();
      addTearDown(runner.dispose);
      final scopeA = StorageScope(a);
      runner.register(
        'm',
        scopeA,
        const Lifecycle(maxBytes: 1 << 30, runInterval: Duration(days: 30)),
      );
      await scopeA.write('a1', _bytes(100));
      await runner.evaluate('m').boundedStep(_bound, 'the evaluation finishes');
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
      final a = _twoTabs().a;
      final runner = LifecycleRunner();
      addTearDown(runner.dispose);
      final scope = StorageScope(a);
      runner.register(
        'm',
        scope,
        const Lifecycle(maxBytes: 1 << 30, runInterval: Duration(days: 30)),
      );
      await scope.write('k', _bytes(40));
      await runner.evaluate('m').boundedStep(_bound, 'the evaluation finishes');
      await scope.write('k', _bytes(90));
      await scope.write('j', _bytes(10));
      await runner.evaluate('m').boundedStep(_bound, 'the evaluation finishes');
      expect(runner.knownBytes('m'), await _walk(scope));
      expect(runner.knownBytes('m'), isNotNull);
    });
  });

  group('the count of commits in IndexedDB', () {
    test(
      'own commits change no token, however many are in flight or fail',
      () async {
        final tabs = _twoTabs();
        final a = tabs.a;
        final b = tabs.b;
        final writers = _writers(a);
        await a.write('seed', _bytes(10));
        final before = await writers.commitToken();
        final random = Random(7);
        var failed = 0;
        final answers = <int>[];
        Future<void> failing() => a
            .write(
              'seed',
              _bytes(3),
              const WriteOptions(ifMatch: 'r00000000000000000000000000000000'),
            )
            .then<void>((_) {}, onError: (Object _) => failed++);
        for (var batch = 0; batch < 25; batch++) {
          await Future.wait<void>([
            for (var i = 0; i < 8; i++)
              switch (random.nextInt(4)) {
                0 => failing(),
                1 => a.delete('k${random.nextInt(5)}'),
                _ => a.write('k${random.nextInt(5)}', _bytes(10 + i * 40)),
              },
            // Marks taken while commits are in flight, or have failed.
            writers.commitToken().then<void>(answers.add),
            writers.commitToken().then<void>(answers.add),
          ]).boundedStep(_bound, 'every concurrent call finishes');
        }
        expect(failed, greaterThan(0), reason: 'some commits failed');
        expect(answers, hasLength(50));
        expect(answers.toSet(), {before}, reason: 'no token changed');
        expect(await writers.commitToken(), before);

        // The control: a commit of the other instance changes the token.
        await b.write('other', _bytes(5));
        expect(await writers.commitToken(), isNot(before));
      },
    );

    test('the state record does not count', () async {
      final tabs = _twoTabs();
      final a = tabs.a;
      final b = tabs.b;
      await a.write('k', _bytes(5));
      final token = await _writers(a).commitToken();
      await StorageScope(b).writeState(_bytes(12));
      await StorageScope(b, keyPrefix: 'p').writeState(_bytes(12));
      expect(await _writers(a).commitToken(), token);
      await b.write('o', _bytes(1));
      expect(await _writers(a).commitToken(), isNot(token));
    });

    test('the record that holds the count is in no listing and hides no other '
        'record, and a clear keeps it', () async {
      final tabs = _twoTabs();
      final name = tabs.name;
      final a = tabs.a;
      final b = tabs.b;
      for (var i = 0; i < 5; i++) {
        await a.write('o$i', _bytes(100 + i));
      }
      // The record of the lifecycle runner at the root: its key sorts before
      // every object's, as the count's key must not hide.
      await StorageScope(a).writeState(_bytes(40));
      const stateKey = '.cellar-state';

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
        // The count's row lives in the reserved store, and in no listing.
        expect(await rawStringKeys(name, 'objects'), isNot(contains('')));
        expect(await rawStringKeys(name, 'reserved'), contains('commits'));
        expect(await rawObjectKeys(name), contains(stateKey));
        final paged = <String>[];
        await pagesOf(
          (cursor) => a.listPage('', cursor: cursor, limit: 3),
          paged,
        );
        expect(paged, allOf(isNot(contains('')), contains(stateKey)));
        final listed = <String>[];
        await pagesOf(
          (cursor) => a.listPage('', cursor: cursor, limit: 2),
          listed,
        );
        expect(listed, hasLength(6));
        // A page of keys is never one short: a hidden record costs no slot.
        final firstPage = await a.listPage('', limit: 2);
        expect([
          for (final entry in firstPage.entries) entry.key,
        ], listed.take(2).toList());
      }

      await expectListings();

      // A part row under the state key that no record names is garbage like
      // any other, and the sweep, which walks the part rows, finds it.
      // A token the spec lists: 16 lower-case hex digits, as a generation is.
      const orphan = '0123456789abcdef';
      await rawPutPart(name, stateKey, orphan, 0, _bytes(8));
      Future<bool> hasOrphan() async => (await rawPartRows(name))
          .any((row) => row[0] == stateKey && row[1] == orphan && row[2] == 0);
      expect(await hasOrphan(), isTrue);
      await a.capabilities.leftovers!.sweep().boundedStep(
        const Duration(seconds: 20),
        'the sweep removes the garbage',
      );
      expect(await hasOrphan(), isFalse);
      await expectListings();

      final before = await _writers(b).commitToken();
      await a.deletePrefix('');
      expect(await a.list(''), isEmpty);
      expect(await rawObjectKeys(name), isEmpty);
      expect(await rawPartRows(name), isEmpty);
      expect(
        await _writers(b).commitToken(),
        before + 1,
        reason: 'a clear counts as one commit and never resets the count',
      );
      await a.write('after', _bytes(3));
      expect(await _writers(b).commitToken(), before + 2);
    });

    test('a store written before the count existed opens and counts from '
        'zero', () async {
      final name = 'cellar_other_writers_old_${_databases++}';
      await makeOldStore(name);
      await plantOldChunkedObject(name, 'old', _bytes(30));

      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      expect(await backend.exists('absent'), isFalse);
      await waitForOldStoreDrained(name, backend);
      expect(await _writers(backend).commitToken(), 0);
      expect([for (final info in await backend.list('')) info.key], ['old']);
      await backend.write('new', _bytes(5));
      expect(await _writers(backend).commitToken(), 0);
    });
  });
}
