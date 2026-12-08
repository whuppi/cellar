/// What a browser says of the origin's storage, read straight from the Storage
/// API and through cellar. Invoked ONLY by the web runner.
library;

import 'dart:js_interop';

import 'package:cellar/cellar.dart' show Cellar, StoragePersistence;
import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/timeouts.dart';

var _databases = 0;

StoragePersistence _of(bool persisted) =>
    persisted ? StoragePersistence.persistent : StoragePersistence.bestEffort;

Future<bool> _persisted() async =>
    (await web.window.navigator.storage.persisted().toDart).toDart;

void runIndexedDbPersistenceBattery() {
  group('IndexedDbBackend persistence', () {
    late IndexedDbBackend backend;

    setUp(() {
      backend = IndexedDbBackend(
        databaseName: 'cellar_persistence_${_databases++}',
      );
      addTearDown(backend.dispose);
    });

    test('state is what the Storage API answers, read directly', () async {
      final state = await backend.capabilities.persistence!.state();

      expect(state, isNot(StoragePersistence.unknown));
      expect(state, _of(await _persisted()));
    }, timeout: t(10));

    test('after request, state is what a fresh direct read answers', () async {
      final permission = backend.capabilities.persistence!;

      final answer = await permission.request();

      expect(answer, isNot(StoragePersistence.unknown));
      expect(answer, _of(await _persisted()));
      expect(await permission.state(), answer);
    }, timeout: t(10));

    test(
      'a cellar over the browser answers as the backend does, and open tells '
      'the notice once exactly when the origin is best effort',
      () async {
        final notices = <String>[];
        final cellar = Cellar(
          name: 'cellar_persistence_${_databases++}',
          onNotice: notices.add,
        );
        await cellar.open();
        addTearDown(cellar.dispose);

        final direct = _of(await _persisted());
        expect(await cellar.persistence(), direct);
        final persisting = notices
            .where((m) => m.contains('requestPersistence'))
            .length;
        expect(persisting, direct == StoragePersistence.bestEffort ? 1 : 0);
      },
      timeout: t(10),
    );
  });
}
