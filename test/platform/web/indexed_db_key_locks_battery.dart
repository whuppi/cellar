/// The key locks of `IndexedDbBackend` in a real browser: the suite over two
/// instances of one database, and a hold another worker keeps as Web Locks.
/// Invoked ONLY by the web suite.
library;

import 'dart:async';
import 'dart:js_interop';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_key_locks.dart';
import 'package:cellar/testing.dart' show KeyLocksStack;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/key_locks_run.dart';
import '../../harness/step_log.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

/// The key locks of [databaseName] taken by one instance that waits [wait].
IndexedDbKeyLocks _locksFor(
  String databaseName, {
  Duration wait = keyLockWait,
}) => IndexedDbKeyLocks(
  locks: globalLockManager()!,
  databaseName: databaseName,
  checkNotDisposed: () {},
  wait: wait,
);

/// A worker that takes the Web Lock [name] in [mode] and tells the page it
/// holds it, then never lets go until it is terminated.
Future<web.Worker> _workerHolding(String name, String mode) async {
  const script = r'''
self.onmessage = (event) => {
  const cut = event.data.indexOf('\n');
  const mode = event.data.slice(0, cut);
  const name = event.data.slice(cut + 1);
  navigator.locks.request(name, { mode: mode }, () => {
    self.postMessage('held');
    return new Promise(() => {});
  });
};
''';
  final blob = web.Blob(
    [script.toJS].toJS,
    web.BlobPropertyBag(type: 'text/javascript'),
  );
  final url = web.URL.createObjectURL(blob);
  final worker = web.Worker(url.toJS);
  final held = Completer<void>();
  worker.onmessage = ((web.MessageEvent event) {
    if (!held.isCompleted) held.complete();
  }).toJS;
  worker.onerror = ((web.Event event) {
    if (!held.isCompleted) held.completeError(StateError('the worker failed'));
  }).toJS;
  worker.postMessage('$mode\n$name'.toJS);
  await held.future.boundedStep(
    const Duration(seconds: 20),
    'the worker holds its lock',
  );
  web.URL.revokeObjectURL(url);
  return worker;
}

/// Registers the key-locks tests of `IndexedDbBackend`.
void registerIndexedDbKeyLocksTests() {
  group('key locks of IndexedDbBackend', () {
    Future<KeyLocksStack> freshStack() async {
      final databaseName = 'cellar_keylocks_${_databases++}';
      await ensureStoreSchema(databaseName);
      return KeyLocksStack(
        backend: IndexedDbBackend(databaseName: databaseName),
        openSecond: () async => IndexedDbBackend(databaseName: databaseName),
      );
    }

    runKeyLocksBattery('IndexedDbBackend', freshStack);

    test('declares the key locks', () async {
      final stack = await freshStack();
      addTearDown(stack.backend.dispose);
      expect(stack.backend.capabilities.keyLocks, isNotNull);
    }, timeout: t(20));

    test('a hold another worker keeps excludes an exclusive take, and a shared '
        'take runs with it, until the worker ends', () async {
      final databaseName = 'cellar_keylocks_${_databases++}';
      await ensureStoreSchema(databaseName);
      final name = keyLockName(databaseName, KeyLockSpace.change, 'k');
      final worker = await _workerHolding(name, 'shared');
      final backend = IndexedDbBackend(databaseName: databaseName);
      addTearDown(() async {
        await backend.dispose();
      });
      final locks = backend.capabilities.keyLocks!;
      expect(
        await locks.take(
          'k',
          KeyLockSpace.change,
          exclusive: true,
          wait: false,
        ),
        isNull,
        reason: 'a shared hold of another worker refuses an exclusive take',
      );
      final shared = await locks.take(
        'k',
        KeyLockSpace.change,
        exclusive: false,
        wait: false,
      );
      expect(shared, isNotNull, reason: 'a shared take runs with it');
      await shared!.release();
      worker.terminate();
      final after = await locks.take(
        'k',
        KeyLockSpace.change,
        exclusive: true,
        wait: true,
      );
      expect(after, isNotNull, reason: 'the ended worker frees its hold');
      await after!.release();
    }, timeout: t(40));

    test(
      'a take that waits throws a WriteError after its wait, and the aborted '
      'request leaves no lock: a take without a wait is granted once the '
      'holder releases',
      () async {
        final databaseName = 'cellar_keylocks_${_databases++}';
        await ensureStoreSchema(databaseName);
        final holder = _locksFor(databaseName);
        final waiter = _locksFor(
          databaseName,
          wait: const Duration(milliseconds: 200),
        );
        final held = await holder.take(
          'k',
          KeyLockSpace.change,
          exclusive: true,
          wait: false,
        );
        expect(held, isNotNull);
        await expectLater(
          waiter.take('k', KeyLockSpace.change, exclusive: true, wait: true),
          throwsA(isA<WriteError>()),
        );
        await held!.release();
        final fresh = await waiter.take(
          'k',
          KeyLockSpace.change,
          exclusive: true,
          wait: false,
        );
        expect(fresh, isNotNull, reason: 'the aborted request left no lock');
        await fresh!.release();
      },
      timeout: t(20),
    );

    for (final releaseFirst in [true, false]) {
      test('a release and the abort of a waiting take in one turn, '
          '${releaseFirst ? 'release first' : 'abort first'}: whatever the take '
          'answers, the key is free once its lock is released', () async {
        final databaseName = 'cellar_keylocks_${_databases++}';
        await ensureStoreSchema(databaseName);
        final held = await _locksFor(databaseName)
            .take('k', KeyLockSpace.change, exclusive: true, wait: false);
        expect(held, isNotNull);
        final released = Completer<void>();
        void release() {
          unawaited(held!.release().then((_) => released.complete()));
        }

        // Timers of one length fire in the order they were made: the release
        // comes before the take's abort, or after it.
        if (releaseFirst) Timer(Duration.zero, release);
        final waiting = _locksFor(
          databaseName,
          wait: Duration.zero,
        ).take('k', KeyLockSpace.change, exclusive: true, wait: true);
        if (!releaseFirst) Timer(Duration.zero, release);
        KeyLock? got;
        try {
          got = await waiting;
        } on WriteError {
          got = null;
        }
        await released.future;
        await got?.release();
        // A grant that the abort outran can reach the browser a moment after
        // the take answered, and is released then: a take that waits sees it.
        final free = await _locksFor(
          databaseName,
          wait: const Duration(seconds: 2),
        ).take('k', KeyLockSpace.change, exclusive: true, wait: true);
        expect(free, isNotNull, reason: 'the key is free after the release');
        await free!.release();
      }, timeout: t(20));
    }
  });
}
