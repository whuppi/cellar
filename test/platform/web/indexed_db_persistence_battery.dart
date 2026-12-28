/// What a browser says of the origin's storage, read straight from the Storage
/// API and through cellar. Invoked ONLY by the web suite.
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart'
    show BucketConfig, Cellar, StoragePersistence;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/heard_by_zone.dart';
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
          onNotice: (notice) => notices.add(notice.message),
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

  group('a hearing callback that throws fails no work in the browser', () {
    test('the backup notice of a bucket: it goes to the zone once, and the '
        'open and a write go on', () async {
      final name = 'cellar_persistence_${_databases++}';
      final heard = await heardByZone(() async {
        final cellar = Cellar(
          name: name,
          buckets: const {'default': BucketConfig(excludeFromBackup: true)},
          onNotice: (notice) => throw StateError(notice.message),
        );
        await cellar.open();
        await cellar.write('k', Uint8List.fromList([1, 2, 3]));
        expect(await cellar.read('k'), [1, 2, 3]);
        await cellar.dispose();
      });
      expect(heard, everyElement(isA<StateError>()));
      expect(
        heard.where((e) => (e as StateError).message.contains('device backup')),
        hasLength(1),
      );
      final again = Cellar(name: name);
      await again.open();
      addTearDown(again.dispose);
      expect(await again.read('k'), [1, 2, 3]);
    }, timeout: t(10));

    test('an onProgress: each throw goes to the zone once, and the write lands '
        'whole', () async {
      final backend = IndexedDbBackend(
        databaseName: 'cellar_persistence_${_databases++}',
      );
      addTearDown(backend.dispose);
      final heard = await heardByZone(
        () => backend.writeStream(
          'k',
          Stream.fromIterable([
            [1, 2],
            [3],
          ]),
          WriteOptions(onProgress: (written, total) => throw StateError('no')),
        ),
      );
      expect(heard, hasLength(2));
      expect(await backend.read('k'), [1, 2, 3]);
    }, timeout: t(10));

    test('a source stream that ends with an error stops the write: the write '
        'ends with that error and nothing is stored', () async {
      final backend = IndexedDbBackend(
        databaseName: 'cellar_persistence_${_databases++}',
      );
      addTearDown(backend.dispose);
      await backend.write('old', Uint8List.fromList([7]));
      final cancelled = StateError('cancelled');
      Stream<List<int>> source() async* {
        yield [1, 2, 3];
        throw cancelled;
      }

      for (final key in ['old', 'new']) {
        await expectLater(
          backend.writeStream(key, source()),
          throwsA(same(cancelled)),
        );
      }
      expect(await backend.read('old'), [7]);
      expect(await backend.exists('new'), isFalse);
    }, timeout: t(10));
  });
}
