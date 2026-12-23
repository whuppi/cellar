/// The store access of `IndexedDbBackend` when an older build holds the
/// database: the state, the wait and the notice of an open that is blocked.
/// Invoked ONLY by the web suite.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_opening.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/fake_encryptor.dart';
import '../../harness/real_time.dart';
import '../../harness/timeouts.dart';
import '../../harness/step_log.dart';
import '../../fixtures/stores/indexed_db/format_1/at_1.0.0/fixture.dart'
    show defaultStackStore;
import 'indexed_db_fixture_loader.dart';
import 'new_tab_stand_in.dart';
import 'old_tab_stand_in.dart';

var _databases = 0;

/// The notice of a held store, passed on to [onHeld]. The store also sends
/// other notices, such as the one of an upgrade from the 1.0.0 layout, which a
/// test of holds must not count.
void Function(String) heldNotice(void Function() onHeld) => (String message) {
  if (message.contains('older build')) onHeld();
};

/// Counts the `open` requests the page sends for [databaseName] until the
/// returned restore runs.
void Function() _countOpens(String databaseName, void Function() onOpen) {
  final factory = web.window.indexedDB as JSObject;
  final original = factory.getProperty<JSFunction>('open'.toJS);
  factory.setProperty(
    'open'.toJS,
    ((JSAny? name, JSAny? version) {
      if ((name as JSString?)?.toDart == databaseName) onOpen();
      final args = [factory, name, if (version != null) version];
      return (original as JSObject).callMethodVarArgs<JSAny?>(
        'call'.toJS,
        args,
      );
    }).toJS,
  );
  return () => factory.setProperty('open'.toJS, original);
}

/// Makes [name] at version 1 with one store that is not cellar's: a database
/// no cellar build made, or one whose 1.0.0 layout was never written.
Future<void> _plantForeignDatabase(String name) async {
  final done = Completer<void>();
  final request = web.window.indexedDB.open(name, 1);
  request.onupgradeneeded = ((web.Event _) {
    (request.result as web.IDBDatabase).createObjectStore('other');
  }).toJS;
  request.onsuccess = ((web.Event _) {
    (request.result as web.IDBDatabase).close();
    if (!done.isCompleted) done.complete();
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) done.completeError(StateError('plant failed'));
  }).toJS;
  await done.future;
}

/// Registers the old-tab tests of `IndexedDbBackend`.
void runIndexedDbOldTabBattery() {
  group('old tab: store access of IndexedDbBackend', () {
    tearDown(resetStoreAccessForTests);

    test('a store nobody holds reports free through its capability', () async {
      final name = 'cellar_old_tab_access_${_databases++}';
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      final reporter = backend.capabilities.storeAccess;
      expect(reporter, isNotNull);
      expect(reporter!.access, StoreAccess.free);
    });

    test(
      'a store held past a second is reported held, with one notice',
      () async {
        final name = 'cellar_old_tab_held_${_databases++}';
        final tab = await OldTabStandIn.open(name);
        addTearDown(tab.terminate);
        var notices = 0;
        final first = IndexedDbBackend(
          databaseName: name,
          onNotice: heldNotice(() => notices++),
        );
        addTearDown(first.dispose);
        final second = IndexedDbBackend(databaseName: name);
        addTearDown(second.dispose);

        final read = first.exists('missing');
        final joined = second.exists('missing');
        await givenTime(
          const Duration(milliseconds: 1500),
          stays: 'the open of the held store is still pending',
        );
        expect(
          first.capabilities.storeAccess!.access,
          StoreAccess.heldByOlderBuild,
        );
        expect(
          second.capabilities.storeAccess!.access,
          StoreAccess.heldByOlderBuild,
        );
        expect(notices, 1);

        await tab.close();
        expect(
          await Future.wait([read, joined]).boundedStep(
            const Duration(seconds: 20),
            'the reads finish once the 1.0.0 tab lets go',
          ),
          everyElement(isFalse),
        );
        expect(first.capabilities.storeAccess!.access, StoreAccess.free);
        expect(notices, 1);
      },
    );

    test('a store nobody holds is never reported held', () async {
      final name = 'cellar_old_tab_fast_${_databases++}';
      var notices = 0;
      final backend = IndexedDbBackend(
        databaseName: name,
        onNotice: heldNotice(() => notices++),
      );
      addTearDown(backend.dispose);
      expect(await backend.exists('missing'), isFalse);
      expect(backend.capabilities.storeAccess!.access, StoreAccess.free);
      expect(notices, 0);
    });

    group('the wait for a held store is bounded', () {
      const wait = Duration(seconds: 2);

      /// Starts [call] on a store an older tab holds, and expects it to give
      /// up with a [StoreHeldError] after [wait], then a second call to give up
      /// at once.
      Future<void> expectGivesUp(
        String label,
        Future<Object?> Function(IndexedDbBackend backend) call,
      ) async {
        final name = 'cellar_old_tab_bound_${_databases++}';
        final tab = await OldTabStandIn.open(name);
        addTearDown(tab.terminate);
        final backend = IndexedDbBackend(
          databaseName: name,
          heldStoreWait: wait,
        );
        addTearDown(backend.dispose);

        final started = DateTime.now();
        await expectLater(
          call(backend).boundedStep(const Duration(seconds: 20), label),
          throwsA(isA<StoreHeldError>()),
          reason: '$label gives up with StoreHeldError',
        );
        expect(
          DateTime.now().difference(started),
          greaterThanOrEqualTo(wait - const Duration(milliseconds: 100)),
          reason: '$label waits for the bound first',
        );

        final again = DateTime.now();
        await expectLater(
          call(backend).boundedStep(const Duration(seconds: 1), '$label again'),
          throwsA(isA<StoreHeldError>()),
        );
        expect(
          DateTime.now().difference(again),
          lessThan(const Duration(milliseconds: 500)),
          reason: 'a call after the bound gives up at once',
        );
        await tab.close();
      }

      test('a read', () async {
        await expectGivesUp('read', (b) => b.exists('missing'));
      });

      test('a write', () async {
        await expectGivesUp(
          'write',
          (b) => b.write('written', Uint8List.fromList([1, 2, 3])),
        );
      });

      test('a list', () async {
        await expectGivesUp('list', (b) => b.listPage('', limit: 10));
      });
    });

    test('a slow open with no older tab is never a hold', () async {
      final name = 'cellar_old_tab_slow_${_databases++}';
      final old = await OldTabStandIn.open(name);
      addTearDown(old.terminate);
      await old.close();
      final upgrade = await SlowUpgrade.start(name);
      addTearDown(upgrade.terminate);
      var notices = 0;
      final backend = IndexedDbBackend(
        databaseName: name,
        onNotice: heldNotice(() => notices++),
        heldStoreWait: const Duration(seconds: 1),
      );
      addTearDown(backend.dispose);

      final read = backend
          .exists('k')
          .then<Object?>((found) => found, onError: (Object error) => error);
      await givenTime(
        const Duration(milliseconds: 2500),
        stays: 'the open waits behind the slow upgrade',
      );
      expect(backend.capabilities.storeAccess!.access, StoreAccess.free);
      expect(notices, 0);
      final outcome = await read.boundedStep(
        const Duration(seconds: 30),
        'the open finishes after the slow upgrade',
      );
      expect(outcome, isNot(isA<StoreHeldError>()));
      expect(notices, 0);
      expect(backend.capabilities.storeAccess!.access, StoreAccess.free);
    }, timeout: t(60));

    test('two new tabs behind one older tab both report held', () async {
      final name = 'cellar_old_tab_two_new_${_databases++}';
      final old = await OldTabStandIn.open(name);
      addTearDown(old.terminate);
      final first = await BlockedNewTab.blocked(name);
      addTearDown(first.terminate);

      var notices = 0;
      final second = IndexedDbBackend(
        databaseName: name,
        onNotice: heldNotice(() => notices++),
      );
      addTearDown(second.dispose);
      final joined = IndexedDbBackend(databaseName: name);
      addTearDown(joined.dispose);
      final reads = [second.exists('k'), joined.exists('k')];

      await givenTime(
        const Duration(milliseconds: 2500),
        stays: 'the second new tab waits behind the blocked one',
      );
      expect(
        second.capabilities.storeAccess!.access,
        StoreAccess.heldByOlderBuild,
      );
      expect(
        joined.capabilities.storeAccess!.access,
        StoreAccess.heldByOlderBuild,
      );
      expect(notices, 1);

      first.terminate();
      await givenTime(
        const Duration(milliseconds: 2500),
        stays: 'the second new tab proves the hold again',
      );
      expect(
        second.capabilities.storeAccess!.access,
        StoreAccess.heldByOlderBuild,
      );
      expect(notices, 1);

      await old.close();
      expect(
        await Future.wait(reads).boundedStep(
          const Duration(seconds: 30),
          'both reads finish once the older tab lets go',
        ),
        everyElement(isFalse),
      );
      expect(second.capabilities.storeAccess!.access, StoreAccess.free);
      expect(joined.capabilities.storeAccess!.access, StoreAccess.free);
      expect(notices, 1);
    }, timeout: t(60));

    test(
      'a database without the 1.0.0 files store has no older layout',
      () async {
        final name = 'cellar_old_tab_foreign_${_databases++}';
        await _plantForeignDatabase(name);
        final backend = IndexedDbBackend(databaseName: name);
        addTearDown(backend.dispose);
        expect(await backend.exists('missing'), isFalse);
        expect(await backend.exists('missing'), isFalse);
      },
    );

    test('two backends on a held store send one open request', () async {
      final name = 'cellar_old_tab_one_request_${_databases++}';
      final tab = await OldTabStandIn.open(name);
      addTearDown(tab.terminate);
      var opens = 0;
      final restore = _countOpens(name, () => opens++);
      addTearDown(restore);
      final first = IndexedDbBackend(databaseName: name);
      addTearDown(first.dispose);
      final second = IndexedDbBackend(databaseName: name);
      addTearDown(second.dispose);

      final reads = [
        for (var i = 0; i < 10; i++) first.exists('missing-$i'),
        for (var i = 0; i < 10; i++) second.exists('missing-$i'),
      ];
      await givenTime(
        const Duration(milliseconds: 500),
        stays: 'the open of the held store is still pending',
      );
      expect(opens, 1, reason: 'the open of the held store is shared');

      await tab.close();
      final found = await Future.wait(reads).boundedStep(
        const Duration(seconds: 20),
        'the reads finish once the 1.0.0 tab lets go',
      );
      expect(found, everyElement(isFalse));
    });

    group('owners, the one change, and a disposed backend', () {
      test(
        'a joiner past its bound hears free once the older tab lets go',
        () async {
          final name = 'cellar_old_tab_joiner_free_${_databases++}';
          final tab = await OldTabStandIn.open(name);
          addTearDown(tab.terminate);
          final first = IndexedDbBackend(databaseName: name);
          addTearDown(first.dispose);
          final joiner = IndexedDbBackend(
            databaseName: name,
            heldStoreWait: const Duration(seconds: 2),
          );
          addTearDown(joiner.dispose);
          final heard = <StoreAccess>[];
          final sub = joiner.capabilities.storeAccess!.changes.listen(
            heard.add,
          );
          addTearDown(sub.cancel);

          final firstRead = first.exists('k');
          final joined = joiner
              .exists('k')
              .then<Object?>(
                (found) => found,
                onError: (Object error) => error,
              );
          expect(
            await joined.boundedStep(
              const Duration(seconds: 20),
              'the joiner gives up at its bound',
            ),
            isA<StoreHeldError>(),
          );
          await tab.close();
          await firstRead.boundedStep(
            const Duration(seconds: 30),
            'the first read finishes once the older tab lets go',
          );
          expect(heard, contains(StoreAccess.free));
        },
        timeout: t(60),
      );

      test(
        'a waiting call ends at dispose, while the older tab still holds',
        () async {
          final name = 'cellar_old_tab_wait_dispose_${_databases++}';
          final tab = await OldTabStandIn.open(name);
          addTearDown(tab.terminate);
          final backend = IndexedDbBackend(databaseName: name);
          final waiting = backend
              .exists('k')
              .then<Object?>(
                (found) => found,
                onError: (Object error) => error,
              );
          await givenTime(
            const Duration(milliseconds: 1500),
            stays: 'the open is held by the older tab',
          );
          await backend.dispose();
          expect(
            await waiting.boundedStep(
              const Duration(seconds: 2),
              'the waiting call ends at dispose',
            ),
            isA<StateError>(),
          );
          await tab.close();
        },
        timeout: t(60),
      );

      test(
        'dispose while pending, then the older tab closes: still version 1',
        () async {
          final name = 'cellar_old_tab_disposed_pending_${_databases++}';
          final tab = await OldTabStandIn.open(name);
          addTearDown(tab.terminate);
          final backend = IndexedDbBackend(databaseName: name);
          final waiting = backend
              .exists('k')
              .then<Object?>(
                (found) => found,
                onError: (Object error) => error,
              );
          await givenTime(
            const Duration(milliseconds: 1500),
            stays: 'the open is held by the older tab',
          );
          await backend.dispose();
          await waiting.boundedStep(
            const Duration(seconds: 2),
            'the waiting call ends at dispose',
          );
          await tab.close();
          expect(
            await _storedVersion(name).boundedStep(
              const Duration(seconds: 20),
              'the database opens once the older tab lets go',
            ),
            1,
            reason: 'the upgrade has no owner, so it is aborted',
          );
        },
        timeout: t(60),
      );

      test(
        'dispose while pending with a listener left: version 2 and free heard',
        () async {
          final name = 'cellar_old_tab_listener_left_${_databases++}';
          final tab = await OldTabStandIn.open(name);
          addTearDown(tab.terminate);
          final backend = IndexedDbBackend(databaseName: name);
          final heard = <StoreAccess>[];
          final sub = backend.capabilities.storeAccess!.changes.listen(
            heard.add,
          );
          addTearDown(sub.cancel);
          final waiting = backend
              .exists('k')
              .then<Object?>(
                (found) => found,
                onError: (Object error) => error,
              );
          await givenTime(
            const Duration(milliseconds: 1500),
            stays: 'the open is held by the older tab',
          );
          await backend.dispose();
          await waiting.boundedStep(
            const Duration(seconds: 2),
            'the waiting call ends at dispose',
          );
          await tab.close();
          expect(
            await _storedVersion(name).boundedStep(
              const Duration(seconds: 20),
              'the database opens once the older tab lets go',
            ),
            greaterThan(1),
            reason: 'the listener is an owner, so the upgrade runs',
          );
          expect(heard, contains(StoreAccess.free));
        },
        timeout: t(60),
      );

      test('dispose between request and success, with no older tab, leaves no database', () async {
        final name = 'cellar_old_tab_no_block_${_databases++}';
        final backend = IndexedDbBackend(databaseName: name);
        final call = backend
            .exists('k')
            .then<Object?>((found) => found, onError: (Object error) => error);
        await backend.dispose();
        expect(
          await _storedVersion(name)
              .boundedStep(const Duration(seconds: 20), 'the database is read'),
          0,
          reason: 'the disposed request owns nothing, so the upgrade aborts',
        );
        expect(await call, isA<StateError>());
      }, timeout: t(60));

      test(
        'an app that asks again inside its free listener is answered',
        () async {
          final name = 'cellar_old_tab_ask_in_free_${_databases++}';
          final tab = await OldTabStandIn.open(name);
          addTearDown(tab.terminate);
          final first = IndexedDbBackend(databaseName: name);
          addTearDown(first.dispose);
          final second = IndexedDbBackend(databaseName: name);
          addTearDown(second.dispose);
          Future<Object?>? again;
          final sub = first.capabilities.storeAccess!.changes.listen((access) {
            if (access == StoreAccess.free && again == null) {
              again = second
                  .exists('k')
                  .then<Object?>(
                    (found) => found,
                    onError: (Object error) => error,
                  );
            }
          });
          addTearDown(sub.cancel);

          final firstRead = first.exists('k');
          await givenTime(
            const Duration(milliseconds: 1500),
            stays: 'the open is proven held',
          );
          await tab.close();
          await firstRead.boundedStep(
            const Duration(seconds: 30),
            'the first read finishes once the older tab lets go',
          );
          expect(again, isNotNull, reason: 'the listener heard free');
          expect(
            await again!.boundedStep(
              const Duration(seconds: 20),
              'the call made inside the listener finishes',
            ),
            isFalse,
          );
        },
        timeout: t(60),
      );
    });
    group('ready', _readyEnds);
    group('changes', _changesAfterCancel);
  });
}

/// The four ends of `ready()`: an open that ended, a bound, a dispose, and no
/// open at all.
void _changesAfterCancel() {
  test('a kept changes stream hears the next change after a cancel', () async {
    final name = 'cellar_old_tab_listen_again_${_databases++}';
    final tab = await OldTabStandIn.open(name);
    addTearDown(tab.terminate);
    final backend = IndexedDbBackend(databaseName: name);
    addTearDown(backend.dispose);
    final changes = backend.capabilities.storeAccess!.changes;
    await changes.listen((_) {}).cancel();
    final heard = <StoreAccess>[];
    var done = false;
    final sub = changes.listen(heard.add, onDone: () => done = true);
    addTearDown(sub.cancel);

    final read = backend.exists('k');
    await givenTime(
      const Duration(milliseconds: 1500),
      stays: 'the open is proven held',
    );
    await tab.close();
    await read.boundedStep(
      const Duration(seconds: 30),
      'the read finishes once the older tab lets go',
    );
    expect(done, isFalse, reason: 'the stream stays open for its next change');
    expect(heard, contains(StoreAccess.free));
  }, timeout: t(60));
}

void _readyEnds() {
  test(
    'ready on a fresh backend sends the open and throws over a held store',
    () async {
      final name = 'cellar_old_tab_ready_fresh_${_databases++}';
      final tab = await OldTabStandIn.open(name);
      addTearDown(tab.terminate);
      final backend = IndexedDbBackend(
        databaseName: name,
        heldStoreWait: const Duration(seconds: 2),
      );
      addTearDown(backend.dispose);
      await expectLater(
        backend.capabilities.storeAccess!.ready().boundedStep(
          const Duration(seconds: 20),
          'ready gives up at the bound',
        ),
        throwsA(isA<StoreHeldError>()),
      );
      await tab.close();
    },
    timeout: t(60),
  );

  test('ready completes at once when no open is pending', () async {
    final backend = IndexedDbBackend(
      databaseName: 'cellar_old_tab_ready_none_${_databases++}',
    );
    addTearDown(backend.dispose);
    await backend.capabilities.storeAccess!.ready().boundedStep(
      const Duration(seconds: 2),
      'ready with no open pending',
    );
  });

  test('ready completes normally when the held open ends', () async {
    final name = 'cellar_old_tab_ready_ends_${_databases++}';
    final tab = await OldTabStandIn.open(name);
    addTearDown(tab.terminate);
    final first = IndexedDbBackend(databaseName: name);
    addTearDown(first.dispose);
    final second = IndexedDbBackend(databaseName: name);
    addTearDown(second.dispose);
    final read = first.exists('k');
    final ready = second.capabilities.storeAccess!.ready();
    await givenTime(
      const Duration(milliseconds: 1500),
      stays: 'the open is held by the older tab',
    );
    await tab.close();
    await ready.boundedStep(
      const Duration(seconds: 30),
      'ready completes once the open ends',
    );
    await read.boundedStep(
      const Duration(seconds: 30),
      'the first read finishes',
    );
  }, timeout: t(60));

  test('ready fails with StoreHeldError at the bound', () async {
    final name = 'cellar_old_tab_ready_bound_${_databases++}';
    final tab = await OldTabStandIn.open(name);
    addTearDown(tab.terminate);
    final first = IndexedDbBackend(databaseName: name);
    addTearDown(first.dispose);
    final read = first.exists('k');
    final joiner = IndexedDbBackend(
      databaseName: name,
      heldStoreWait: const Duration(seconds: 2),
    );
    addTearDown(joiner.dispose);
    await expectLater(
      joiner.capabilities.storeAccess!.ready().boundedStep(
        const Duration(seconds: 20),
        'ready gives up at the bound',
      ),
      throwsA(isA<StoreHeldError>()),
    );
    await tab.close();
    await read.boundedStep(
      const Duration(seconds: 30),
      'the first read finishes',
    );
  }, timeout: t(60));

  test(
    'ready fails with the disposed error when its backend is disposed',
    () async {
      final name = 'cellar_old_tab_ready_dispose_${_databases++}';
      final tab = await OldTabStandIn.open(name);
      addTearDown(tab.terminate);
      final first = IndexedDbBackend(databaseName: name);
      addTearDown(first.dispose);
      final read = first.exists('k');
      final backend = IndexedDbBackend(databaseName: name);
      final ready = backend.capabilities.storeAccess!.ready().then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      await givenTime(
        const Duration(milliseconds: 1500),
        stays: 'the open is held by the older tab',
      );
      await backend.dispose();
      expect(
        await ready.boundedStep(
          const Duration(seconds: 2),
          'ready ends at dispose',
        ),
        isA<StateError>(),
      );
      await tab.close();
      await read.boundedStep(
        const Duration(seconds: 30),
        'the first read finishes',
      );
    },
    timeout: t(60),
  );

  group('old tab: Cellar', _registerCellarTests);
}

/// The `Cellar` tests of an older tab: the open a held store ends, the notices
/// it sends, the listener that opens again, dispose, two buckets and the
/// encrypted open.
void _registerCellarTests() {
  Cellar heldCellar(String name) =>
      Cellar(name: name, heldStoreWait: const Duration(seconds: 2));

  test(
    'open over a held store gives up with StoreHeldError at its bound',
    () async {
      final name = 'cellar_old_tab_cellar_give_up_${_databases++}';
      final tab = await OldTabStandIn.open('${name}__$defaultBucketName');
      addTearDown(tab.terminate);
      final cellar = heldCellar(name);
      addTearDown(cellar.dispose);
      await expectLater(
        cellar.open().boundedStep(
          const Duration(seconds: 20),
          'open gives up at its bound',
        ),
        throwsA(isA<StoreHeldError>()),
      );
      await tab.close();
    },
    timeout: t(60),
  );

  test('after a give-up, held then free is sent once each, and open works and '
      'reads what the older tab had stored', () async {
    final name = 'cellar_old_tab_cellar_changes_${_databases++}';
    await loadStoreFixture('${name}__$defaultBucketName', defaultStackStore);
    final tab = await OldTabStandIn.open('${name}__$defaultBucketName');
    addTearDown(tab.terminate);
    final cellar = heldCellar(name);
    addTearDown(cellar.dispose);
    final heard = <StoreAccess>[];
    final sub = cellar.storeAccessChanges.listen(heard.add);
    addTearDown(sub.cancel);
    await expectLater(
      cellar.open().boundedStep(
        const Duration(seconds: 20),
        'open gives up at its bound',
      ),
      throwsA(isA<StoreHeldError>()),
    );
    final freed = cellar.storeAccessChanges.firstWhere(
      (access) => access == StoreAccess.free,
    );
    await tab.close();
    await freed.boundedStep(
      const Duration(seconds: 20),
      'the free notice arrives once the older tab lets go',
    );
    await cellar.open();
    expect(
      await cellar.read('dir/nested'),
      orderedEquals([9, 16, 23, 30, 37, 44, 51]),
    );
    await cellar.write('k', Uint8List.fromList([1, 2]));
    expect(await cellar.read('k'), orderedEquals([1, 2]));
    expect(heard, [StoreAccess.heldByOlderBuild, StoreAccess.free]);
  }, timeout: t(60));

  test('open called from the listener at free succeeds', () async {
    final name = 'cellar_old_tab_cellar_reopen_${_databases++}';
    final tab = await OldTabStandIn.open('${name}__$defaultBucketName');
    addTearDown(tab.terminate);
    final cellar = heldCellar(name);
    addTearDown(cellar.dispose);
    final reopened = Completer<void>();
    final sub = cellar.storeAccessChanges.listen((access) {
      if (access == StoreAccess.free && !reopened.isCompleted) {
        unawaited(
          cellar.open().then(
            reopened.complete,
            onError: reopened.completeError,
          ),
        );
      }
    });
    addTearDown(sub.cancel);
    await expectLater(
      cellar.open().boundedStep(
        const Duration(seconds: 20),
        'open gives up at its bound',
      ),
      throwsA(isA<StoreHeldError>()),
    );
    await tab.close();
    await reopened.future.boundedStep(
      const Duration(seconds: 20),
      'the open from the listener ends',
    );
    expect(cellar.isOpen, isTrue);
  }, timeout: t(60));

  test('dispose while held is prompt, and the version stays 1', () async {
    final name = 'cellar_old_tab_cellar_dispose_${_databases++}';
    final dbName = '${name}__$defaultBucketName';
    final tab = await OldTabStandIn.open(dbName);
    addTearDown(tab.terminate);
    final cellar = Cellar(
      name: name,
      heldStoreWait: const Duration(minutes: 1),
    );
    final opening = cellar.open().then<Object?>(
      (_) => null,
      onError: (Object error) => error,
    );
    await givenTime(
      const Duration(milliseconds: 1500),
      stays: 'the open is held by the older tab',
    );
    await cellar.dispose().boundedStep(
      const Duration(seconds: 2),
      'dispose returns while held',
    );
    expect(
      await opening.boundedStep(
        const Duration(seconds: 2),
        'the open ends at dispose',
      ),
      isNotNull,
    );
    await tab.close();
    expect(await _storedVersion(dbName), 1);
  }, timeout: t(60));

  test(
    'two buckets, one held: open gives up and storeAccess reports held',
    () async {
      final name = 'cellar_old_tab_cellar_two_${_databases++}';
      final tab = await OldTabStandIn.open('${name}__a');
      addTearDown(tab.terminate);
      final cellar = Cellar(
        name: name,
        buckets: {'a': const BucketConfig(), 'b': const BucketConfig()},
        defaultBucket: 'a',
        heldStoreWait: const Duration(seconds: 2),
      );
      addTearDown(cellar.dispose);
      await expectLater(
        cellar.open().boundedStep(
          const Duration(seconds: 20),
          'open gives up at its bound',
        ),
        throwsA(isA<StoreHeldError>()),
      );
      expect(cellar.storeAccess, StoreAccess.heldByOlderBuild);
      await tab.close();
    },
    timeout: t(60),
  );

  test('encrypted open over a held store: one StoreHeldError, nothing in the zone', () async {
    final name = 'cellar_old_tab_cellar_encrypted_${_databases++}';
    final tab = await OldTabStandIn.open('${name}__$defaultBucketName');
    addTearDown(tab.terminate);
    final cellar = Cellar(
      name: name,
      encryption: CellarEncryption(
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('k'),
      ),
      heldStoreWait: const Duration(seconds: 2),
    );
    addTearDown(cellar.dispose);
    final zoneErrors = <Object>[];
    await runZonedGuarded(
      () => expectLater(
        cellar.open().boundedStep(
          const Duration(seconds: 20),
          'open gives up at its bound',
        ),
        throwsA(isA<StoreHeldError>()),
      ),
      (error, stack) => zoneErrors.add(error),
    );
    await tab.close();
    await givenTime(
      const Duration(milliseconds: 500),
      stays:
          'a late error of the encrypted opening reaches the zone if it leaks',
    );
    expect(zoneErrors, isEmpty);
  }, timeout: t(60));
}

/// The version of [name] as an open without a version reads it: 0 when the
/// database does not exist. Opens nothing that could upgrade it.
Future<int> _storedVersion(String name) async {
  final done = Completer<int>();
  final request = web.window.indexedDB.open(name);
  request.onupgradeneeded = ((web.IDBVersionChangeEvent event) {
    if (event.oldVersion == 0) request.transaction?.abort();
  }).toJS;
  request.onsuccess = ((web.Event _) {
    final db = request.result as web.IDBDatabase;
    final version = db.version;
    db.close();
    if (!done.isCompleted) done.complete(version);
  }).toJS;
  request.onerror = ((web.Event _) {
    if (!done.isCompleted) done.complete(0);
  }).toJS;
  return done.future;
}
