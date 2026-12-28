/// The release's own page of cellar 1.0.0, run in a worker beside today's
/// build in this origin. The page is the file `make test-cross-version`
/// built; a run without it skips with the reason. Invoked ONLY by the
/// cross-version web suite.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_schema.dart'
    show databaseVersionOf, indexedDbSchemaVersion;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/real_time.dart';
import '../../harness/step_log.dart';
import '../../harness/timeouts.dart';
import 'old_page_worker.dart';

var _databases = 0;

const int _nineMiB = 9 * 1024 * 1024;

const String _notBuilt =
    'the 1.0.0 page is not built: make test-cross-version builds it, and '
    'CELLAR_OLD_PAGE_JS names it';

/// The text of the built page, or an empty string when the run has none.
Future<String> _builtPage() async {
  final channel = spawnHybridUri('../platform/web/old_page_hybrid.dart');
  final text = await (channel as dynamic).stream.first;
  return text as String;
}

/// Counts the notices of a held store, which say `older build`.
void Function(StorageNotice) _heldNotices(void Function() onHeld) => (notice) {
  if (notice.message.contains('older build')) onHeld();
};

/// A database name no other test uses.
String _nameFor(String label) => 'cellar_old_page_${label}_${_databases++}';

/// Today's cellar over [name], opened the way an app opens it.
Cellar _today(
  String name, {
  required Duration? heldStoreWait,
  void Function(StorageNotice notice)? onNotice,
}) => Cellar(name: name, heldStoreWait: heldStoreWait, onNotice: onNotice);

/// The 1.0.0 page, started on [name] with one object written by 1.0.0.
Future<OldPageWorker> _pageWithOneObject(String page, String name) async {
  final old = OldPageWorker.start(page);
  addTearDown(old.terminate);
  await old.open(name);
  await old.write(
    'kept/one',
    'written by 1.0.0',
    contentType: 'text/plain',
    metadata: {'owner': 'ada'},
  );
  return old;
}

/// Every object of [cellar] as the page reports them: key, size, content type,
/// metadata and last-modified time.
Future<List<Map<String, Object?>>> _objectsOf(Cellar cellar) async => [
  for (final info in await cellar.list(''))
    {
      'key': info.key,
      'size': info.size,
      'contentType': info.contentType,
      'metadata': info.metadata,
      'lastModified': info.lastModified.toUtc().toIso8601String(),
    },
];

/// The version of the database [name], read by an open that changes nothing.
Future<int> _databaseVersion(String name) {
  final done = Completer<int>();
  final request = web.window.indexedDB.open(name);
  request.onsuccess = ((web.Event event) {
    final db = request.result as web.IDBDatabase;
    done.complete(db.version);
    db.close();
  }).toJS;
  request.onerror = ((web.Event event) {
    done.completeError(StateError('the version of $name could not be read'));
  }).toJS;
  return done.future.boundedStep(
    const Duration(seconds: 20),
    'read the version of $name',
  );
}

/// The keys of the rows the old layout of [name] holds.
Future<List<String>> _oldRowKeys(String name) {
  final done = Completer<List<String>>();
  final request = web.window.indexedDB.open(name);
  request.onsuccess = ((web.Event event) {
    final db = request.result as web.IDBDatabase;
    final keys = db
        .transaction('files'.toJS, 'readonly')
        .objectStore('files')
        .getAllKeys();
    keys.onsuccess = ((web.Event event) {
      done.complete([
        for (final key in (keys.result! as JSArray<JSString>).toDart)
          key.toDart,
      ]);
      db.close();
    }).toJS;
  }).toJS;
  request.onerror = ((web.Event event) {
    done.completeError(StateError('$name could not be opened'));
  }).toJS;
  return done.future.boundedStep(
    const Duration(seconds: 20),
    'read the old rows of $name',
  );
}

void registerOldPageTests() {
  group('the 1.0.0 page holds the store', () {
    test('today ends its wait with StoreHeldError; the page keeps working, '
        'closes, and today opens every object of the page', () async {
      final page = await _builtPage();
      if (page.isEmpty) {
        markTestSkipped(_notBuilt);
        return;
      }
      final name = _nameFor('bound');
      final old = await _pageWithOneObject(page, name);

      var notices = 0;
      final cellar = _today(
        name,
        heldStoreWait: const Duration(seconds: 2),
        onNotice: _heldNotices(() => notices++),
      );
      addTearDown(cellar.dispose);

      final started = DateTime.now();
      await expectLater(
        cellar.open().boundedStep(
          const Duration(seconds: 20),
          'today opens the store the 1.0.0 page holds',
        ),
        throwsA(isA<StoreHeldError>()),
        reason: 'today gives up on the held store',
      );
      expect(
        DateTime.now().difference(started),
        greaterThanOrEqualTo(
          const Duration(seconds: 2) - const Duration(milliseconds: 100),
        ),
        reason: 'today waits for its bound first',
      );
      expect(cellar.storeAccess, StoreAccess.heldByOlderBuild);
      expect(notices, 1);

      await old.write(
        'kept/two',
        'written during the hold',
        contentType: 'text/plain',
        metadata: {'owner': 'grace'},
      );
      expect(await old.read('kept/one'), 'written by 1.0.0');
      expect(await old.read('kept/two'), 'written during the hold');
      final objects = await old.list();

      final freed = cellar.storeAccessChanges
          .firstWhere((access) => access == StoreAccess.free)
          .boundedStep(
            const Duration(seconds: 20),
            'today hears the store is free once the 1.0.0 page closes',
          );
      await old.close();
      await freed;

      await cellar.open().boundedStep(
        const Duration(seconds: 20),
        'today opens the store once the 1.0.0 page has closed',
      );
      expect(await _objectsOf(cellar), unorderedEquals(objects));
      expect(utf8.decode(await cellar.read('kept/one')), 'written by 1.0.0');
      expect(
        utf8.decode(await cellar.read('kept/two')),
        'written during the hold',
      );
      expect(notices, 1);
    }, timeout: t(60));

    test('with no bound, today waits until the 1.0.0 page closes', () async {
      final page = await _builtPage();
      if (page.isEmpty) {
        markTestSkipped(_notBuilt);
        return;
      }
      final name = _nameFor('unbounded');
      final old = await _pageWithOneObject(page, name);

      final cellar = _today(name, heldStoreWait: null);
      addTearDown(cellar.dispose);
      var opened = false;
      final opening = cellar.open().then<void>((_) {
        opened = true;
      });

      await givenTime(
        const Duration(milliseconds: 2500),
        stays: 'today is still waiting on the store the 1.0.0 page holds',
      );
      expect(opened, isFalse);
      expect(cellar.storeAccess, StoreAccess.heldByOlderBuild);

      final objects = await old.list();
      await old.close();
      await opening.boundedStep(
        const Duration(seconds: 20),
        'today opens once the 1.0.0 page has closed',
      );
      expect(opened, isTrue);
      expect(await _objectsOf(cellar), unorderedEquals(objects));
    }, timeout: t(60));

    test('a 9 MiB write in the 1.0.0 page ends whole, then the hold goes on '
        'until the page closes', () async {
      final page = await _builtPage();
      if (page.isEmpty) {
        markTestSkipped(_notBuilt);
        return;
      }
      final name = _nameFor('big');
      final old = await _pageWithOneObject(page, name);

      final big = old.startBigWrite('big/one');
      final bigEnded = big.then<void>((_) {});
      final cellar = _today(name, heldStoreWait: null);
      addTearDown(cellar.dispose);
      var opened = false;
      final opening = cellar.open().then<void>((_) {
        opened = true;
      });

      await bigEnded.boundedStep(
        const Duration(seconds: 30),
        'the 1.0.0 page ends its 9 MiB write',
      );
      await givenTime(
        const Duration(milliseconds: 2500),
        stays: 'today is still waiting after the write has ended',
      );
      expect(opened, isFalse);
      expect(cellar.storeAccess, StoreAccess.heldByOlderBuild);

      final objects = await old.list();
      final whole = objects.singleWhere((item) => item['key'] == 'big/one');
      expect(whole['size'], _nineMiB, reason: 'the write ended whole');

      await old.close();
      await opening.boundedStep(
        const Duration(seconds: 20),
        'today opens once the 1.0.0 page has closed',
      );
      expect(opened, isTrue);
      expect((await cellar.read('big/one')).length, _nineMiB);
      expect(await _objectsOf(cellar), unorderedEquals(objects));
    }, timeout: t(60));

    test(
      'after the upgrade, the 1.0.0 page fails with VersionError and changes '
      'nothing; today goes on',
      () async {
        final page = await _builtPage();
        if (page.isEmpty) {
          markTestSkipped(_notBuilt);
          return;
        }
        final name = _nameFor('after');
        final database = '${name}__$defaultBucketName';
        final old = await _pageWithOneObject(page, name);
        await old.close();

        final cellar = _today(name, heldStoreWait: const Duration(seconds: 10));
        addTearDown(cellar.dispose);
        await cellar.open().boundedStep(
          const Duration(seconds: 20),
          'today upgrades the store',
        );
        expect(
          await _databaseVersion(database),
          databaseVersionOf(indexedDbSchemaVersion),
        );
        final before = await _objectsOf(cellar);
        final bytesBefore = utf8.decode(await cellar.read('kept/one'));

        await old.open(name);
        const versionError = TypeMatcher<StateError>();
        await expectLater(
          old.list(),
          throwsA(
            versionError.having(
              (error) => error.message,
              'message',
              contains('is less than the existing version'),
            ),
          ),
          reason: 'the 1.0.0 page fails its first read on the upgraded store',
        );
        await expectLater(
          old.write('kept/late', 'written by 1.0.0 after the upgrade'),
          throwsA(
            versionError.having(
              (error) => error.message,
              'message',
              contains('is less than the existing version'),
            ),
          ),
          reason: 'the 1.0.0 page fails its first write on the upgraded store',
        );
        expect(
          await _databaseVersion(database),
          databaseVersionOf(indexedDbSchemaVersion),
          reason: 'the failed open leaves the version alone',
        );
        expect(await _objectsOf(cellar), before);
        expect(utf8.decode(await cellar.read('kept/one')), bytesBefore);

        await cellar.write(
          'kept/two',
          Uint8List.fromList(utf8.encode('written by today')),
        );
        expect(utf8.decode(await cellar.read('kept/two')), 'written by today');
      },
      timeout: t(60),
    );
  });

  test('objects the 1.0.0 page stored under the names of cellar\'s own '
      'filesystem files are listed, read, moved and deleted by today, and none '
      'is created', () async {
    final page = await _builtPage();
    if (page.isEmpty) {
      markTestSkipped(_notBuilt);
      return;
    }
    final name = _nameFor('reserved');
    final old = OldPageWorker.start(page);
    addTearDown(old.terminate);
    await old.open(name);
    const keys = [
      'd.meta.json/x',
      'm/a.meta.json',
      'm/b.meta.json',
      'w/x.cellar_write.0123456789abc',
      'w/z.cellar_tombstone.1',
    ];
    await old.write('m/b', 'text of m/b');
    for (final key in keys) {
      await old.write(key, 'text of $key', metadata: {'k': 'v'});
    }
    await old.close();
    old.terminate();

    final cellar = _today(name, heldStoreWait: null);
    addTearDown(cellar.dispose);
    await cellar.open();
    expect(await cellar.listKeys(''), unorderedEquals(['m/b', ...keys]));
    for (final key in keys) {
      expect(utf8.decode(await cellar.read(key)), 'text of $key');
      expect((await cellar.head(key))!.metadata, {'k': 'v'}, reason: key);
      await cellar.copy(key, 'copy');
      expect(utf8.decode(await cellar.read('copy')), 'text of $key');
      await expectLater(
        () => cellar.write(key, Uint8List(1)),
        throwsA(isA<InvalidKeyError>()),
        reason: key,
      );
      await expectLater(
        cellar.move('copy', key),
        throwsA(isA<InvalidKeyError>()),
        reason: key,
      );
      await cellar.move(key, 'moved');
      expect(utf8.decode(await cellar.read('moved')), 'text of $key');
      expect(await cellar.exists(key), isFalse, reason: key);
    }
    await cellar.write('m/a', Uint8List(1));

    // A delete, over the rows of the older layout moved at the open.
    final second = OldPageWorker.start(page);
    addTearDown(second.terminate);
    final other = _nameFor('reserved');
    await second.open(other);
    for (final key in keys) {
      await second.write(key, 'text of $key');
    }
    await second.close();
    second.terminate();
    final deleting = _today(other, heldStoreWait: null);
    addTearDown(deleting.dispose);
    await deleting.open();
    for (final key in keys) {
      await deleting.delete(key);
      expect(await deleting.exists(key), isFalse, reason: key);
    }
    expect(await deleting.listKeys(''), isEmpty);
  }, timeout: t(60));

  test('an object whose own metadata uses a name of the 1.0.0 chunk layer has '
      'the bytes the 1.0.0 page answered', () async {
    final page = await _builtPage();
    if (page.isEmpty) {
      markTestSkipped(_notBuilt);
      return;
    }
    final name = _nameFor('chunk_names');
    final old = OldPageWorker.start(page);
    addTearDown(old.terminate);
    await old.open(name);
    const metadata = <String, Map<String, String>>{
      'sizeText': {'totalSize': '12 MB', 'owner': 'ada'},
      'sizeNumber': {'totalSize': '5'},
      'sizeLarger': {'totalSize': '999'},
      'generationText': {'generation': 'v2'},
      'generationNumber': {'generation': '3'},
      'countText': {'chunkCount': 'x'},
    };
    final answers = <String, String?>{};
    for (final MapEntry(:key, value: own) in metadata.entries) {
      await old.write(key, 'text of $key', metadata: own);
      try {
        answers[key] = await old.read(key);
      } on StateError catch (error) {
        expect('$error', contains('CorruptedFileError'), reason: key);
        answers[key] = null;
      }
    }
    expect(answers, {
      'sizeText': 'text of sizeText',
      'sizeNumber': 'text of sizeNumber',
      'sizeLarger': 'text of sizeLarger',
      'generationText': 'text of generationText',
      'generationNumber': null,
      'countText': '',
    });
    await old.close();
    old.terminate();

    // The first open can meet the old rows, the second the moved ones.
    for (var opened = 0; opened < 2; opened++) {
      final cellar = _today(name, heldStoreWait: null);
      addTearDown(cellar.dispose);
      await cellar.open();
      for (final MapEntry(:key, value: text) in answers.entries) {
        if (text == null) {
          await expectLater(
            cellar.read(key),
            throwsA(isA<CorruptedObjectError>()),
            reason: key,
          );
          continue;
        }
        expect(utf8.decode(await cellar.read(key)), text, reason: key);
        expect(
          utf8.decode([
            await for (final piece in cellar.readStream(key)) ...piece,
          ]),
          text,
          reason: key,
        );
        // A range goes by the bytes the chunks hold; where the count is the
        // caller's, by the size, as 1.0.0's did, so it reaches them all.
        expect(
          utf8.decode(await cellar.readRange(key, start: 1, length: 500)),
          'text of $key'.substring(1),
          reason: key,
        );
        await cellar.copy(key, 'copy');
        expect(utf8.decode(await cellar.read('copy')), text, reason: key);
        expect((await cellar.head('copy'))!.size, text.length, reason: key);
        expect((await cellar.head(key))!.metadata, {
          if (key == 'sizeText') 'owner': 'ada',
        }, reason: key);
        // Once the object is moved, its record states its true size.
        while (opened == 1 &&
            key != 'countText' &&
            (await cellar.head(key))!.size != text.length) {
          await clockMovesOn(
            const Duration(milliseconds: 50),
            so: 'the drain moves the object',
          );
        }
      }
      await cellar.dispose();
    }

    // The chunk its own metadata does not count is never moved nor deleted,
    // until the object is written anew.
    final database = '${name}__$defaultBucketName';
    const chunk = 'countText__g0__c0';
    expect(await _oldRowKeys(database), contains(chunk));
    final cellar = _today(name, heldStoreWait: null);
    addTearDown(cellar.dispose);
    await cellar.open();
    await expectLater(
      cellar.replaceMetadata('countText', metadata: {'m': '1'}),
      throwsA(isA<CorruptedObjectError>()),
    );
    expect(await _oldRowKeys(database), contains(chunk));
    final size = (await cellar.head('countText'))!.size;
    final all = await cellar.readRange('countText', start: 0, length: size);
    await cellar.write('countText', all);
    expect(utf8.decode(await cellar.read('countText')), 'text of countText');
    expect(await _oldRowKeys(database), isNot(contains(chunk)));
  }, timeout: t(60));

  test('a keyPrefix that the 1.0.0 page took as it was given finds its objects '
      'in today', () async {
    final page = await _builtPage();
    if (page.isEmpty) {
      markTestSkipped(_notBuilt);
      return;
    }
    for (final prefix in ['slash/', '.dot', 'two//parts']) {
      final name = _nameFor('prefix');
      final old = OldPageWorker.start(page);
      addTearDown(old.terminate);
      await old.open(name, keyPrefix: prefix);
      await old.write('doc', 'under $prefix');
      await old.close();
      old.terminate();

      final cellar = Cellar(name: name, keyPrefix: prefix, heldStoreWait: null);
      addTearDown(cellar.dispose);
      await cellar.open();
      expect(await cellar.listKeys(''), ['doc'], reason: prefix);
      expect(utf8.decode(await cellar.read('doc')), 'under $prefix');
      await cellar.write('new', Uint8List(1));
      await cellar.delete('doc');
      expect(await cellar.listKeys(''), ['new'], reason: prefix);
    }
  }, timeout: t(60));
}
