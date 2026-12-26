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
import 'package:cellar/src/cellar/store_access_watch.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/no_timers.dart';
import '../harness/step_log.dart';
import '../harness/test_encryption.dart';
import '../harness/test_seal_ciphers.dart';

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

    test('runLifecycle before open throws StateError', () async {
      final cellar = Cellar.withBackends({
        'main': InMemoryBackend(),
      }, defaultBucket: 'main');
      await expectLater(cellar.runLifecycle(), throwsA(isA<StateError>()));
      await cellar.dispose();
    });
  });
}
