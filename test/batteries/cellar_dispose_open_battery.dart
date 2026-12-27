/// `Cellar.dispose` while `open` runs: the open ends with the disposed
/// cellar's error at once, takes back what it built, and leaves no timer and
/// no error behind. Runs on every platform.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/cellar/cellar_assembly.dart';
import 'package:cellar/src/cellar/cellar_origin.dart';
import 'package:cellar/src/cellar/cellar_stores.dart';
import 'package:cellar/src/cellar/dispose_together.dart';
import 'package:cellar/src/cellar/store_access_watch.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/rules/key_validation.dart' show isStateKey;
import 'package:test/test.dart';

import '../harness/capability_wrapper.dart';
import '../harness/fake_time.dart';
import '../harness/hold.dart';
import '../harness/in_memory_backend.dart';
import '../harness/no_timers.dart';
import '../harness/step_log.dart';
import '../harness/test_encryption.dart';
import '../harness/test_seal_ciphers.dart';

/// Counts the calls that begin or end once [closed] is set, and holds each
/// write of the bucket's record while [records] is set. It offers no
/// capability, so every call a cellar makes comes through here.
final class _AfterClose extends CapabilityWrapper {
  _AfterClose(super.inner);

  Hold? records;

  /// Holds the first call whose name it matches.
  Hold? named;
  int recordsWritten = 0;
  bool closed = false;
  final List<String> late = [];

  void _note(String what) {
    if (closed) late.add(what);
  }

  Future<T> _call<T>(String name, Future<T> Function() run) async {
    _note('$name begins');
    try {
      if (named?.matches(name) ?? false) await named!.arrive();
      return await run();
    } finally {
      _note('$name ends');
    }
  }

  Stream<T> _stream<T>(String name, Stream<T> Function() run) async* {
    _note('$name begins');
    try {
      if (named?.matches(name) ?? false) await named!.arrive();
      yield* run();
    } finally {
      _note('$name ends');
    }
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) => _call('write of $key', () async {
    if (isStateKey(key)) await records?.arrive();
    await super.write(key, bytes, options);
    if (isStateKey(key)) recordsWritten++;
  });

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) => _call(
    'writeStream of $key',
    () => super.writeStream(key, byteStream, options),
  );

  @override
  Stream<List<int>> readStream(String key) =>
      _stream('readStream of $key', () => super.readStream(key));

  @override
  Future<Uint8List> read(String key) =>
      _call('read of $key', () => super.read(key));

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) => _call(
    'readRange of $key',
    () => super.readRange(key, start: start, length: length),
  );

  @override
  Future<ObjectInfo?> head(String key) =>
      _call('head of $key', () => super.head(key));

  @override
  Future<bool> exists(String key) =>
      _call('exists of $key', () => super.exists(key));

  @override
  Future<void> delete(String key, {String? ifMatch}) =>
      _call('delete of $key', () => super.delete(key, ifMatch: ifMatch));

  @override
  Future<void> deletePrefix(String prefix) =>
      _call('deletePrefix', () => super.deletePrefix(prefix));

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) =>
      _stream('walk', () => super.walk(prefix, withInfo: withInfo));

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) => _call(
    'listPage',
    () => super.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    ),
  );

  @override
  Future<void> copy(String sourceKey, String destKey) =>
      _call('copy of $sourceKey', () => super.copy(sourceKey, destKey));

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) => _call(
    'replaceMetadata of $key',
    () => super.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    ),
  );
}

/// An [_AfterClose] that offers the capabilities a lifecycle runner calls, and
/// counts those calls too.
final class _AfterCloseOffers extends _AfterClose
    implements LeftoverSweeper, OtherWriters, AgeStamper {
  _AfterCloseOffers(super.inner);

  /// The capability calls that were made.
  final Set<String> made = {};

  Future<T> _offered<T>(String name, Future<T> Function() run) {
    made.add(name);
    return _call(name, run);
  }

  @override
  Future<void> sweep({DateTime? deletionNow}) => _offered('sweep', () async {});

  @override
  Future<int> commitToken() => _offered('commitToken', () async => 1);

  @override
  Future<void> settle() => _offered('settle', () async {});

  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) => _offered(
    'stamp',
    () => inner.capabilities.ageStamps!.stamp(
      key,
      agedFrom: agedFrom,
      ifMatch: ifMatch,
    ),
  );

  @override
  BackendCapabilities get capabilities => _offers;

  late final BackendCapabilities _offers = BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: inner.capabilities.storedBytes,
    conditions: inner.capabilities.conditions,
    encryption: false,
    otherWriters: this,
    verifier: null,
    materializer: null,
    persistence: null,
    leftovers: this,
    ageStamps: this,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );
}

/// An [_AfterCloseOffers] whose walk gives no information of an object, as a
/// store of an application's own may.
final class _BareWalk extends _AfterCloseOffers {
  _BareWalk(super.inner);

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) => super
      .walk(prefix, withInfo: withInfo)
      .map(
        (entry) => ObjectEntry(
          key: entry.key,
          storedBytes: entry.storedBytes,
          lastModified: entry.lastModified,
        ),
      );
}

/// An [_AfterClose] whose reads of the bucket's record fail while [torn].
final class _TornRecord extends _AfterClose {
  _TornRecord(super.inner);

  bool torn = true;

  @override
  Future<Uint8List> read(String key) => key == '.cellar-state' && torn
      ? Future.error(ReadError(key, cause: 'the record is torn'))
      : super.read(key);
}

/// Disposes [cellar], whose one bucket is held at [late] in [store], lets the
/// call come back after the bound, and expects that no call begins behind it.
Future<void> _outlives(
  FakeTime time,
  Cellar cellar,
  _AfterClose store,
  Hold late,
) async {
  final disposing = expectLater(
    cellar.dispose(),
    throwsA(isA<LifecycleStopTimeoutError>()),
  );
  await time.elapse(const Duration(seconds: 1));
  await late.reached;
  await time.elapse(const Duration(seconds: 5));
  await disposing;
  store.closed = true;
  late.release();
  await time.elapse(const Duration(seconds: 1));
  expect(store.late.where((call) => call.endsWith('begins')), isEmpty);
}

/// A backend whose first call (a read or a head) waits until [release], then
/// answers, or fails when [failAfterRelease] is set.
final class _HeldFirstCall extends ForwardingBackend {
  _HeldFirstCall(super.inner, {this.failAfterRelease = false});

  final bool failAfterRelease;
  final Completer<void> _reached = Completer<void>();
  final Completer<void> _release = Completer<void>();
  bool _first = true;
  bool disposed = false;

  /// Completes when the held call has arrived.
  Future<void> get reached => _reached.future;

  void release() {
    if (!_release.isCompleted) _release.complete();
  }

  Future<void> _hold() async {
    if (!_first) return;
    _first = false;
    _reached.complete();
    await _release.future;
    if (failAfterRelease) throw StateError('the store failed late');
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    await _hold();
    return inner.head(key);
  }

  @override
  Future<Uint8List> read(String key) async {
    await _hold();
    return inner.read(key);
  }

  @override
  Future<void> dispose() {
    disposed = true;
    return super.dispose();
  }
}

/// Cipher 1, which counts the keys that are not disposed.
final class _LiveKeys implements SealCipher {
  int live = 0;

  @override
  int get id => testAes256Gcm.id;

  @override
  int get nonceLength => testAes256Gcm.nonceLength;

  @override
  Future<CipherKey> importKey(Uint8List keyBytes) async {
    final key = await testAes256Gcm.importKey(keyBytes);
    live++;
    return _LiveKey(key, () => live--);
  }

  @override
  FutureOr<Uint8List> seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) => testAes256Gcm.seal(
    (cipherKey as _LiveKey).key,
    nonce,
    plaintext,
    associatedData,
  );

  @override
  FutureOr<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) => testAes256Gcm.open(
    (cipherKey as _LiveKey).key,
    nonce,
    sealed,
    associatedData,
  );
}

final class _LiveKey implements CipherKey {
  _LiveKey(this.key, this._gone);

  final CipherKey key;
  final void Function() _gone;
  bool _disposed = false;

  @override
  void dispose() {
    if (!_disposed) _gone();
    _disposed = true;
    key.dispose();
  }
}

/// A store whose ranged reads wait on [hold], when it is set.
final class _HeldBody extends ForwardingBackend {
  _HeldBody(super.inner);

  Completer<void>? hold;

  /// Completes when a ranged read waits.
  final Completer<void> reached = Completer<void>();

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    if (hold case final hold?) {
      if (!reached.isCompleted) reached.complete();
      await hold.future;
    }
    return super.readRange(key, start: start, length: length);
  }
}

Cellar _cellarOver(_HeldFirstCall backend) => Cellar.withBackends(
  {'default': backend},
  defaultBucket: 'default',
  lifecycles: {'default': const Lifecycle(maxAge: Duration(days: 1))},
);

/// A backend whose dispose ends when [release] says so, and then throws when it
/// [fails].
final class _SlowDispose extends ForwardingBackend {
  _SlowDispose({this.fails}) : super(InMemoryBackend());

  final String? fails;
  final Completer<void> release = Completer<void>();
  int disposes = 0;

  @override
  Future<void> dispose() async {
    disposes++;
    await release.future;
    if (fails case final what?) throw StateError(what);
  }
}

/// How long, in fake time, the dispose of a cellar takes when each of its
/// [count] buckets is stuck in a pass and in a sweep of its leftovers.
Future<Duration> _stuckDispose(int count) => runFakeTime((time) async {
  const interval = Duration(minutes: 1);
  final stores = {
    for (var i = 0; i < count; i++)
      'bucket$i': _AfterCloseOffers(InMemoryBackend()),
  };
  final cellar = Cellar.withBackends(
    stores,
    defaultBucket: 'bucket0',
    lifecycles: {
      for (final name in stores.keys)
        name: const Lifecycle(
          maxAge: Duration(days: 3650),
          runInterval: interval,
        ),
    },
  );
  await cellar.open();
  await time.elapse(const Duration(seconds: 1));

  final holds = <Hold>[];
  Hold hold(_AfterCloseOffers store, Set<String> calls) {
    final held = store.named = Hold(calls.contains);
    holds.add(held);
    return held;
  }

  // The timer sweeps one bucket after another and waits at a stuck one, so the
  // last bucket is stuck first.
  for (final store in stores.values.toList().reversed) {
    final sweep = hold(store, {'sweep'});
    await time.elapse(interval);
    await sweep.reached;
  }
  final passes = [
    for (final store in stores.values) hold(store, {'walk', 'listPage'}),
  ];
  final running = [
    for (final name in stores.keys)
      cellar
          .runLifecycle(bucket: name)
          .then<void>((_) {}, onError: (Object _) {}),
  ];
  await time.elapse(const Duration(seconds: 1));
  for (final pass in passes) {
    await pass.reached;
  }

  final asked = time.elapsed;
  Duration? took;
  Object? error;
  final disposing = cellar
      .dispose()
      .then<void>((_) {}, onError: (Object caught) => error = caught)
      .whenComplete(() => took = time.elapsed - asked);
  await time.elapse(const Duration(minutes: 5));
  for (final held in holds) {
    held.release();
  }
  await disposing;
  await Future.wait(running);
  expect(error, isA<LifecycleStopTimeoutError>());
  return took!;
});

/// Registers the dispose-while-open tests of [Cellar].
void runCellarDisposeOpenBattery() {
  group('Cellar.dispose while open runs', () {
    test('a held call ends the open at once, and no timer is made', () async {
      final backend = _HeldFirstCall(InMemoryBackend());
      addTearDown(backend.release);
      final cellar = _cellarOver(backend);

      final timers = <Timer>[];
      final opened = keepingTimers(() async {
        try {
          await cellar.open();
          return null;
        } on StateError catch (error) {
          return error;
        }
      }, timers);
      await backend.reached.boundedStep(
        const Duration(seconds: 5),
        'the open reaches the held call',
      );

      final disposed = withoutTimers(() => cellar.dispose());
      await disposed.boundedStep(
        const Duration(seconds: 2),
        'dispose returns while the call is still held',
      );

      final error = await opened.boundedStep(
        const Duration(seconds: 2),
        'the open ends once the cellar is disposed',
      );
      expect(error, isA<StateError>());
      expect(error.toString(), contains('Cellar is disposed.'));
      expect(
        timers.where((timer) => timer.isActive),
        isEmpty,
        reason: 'dispose stops the lifecycle timer the open armed',
      );
      expect(
        backend.disposed,
        isFalse,
        reason: 'backends given to withBackends stay the caller\'s',
      );
    });

    test('an open called twice ends with the same error', () async {
      final backend = _HeldFirstCall(InMemoryBackend());
      addTearDown(backend.release);
      final cellar = _cellarOver(backend);

      final first = cellar.open().then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      final second = cellar.open().then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      await backend.reached.boundedStep(
        const Duration(seconds: 5),
        'the open reaches the held call',
      );

      await cellar.dispose().boundedStep(
        const Duration(seconds: 2),
        'dispose returns while the call is still held',
      );
      final a = await first.boundedStep(
        const Duration(seconds: 2),
        'the first open ends',
      );
      final b = await second.boundedStep(
        const Duration(seconds: 2),
        'the second open ends',
      );
      expect(a, isA<StateError>());
      expect(identical(a, b), isTrue, reason: 'both get the same error');
    });

    test('a late failure of the held call never reaches the zone', () async {
      final backend = _HeldFirstCall(InMemoryBackend(), failAfterRelease: true);
      addTearDown(backend.release);
      final cellar = _cellarOver(backend);
      final errors = <Object>[];
      Object? openError;

      await runZonedGuarded(() async {
        final opened = cellar.open().then<void>(
          (_) {},
          onError: (Object error) => openError = error,
        );
        await backend.reached.boundedStep(
          const Duration(seconds: 5),
          'the open reaches the held call',
        );
        await cellar.dispose().boundedStep(
          const Duration(seconds: 2),
          'dispose returns while the call is still held',
        );
        backend.release();
        await opened.boundedStep(const Duration(seconds: 2), 'the open ends');
      }, (Object error, StackTrace stack) => errors.add(error));

      expect(openError, isA<StateError>());
      expect(
        openError.toString(),
        contains('Cellar is disposed.'),
        reason: 'the open reports the disposed cellar, not the late failure',
      );
      expect(errors, isEmpty);
    });

    test('dispose twice while an open runs is one clean-up', () async {
      final backend = _HeldFirstCall(InMemoryBackend());
      addTearDown(backend.release);
      final cellar = _cellarOver(backend);
      final opened = cellar.open().then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      await backend.reached.boundedStep(
        const Duration(seconds: 5),
        'the open reaches the held call',
      );

      final first = cellar.dispose();
      final second = cellar.dispose();
      expect(identical(first, second), isTrue);
      await first.boundedStep(
        const Duration(seconds: 2),
        'dispose returns while the call is still held',
      );
      expect(
        await opened.boundedStep(const Duration(seconds: 2), 'the open ends'),
        isA<StateError>(),
      );
    });
  });

  // The dispose of a cellar that is opening does not wait for the call the open
  // is held in. When that call comes back, nothing goes on from it.
  group(
    'Cellar.dispose while open runs begins no further call of a store:',
    () {
      for (final (what, held, lifecycle, sealed) in [
        (
          'the clears of two buckets',
          'deletePrefix',
          const Lifecycle(clearOnOpen: true),
          false,
        ),
        (
          'the records of two buckets',
          'read of .cellar-state',
          const Lifecycle(maxAge: Duration(days: 1)),
          false,
        ),
        ('the opening step of the encryption', '', const Lifecycle(), true),
      ]) {
        test(what, () async {
          final stores = {
            for (final name in ['one', 'two'])
              name: _AfterClose(InMemoryBackend()),
          };
          final hold = stores['one']!.named = Hold(
            (name) => name.startsWith(held),
          );
          final cellar = Cellar.withBackends(
            stores,
            defaultBucket: 'one',
            encryption: sealed ? testEncryption() : null,
            lifecycles: {'one': lifecycle, 'two': lifecycle},
          );
          final opened = expectLater(cellar.open(), throwsStateError);
          await hold.reached.boundedStep(
            const Duration(seconds: 5),
            'the open reaches the held call',
          );
          await cellar.dispose().boundedStep(
            const Duration(seconds: 2),
            'dispose returns while the call is still held',
          );
          for (final store in stores.values) {
            store.closed = true;
          }
          hold.release();
          await opened;
          for (var i = 0; i < 20; i++) {
            await eventLoopTurn();
          }
          expect([
            for (final MapEntry(key: name, value: store) in stores.entries)
              for (final call in store.late)
                if (call.endsWith('begins')) '$name: $call',
          ], isEmpty);
        });
      }
    },
  );

  group('backends that are disposed together', () {
    test('side by side, each once, and a failure stops no other', () async {
      final slow = _SlowDispose(), torn = _SlowDispose(fails: 'torn');
      final last = _SlowDispose(fails: 'last');
      final together = disposeTogether([slow, torn, slow, last, torn]);
      await eventLoopTurn();
      expect([slow, torn, last].map((backend) => backend.disposes), [
        1,
        1,
        1,
      ], reason: 'one waits for another, or is disposed twice');
      // The last one given fails first by the clock.
      last.release.complete();
      await eventLoopTurn();
      torn.release.complete();
      await eventLoopTurn();
      slow.release.complete();
      expect(
        [for (final failure in await together) '${failure?.error}'],
        ['null', 'Bad state: torn', 'Bad state: last'],
        reason: 'every failure is kept, in the order given',
      );
    });
  });

  group('Cellar.dispose and the layers a cellar builds', () {
    test('every layer is disposed, and no backend of the caller is', () async {
      final given = {'sealed': InMemoryBackend(), 'guarded': InMemoryBackend()};
      final signal = Completer<void>();
      final stores = CellarStores(
        buckets: const {
          'sealed': BucketConfig(),
          'guarded': BucketConfig(encryptionMode: EncryptionMode.none),
        },
        trustedNow: null,
        onLifecycleError: null,
        origin: CellarOrigin.withBackends,
        roots: null,
        assembly: CellarAssembly(
          origin: CellarOrigin.withBackends,
          name: null,
          roots: null,
          onNotice: null,
          heldStoreWait: null,
          providedBackends: given,
        ),
        accessWatch: StoreAccessWatch(disposeSignal: signal),
        encryption: testEncryption(),
        keyPrefix: null,
        disposeSignal: signal,
        onNotice: null,
        defaultBucket: 'sealed',
      );
      await stores.open();
      final layers = {
        for (final bucket in given.keys)
          bucket: stores.scopeFor(bucket).backend,
      };
      for (final MapEntry(key: bucket, value: layer) in layers.entries) {
        expect(layer, isNot(same(given[bucket])), reason: 'a layer of $bucket');
        expect((layer as DisposeGuard).isDisposed, isFalse);
      }

      await stores.dispose();

      for (final MapEntry(key: bucket, value: layer) in layers.entries) {
        expect(
          (layer as DisposeGuard).isDisposed,
          isTrue,
          reason: 'the layer of $bucket',
        );
        expect(await given[bucket]!.exists('a'), isFalse);
      }
    });

    test(
      'no key of the encryption is left after a dispose, also for a read that '
      'ends after it',
      () async {
        final cipher = _LiveKeys();
        final store = _HeldBody(InMemoryBackend());
        final cellar = Cellar.withBackends(
          {'default': store},
          defaultBucket: 'default',
          encryption: testEncryption(cipher: cipher),
        );
        await cellar.open();
        await cellar.write('a', Uint8List(10000));
        await cellar.write('b', Uint8List(10000));
        await cellar.readRange('a', start: 0, length: 1);
        expect(cipher.live, isPositive, reason: 'the seal of a is kept');

        store.hold = Completer<void>();
        final late = cellar.readRange('b', start: 0, length: 1);
        await store.reached.future;
        await cellar.dispose();
        store.hold!.complete();
        expect(await late, [0]);
        await eventLoopTurn();
        expect(cipher.live, 0);
      },
    );
  });

  group('Cellar.dispose waits for a pass that runs', () {
    test(
      'while dispose waits, isOpen is false and storedBytes throws',
      () async {
        final reached = Completer<void>();
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        final cellar = Cellar.withBackends(
          {'main': InMemoryBackend()},
          defaultBucket: 'main',
          lifecycles: {
            'main': Lifecycle(
              maxBytes: 4,
              canEvict: (_) async {
                if (!reached.isCompleted) reached.complete();
                await release.future;
                return true;
              },
            ),
          },
        );
        await cellar.open();
        await cellar.write('a', Uint8List.fromList([1, 2, 3, 4, 5]));

        final pass = cellar.runLifecycle(bucket: 'main');
        await reached.future.boundedStep(
          const Duration(seconds: 5),
          'the pass reaches canEvict',
        );
        final disposing = cellar.dispose();

        expect(cellar.isOpen, isFalse);
        await expectLater(cellar.storedBytes(), throwsA(isA<StateError>()));

        release.complete();
        await disposing.boundedStep(
          const Duration(seconds: 5),
          'dispose ends once the pass does',
        );
        await pass.then<void>((_) {}, onError: (Object _) {});
      },
    );

    // A pass asks for the save of its bucket's record as it ends, and nobody
    // waits for that save but the dispose.
    for (final count in [1, 2, 3]) {
      for (final together in [false, true]) {
        test('$count ${count == 1 ? 'bucket' : 'buckets'}, each in a pass that '
            'ends ${together ? 'with the others' : 'before the next one'}: no '
            'call of a backend begins or ends after the dispose', () {
          return runFakeTime((time) async {
            final names = [for (var i = 0; i < count; i++) 'bucket$i'];
            final stores = {
              for (final name in names) name: _AfterClose(InMemoryBackend()),
            };
            final passes = {for (final name in names) name: Hold()};
            // Each answer is later than the one before, so every pass has a
            // time to save.
            var answers = 0;
            final cellar = Cellar.withBackends(
              stores,
              defaultBucket: names.first,
              trustedNow: () async => DateTime.utc(2030, 1, 1, 0, answers++),
              lifecycles: {
                for (final name in names)
                  name: Lifecycle(
                    maxBytes: 4,
                    // A bucket keeps a record when it has an age rule.
                    maxAge: const Duration(days: 3650),
                    canEvict: (_) async {
                      await passes[name]!.arrive();
                      return false;
                    },
                  ),
              },
            );
            // Fake time that passes lets all go on that nothing holds.
            Future<void> settle() => time.elapse(const Duration(seconds: 1));

            await cellar.open();
            await settle();
            for (final name in names) {
              await cellar.write('a', Uint8List(5), bucket: name);
            }
            await settle();
            final written = {
              for (final name in names) name: stores[name]!.recordsWritten,
            };
            for (final store in stores.values) {
              store.records = Hold();
            }

            final running = [
              for (final name in names)
                cellar
                    .runLifecycle(bucket: name)
                    .then<void>((_) {}, onError: (Object _) {}),
            ];
            await settle();
            for (final name in names) {
              await passes[name]!.reached;
            }

            final disposing = cellar.dispose().then((_) {
              for (final store in stores.values) {
                store.closed = true;
              }
            });
            for (final name in names) {
              passes[name]!.release();
              if (!together) await settle();
            }
            await settle();
            // Every pass has ended, and the first save of a record is held in
            // its store: a dispose that has returned by now left it behind.
            for (final store in stores.values) {
              store.records!.release();
            }
            await disposing;
            await Future.wait(running);
            await settle();

            expect(
              {
                for (final name in names)
                  if (stores[name]!.late.isNotEmpty) name: stores[name]!.late,
              },
              isEmpty,
              reason: 'the calls that began or ended after the dispose',
            );
            for (final name in names) {
              expect(
                stores[name]!.recordsWritten,
                greaterThan(written[name]!),
                reason: 'the record of $name is saved',
              );
            }
          });
        });
      }
    }

    test('a sweep, and in each of two buckets a pass, a count behind it and a '
        'save: no call begins or ends after the dispose, through a capability '
        'or not', () {
      return runFakeTime((time) async {
        final stores = {
          for (final name in ['one', 'two'])
            name: _AfterCloseOffers(InMemoryBackend()),
        };
        final passes = {for (final name in stores.keys) name: Hold()};
        var answers = 0;
        final cellar = Cellar.withBackends(
          stores,
          defaultBucket: 'one',
          trustedNow: () async => DateTime.utc(2030, 1, 1, 0, answers++),
          lifecycles: {
            for (final name in stores.keys)
              name: Lifecycle(
                maxBytes: 4,
                maxAge: const Duration(days: 3650),
                runInterval: const Duration(hours: 1),
                canEvict: (_) async {
                  await passes[name]!.arrive();
                  return false;
                },
              ),
          },
        );
        Future<void> settle() => time.elapse(const Duration(seconds: 1));

        await cellar.open();
        await settle();
        final sweep = stores['one']!.named = Hold((name) => name == 'sweep');
        await time.elapse(const Duration(hours: 1));
        await sweep.reached;

        for (final MapEntry(key: name, value: store) in stores.entries) {
          await cellar.write('a', Uint8List(5), bucket: name);
          // An object with no age stamp, which the pass meets first and stamps.
          await store.inner.write('0', Uint8List(1));
          store.made.remove('stamp');
        }
        final running = <Future<void>>[];
        void run(Future<Object?> call) =>
            running.add(call.then<void>((_) {}, onError: (Object _) {}));
        for (final name in stores.keys) {
          run(cellar.runLifecycle(bucket: name));
        }
        await settle();
        for (final name in stores.keys) {
          await passes[name]!.reached;
          run(cellar.storedBytes(bucket: name));
          stores[name]!
            ..records = Hold()
            ..made.remove('commitToken');
        }
        final disposing = cellar.dispose().then((_) {
          for (final store in stores.values) {
            store.closed = true;
          }
        });
        for (final name in stores.keys) {
          passes[name]!.release();
          await settle();
        }
        for (final store in stores.values) {
          store.records!.release();
        }
        await settle();
        sweep.release();
        await disposing;
        await Future.wait(running);
        await settle();
        for (final MapEntry(key: name, value: store) in stores.entries) {
          expect(store.late, isEmpty, reason: name);
          expect(
            store.made,
            containsAll([if (name == 'one') 'sweep', 'stamp']),
            reason: 'the test reaches the capabilities of $name',
          );
          // The pass and the count behind it ask the store nothing more.
          expect(store.made, isNot(contains('commitToken')), reason: name);
        }
      });
    });

    test('a bucket that is stuck does not keep the dispose from bringing the '
        'others to rest', () {
      return runFakeTime((time) async {
        final stores = {
          for (final name in ['one', 'two'])
            name: _AfterClose(InMemoryBackend()),
        };
        final passes = {for (final name in stores.keys) name: Hold()};
        var answers = 0;
        final cellar = Cellar.withBackends(
          stores,
          defaultBucket: 'one',
          trustedNow: () async => DateTime.utc(2030, 1, 1, 0, answers++),
          lifecycles: {
            for (final name in stores.keys)
              name: Lifecycle(
                maxBytes: 4,
                maxAge: const Duration(days: 3650),
                canEvict: (_) async {
                  await passes[name]!.arrive();
                  return false;
                },
              ),
          },
        );
        await cellar.open();
        await time.elapse(const Duration(seconds: 1));
        for (final name in stores.keys) {
          await cellar.write('a', Uint8List(5), bucket: name);
        }
        // The walk of the pass is held in the store of the first bucket.
        final stuck = stores['one']!.named = Hold((name) => name == 'walk');
        final running = [
          for (final name in stores.keys)
            cellar
                .runLifecycle(bucket: name)
                .then<void>((_) {}, onError: (Object _) {}),
        ];
        await time.elapse(const Duration(seconds: 1));
        await stuck.reached;
        await passes['two']!.reached;
        final written = stores['two']!.recordsWritten;

        Object? error;
        final disposing = cellar
            .dispose()
            .then<void>((_) {}, onError: (Object caught) => error = caught)
            .then((_) {
              for (final store in stores.values) {
                store.closed = true;
              }
            });
        // The promise changed: all buckets share the five seconds, so the other
        // one ends its pass after three and no longer after six.
        await time.elapse(const Duration(seconds: 3));
        passes['two']!.release();
        await time.elapse(const Duration(seconds: 3));
        await disposing;
        stuck.release();
        await Future.wait(running);
        await time.elapse(const Duration(seconds: 1));
        expect(
          error,
          isA<LifecycleStopTimeoutError>().having(
            (error) => error.bucket,
            'bucket',
            'one',
          ),
        );
        expect(stores['two']!.recordsWritten, greaterThan(written));
        expect(stores['two']!.late, isEmpty);
        expect(
          stores['one']!.late.where((call) => call.endsWith('begins')),
          isEmpty,
          reason: 'the stuck call comes back, and nothing follows it',
        );
      });
    });

    test(
      'three buckets, each stuck in a pass and in a sweep, hold a dispose no '
      'longer than one does',
      () async {
        final one = await _stuckDispose(1);
        final three = await _stuckDispose(3);
        expect(one, lessThanOrEqualTo(const Duration(seconds: 10)));
        expect(three, one, reason: 'the wait grows with the number of buckets');
      },
    );

    test('the slow jobs of one bucket have five seconds in all, and none begins '
        'a call of the store after them', () {
      return runFakeTime((time) async {
        final store = _AfterCloseOffers(InMemoryBackend());
        var answers = 0;
        final cellar = Cellar.withBackends(
          {'one': store},
          defaultBucket: 'one',
          // Each answer is later than the one before: the pass has a time to
          // save.
          trustedNow: () async => DateTime.utc(2030, 1, 1, 0, answers++),
          lifecycles: {'one': const Lifecycle(maxAge: Duration(days: 3650))},
        );
        await cellar.open();
        await time.elapse(const Duration(seconds: 1));
        final walk = store.named = Hold({'walk', 'listPage'}.contains);
        final save = store.records = Hold();
        final running = [
          for (final call in [
            cellar.runLifecycle(bucket: 'one'),
            cellar.storedBytes(bucket: 'one'),
            cellar.shrinkTo(0, bucket: 'one'),
          ])
            call.then<void>((_) {}, onError: (Object _) {}),
        ];
        await time.elapse(const Duration(seconds: 1));
        await walk.reached;

        final asked = time.elapsed;
        Duration? took;
        Object? error;
        final disposing = cellar
            .dispose()
            .then<void>((_) {}, onError: (Object caught) => error = caught)
            .whenComplete(() {
              took = time.elapsed - asked;
              store.closed = true;
            });
        // The pass moves on after three seconds, and the save it leaves to the
        // dispose takes longer than what is left.
        await time.elapse(const Duration(seconds: 3));
        walk.release();
        await time.elapse(const Duration(seconds: 1));
        await save.reached;
        await time.elapse(const Duration(seconds: 5));
        save.release();
        await disposing;
        await Future.wait(running);
        await time.elapse(const Duration(seconds: 1));

        expect(took, const Duration(seconds: 5));
        expect(
          error,
          isA<LifecycleStopTimeoutError>().having(
            (error) => error.step,
            'step',
            'saving the record',
          ),
        );
        expect(store.late.where((call) => call.endsWith('begins')), isEmpty);
      });
    });

    for (final (what, held) in [
      ('its count of commits', 'commitToken'),
      ('the walk of an empty bucket', 'walk'),
      ('a head', 'head of a'),
    ]) {
      test(
        'a pass that outlives the bound in $what begins no call of the store '
        'when that comes back',
        () {
          return runFakeTime((time) async {
            final store = _AfterCloseOffers(InMemoryBackend());
            final cellar = Cellar.withBackends(
              {'one': store},
              defaultBucket: 'one',
              lifecycles: {
                'one': Lifecycle(maxBytes: 4, canEvict: (_) async => true),
              },
            );
            await cellar.open();
            // An empty walk ends where a full one meets its first object.
            if (held != 'walk') {
              await cellar.write('a', Uint8List(9));
              await cellar.write('b', Uint8List(9));
            }
            await time.elapse(const Duration(seconds: 1));
            final late = store.named = Hold((call) => call == held);
            final running = cellar
                .shrinkTo(0, bucket: 'one')
                .then<void>((_) {}, onError: (Object _) {});
            await time.elapse(const Duration(seconds: 1));
            await late.reached;
            final disposing = expectLater(
              cellar.dispose(),
              throwsA(isA<LifecycleStopTimeoutError>()),
            );
            await time.elapse(const Duration(seconds: 6));
            await disposing;
            store.closed = true;
            late.release();
            await running;
            await time.elapse(const Duration(seconds: 1));
            expect(
              store.late.where((call) => call.endsWith('begins')),
              isEmpty,
            );
          });
        },
      );
    }

    test(
      'a pass that outlives the bound while it reads an unlisted object again '
      'does not ask for its head',
      () {
        return runFakeTime((time) async {
          final store = _BareWalk(InMemoryBackend());
          final cellar = Cellar.withBackends(
            {'one': store},
            defaultBucket: 'one',
            lifecycles: {
              'one': Lifecycle(maxBytes: 4, canEvict: (_) async => true),
            },
          );
          await cellar.open();
          await time.elapse(const Duration(seconds: 1));
          await store.inner.write('a', Uint8List(9));
          final late = store.named = Hold((call) => call == 'head of a');
          final running = cellar
              .runLifecycle(bucket: 'one')
              .then<void>((_) {}, onError: (Object _) {});
          await time.elapse(const Duration(seconds: 1));
          await late.reached;
          await _outlives(time, cellar, store, late);
          await running;
        });
      },
    );

    test(
      'a pass that outlives the bound while it stamps an object does not ask '
      'for its head',
      () {
        return runFakeTime((time) async {
          final store = _AfterCloseOffers(InMemoryBackend());
          final cellar = Cellar.withBackends(
            {'one': store},
            defaultBucket: 'one',
            trustedNow: () async => DateTime.utc(2030),
            lifecycles: {
              'one': Lifecycle(
                maxBytes: 4,
                maxAge: const Duration(days: 3650),
                canEvict: (_) async => true,
              ),
            },
          );
          await cellar.open();
          await time.elapse(const Duration(seconds: 1));
          // An object with no age stamp: the pass writes it one.
          await store.inner.write('a', Uint8List(9));
          final late = store.named = Hold((call) => call == 'stamp');
          final running = cellar
              .runLifecycle(bucket: 'one')
              .then<void>((_) {}, onError: (Object _) {});
          await time.elapse(const Duration(seconds: 1));
          await late.reached;
          await _outlives(time, cellar, store, late);
          await running;
        });
      },
    );

    test(
      'a last save that outlives the bound while it loads the record does not '
      'write it',
      () {
        return runFakeTime((time) async {
          final store = _TornRecord(InMemoryBackend());
          final cellar = Cellar.withBackends(
            {'one': store},
            defaultBucket: 'one',
            onLifecycleError: (_) {},
            lifecycles: {
              'one': const Lifecycle(
                maxBytes: 1000,
                order: EvictionOrder.unreadFirst,
              ),
            },
          );
          // No load works, so the record is still to be read at the dispose.
          await cellar.open();
          await time.elapse(const Duration(seconds: 1));
          await cellar.write('a', Uint8List(9));
          await cellar.read('a');
          store.torn = false;
          final late = store.named = Hold((call) => call.startsWith('read of'));
          await _outlives(time, cellar, store, late);
        });
      },
    );

    test('runLifecycle before open throws StateError', () async {
      final cellar = Cellar.withBackends({
        'main': InMemoryBackend(),
      }, defaultBucket: 'main');
      await expectLater(cellar.runLifecycle(), throwsA(isA<StateError>()));
      await cellar.dispose();
    });
  });
}
