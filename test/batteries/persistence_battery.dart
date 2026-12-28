import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/indexed_db/browser/browser_persistence.dart';
import 'package:cellar/src/cellar/persistence_notice.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/testing/fakes/memory_part_store.dart';
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/part_stacks.dart';
import '../harness/step_log.dart';
import '../harness/test_encryption.dart';
import '../harness/timeouts.dart';

/// A [PersistencePermission] that answers what it is told and counts its asks.
class _FakePermission implements PersistencePermission {
  _FakePermission(this.stateAnswer, [StoragePersistence? requestAnswer])
    : requestAnswer = requestAnswer ?? stateAnswer;

  StoragePersistence stateAnswer;
  StoragePersistence requestAnswer;
  var states = 0;
  var requests = 0;

  @override
  Future<StoragePersistence> state() async {
    states++;
    return stateAnswer;
  }

  @override
  Future<StoragePersistence> request() async {
    requests++;
    stateAnswer = requestAnswer;
    return requestAnswer;
  }
}

/// A [PersistencePermission] whose `state` throws.
class _ThrowingPermission extends _FakePermission {
  _ThrowingPermission() : super(StoragePersistence.unknown);

  @override
  Future<StoragePersistence> state() async {
    states++;
    throw StateError('the backend failed');
  }
}

/// A [PersistencePermission] whose `state` answers when a test says so.
class _SlowPermission extends _FakePermission {
  _SlowPermission() : super(StoragePersistence.bestEffort);

  final Completer<void> answers = Completer<void>();

  @override
  Future<StoragePersistence> state() async {
    states++;
    await answers.future;
    return stateAnswer;
  }
}

typedef _Bucket = ({bool purgeable, PersistencePermission? permission});

_Bucket _lasting(PersistencePermission? permission) =>
    (purgeable: false, permission: permission);

_Bucket _cached(PersistencePermission? permission) =>
    (purgeable: true, permission: permission);

/// A backend over memory that offers [permission], or nothing when it is null.
class _PlacedBackend extends ForwardingBackend {
  _PlacedBackend(this.permission) : super(InMemoryBackend());

  final PersistencePermission? permission;

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: null,
    conditions: inner.capabilities.conditions,
    encryption: inner.capabilities.encryption,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: permission,
    leftovers: null,
    ageStamps: inner.capabilities.ageStamps,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );
}

Future<Cellar> _open(
  Map<String, StorageBackend> backends, {
  Map<String, Lifecycle>? lifecycles,
}) async {
  final cellar = Cellar.withBackends(
    backends,
    defaultBucket: backends.keys.first,
    lifecycles: lifecycles,
  );
  await cellar.open();
  addTearDown(cellar.dispose);
  return cellar;
}

Future<bool> Function() _answers(
  bool value, [
  List<String>? calls,
  String? n,
]) => () async {
  if (calls != null) calls.add(n ?? '');
  return value;
};

Future<bool> _fails() => Future<bool>.error(TypeError());

/// What the system may delete: the browser's answer, and the cellar's
/// questions about it. Pure, runs on every platform.
void runPersistenceBattery() {
  group('BrowserPersistence', () {
    test('without the Storage API both answers are unknown', () async {
      const p = BrowserPersistence(persisted: null, persist: null);
      expect(await p.state(), StoragePersistence.unknown);
      expect(await p.request(), StoragePersistence.unknown);
    }, timeout: t(10));

    test(
      'a persisted origin is persistent and request does not ask persist',
      () async {
        final calls = <String>[];
        final p = BrowserPersistence(
          persisted: _answers(true, calls, 'persisted'),
          persist: _answers(true, calls, 'persist'),
        );
        expect(await p.state(), StoragePersistence.persistent);
        expect(await p.request(), StoragePersistence.persistent);
        expect(calls.where((c) => c == 'persist'), isEmpty);
      },
      timeout: t(10),
    );

    test('a worker, which cannot persist, stays best effort on both', () async {
      final p = BrowserPersistence(persisted: _answers(false), persist: null);
      expect(await p.state(), StoragePersistence.bestEffort);
      expect(await p.request(), StoragePersistence.bestEffort);
    }, timeout: t(10));

    test('a grant turns best effort into persistent on request', () async {
      final p = BrowserPersistence(
        persisted: _answers(false),
        persist: _answers(true),
      );
      expect(await p.state(), StoragePersistence.bestEffort);
      expect(await p.request(), StoragePersistence.persistent);
    }, timeout: t(10));

    test('a refusal is best effort on both', () async {
      final p = BrowserPersistence(
        persisted: _answers(false),
        persist: _answers(false),
      );
      expect(await p.state(), StoragePersistence.bestEffort);
      expect(await p.request(), StoragePersistence.bestEffort);
    }, timeout: t(10));

    test('a function that throws or a future that fails is unknown', () async {
      final throwing = BrowserPersistence(
        persisted: () => throw StateError('no'),
        persist: null,
      );
      expect(await throwing.state(), StoragePersistence.unknown);
      expect(await throwing.request(), StoragePersistence.unknown);

      final failing = BrowserPersistence(persisted: _fails, persist: null);
      expect(await failing.state(), StoragePersistence.unknown);
      expect(await failing.request(), StoragePersistence.unknown);

      final refusing = BrowserPersistence(
        persisted: _answers(false),
        persist: _fails,
      );
      expect(await refusing.state(), StoragePersistence.bestEffort);
      expect(await refusing.request(), StoragePersistence.unknown);
    }, timeout: t(10));

    test('a revoked grant is seen: nothing is cached', () async {
      var granted = true;
      final p = BrowserPersistence(
        persisted: () async => granted,
        persist: null,
      );
      expect(await p.state(), StoragePersistence.persistent);
      granted = false;
      expect(await p.state(), StoragePersistence.bestEffort);
    }, timeout: t(10));
  });

  group('Cellar persistence', () {
    test(
      'a backend with a permission answers its values for both calls',
      () async {
        final fake = _FakePermission(
          StoragePersistence.bestEffort,
          StoragePersistence.persistent,
        );
        final cellar = await _open({'main': _PlacedBackend(fake)});

        expect(await cellar.persistence(), StoragePersistence.bestEffort);
        expect(
          await cellar.requestPersistence(),
          StoragePersistence.persistent,
        );
        expect(
          await cellar.persistence(bucket: 'main'),
          StoragePersistence.persistent,
        );
        expect(fake.requests, 1);
      },
      timeout: t(10),
    );

    test('a backend without one answers unknown, and never throws', () async {
      final cellar = await _open({'main': InMemoryBackend()});

      expect(await cellar.persistence(), StoragePersistence.unknown);
      expect(await cellar.requestPersistence(), StoragePersistence.unknown);
    }, timeout: t(10));

    test('an encrypted stack passes the permission through, and a part-store '
        'engine says unknown', () async {
      final fake = _FakePermission(StoragePersistence.persistent);
      final cellar = await _open({
        'encrypted': encryptedOver(_PlacedBackend(fake), bucket: 'encrypted'),
        'parts': partStoreBackend(),
      });

      expect(
        await cellar.persistence(bucket: 'encrypted'),
        StoragePersistence.persistent,
      );
      expect(
        await cellar.persistence(bucket: 'parts'),
        StoragePersistence.unknown,
      );
      expect(fake.states, 1);
    }, timeout: t(10));

    test('an unknown bucket fails as every method does', () async {
      final cellar = await _open({'main': InMemoryBackend()});

      expect(
        () => cellar.persistence(bucket: 'nope'),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => cellar.requestPersistence(bucket: 'nope'),
        throwsA(isA<ArgumentError>()),
      );
    }, timeout: t(10));
  });

  group('lastingStorageIsBestEffort', () {
    test(
      'two lasting best-effort entries: true, and the second is not asked',
      () async {
        final first = _FakePermission(StoragePersistence.bestEffort);
        final second = _FakePermission(StoragePersistence.bestEffort);

        expect(
          await lastingStorageIsBestEffort([_lasting(first), _lasting(second)]),
          isTrue,
        );
        expect(first.states, 1);
        expect(second.states, 0);
      },
      timeout: t(10),
    );

    test('every entry in the cache root: false, and none is asked', () async {
      final a = _FakePermission(StoragePersistence.bestEffort);
      final b = _FakePermission(StoragePersistence.bestEffort);

      expect(
        await lastingStorageIsBestEffort([_cached(a), _cached(b)]),
        isFalse,
      );
      expect(a.states + b.states, 0);
    }, timeout: t(10));

    test('persistent, unknown and no permission: false', () async {
      expect(
        await lastingStorageIsBestEffort([
          _lasting(_FakePermission(StoragePersistence.persistent)),
        ]),
        isFalse,
      );
      expect(
        await lastingStorageIsBestEffort([
          _lasting(_FakePermission(StoragePersistence.unknown)),
        ]),
        isFalse,
      );
      expect(await lastingStorageIsBestEffort([_lasting(null)]), isFalse);
    }, timeout: t(10));

    test('a state that throws is not known: false, and a later lasting best '
        'effort entry still gives true', () async {
      final throwing = _ThrowingPermission();

      expect(await lastingStorageIsBestEffort([_lasting(throwing)]), isFalse);
      expect(throwing.states, 1);
      expect(
        await lastingStorageIsBestEffort([
          _lasting(throwing),
          _lasting(_FakePermission(StoragePersistence.bestEffort)),
        ]),
        isTrue,
      );
    }, timeout: t(10));

    test(
      'best effort in the cache root beside a persistent lasting entry: false',
      () async {
        expect(
          await lastingStorageIsBestEffort([
            _cached(_FakePermission(StoragePersistence.bestEffort)),
            _lasting(_FakePermission(StoragePersistence.persistent)),
          ]),
          isFalse,
        );
      },
      timeout: t(10),
    );

    test('no entries: false', () async {
      expect(await lastingStorageIsBestEffort(const []), isFalse);
    }, timeout: t(10));
  });

  group('the notice about storage the system may delete, at open', () {
    test('a permission that never answers holds neither open nor dispose, and '
        'one that answers after the dispose tells nothing', () async {
      final permission = _SlowPermission();
      final notices = <String>[];
      final cellar = Cellar.withBackends(
        {'one': _PlacedBackend(permission)},
        defaultBucket: 'one',
        onNotice: (notice) => notices.add(notice.message),
      );
      await cellar.open().boundedStep(
        const Duration(seconds: 2),
        'open returns while the permission is asked',
      );
      expect(permission.states, 1);
      await cellar.write('k', Uint8List.fromList([1]));
      await cellar.dispose().boundedStep(
        const Duration(seconds: 2),
        'dispose returns while the permission is asked',
      );
      permission.answers.complete();
      await eventLoopTurn();
      expect(notices, isEmpty);
    });

    test('one that answers at once is told before open returns', () async {
      final notices = <String>[];
      final cellar = Cellar.withBackends(
        {'one': _PlacedBackend(_FakePermission(StoragePersistence.bestEffort))},
        defaultBucket: 'one',
        onNotice: (notice) => notices.add(notice.message),
      );
      await cellar.open();
      expect(notices, hasLength(1));
      await cellar.dispose();
      expect(notices, hasLength(1));
    });

    test('an answer that comes while the open waits ends the wait and is told '
        'before open returns', () async {
      final permission = _SlowPermission();
      final notices = <String>[];
      final cellar = Cellar.withBackends(
        {'one': _PlacedBackend(permission)},
        defaultBucket: 'one',
        onNotice: (notice) => notices.add(notice.message),
      );
      addTearDown(cellar.dispose);
      final opening = cellar.open();
      await eventLoopTurn();
      permission.answers.complete();
      await opening;
      expect(notices, hasLength(1));
    });

    test('an answer that comes during the dispose is told, and a dispose ends '
        'the wait of the open', () async {
      final permission = _SlowPermission();
      final notices = <String>[];
      final cellar = Cellar.withBackends(
        {'one': _PlacedBackend(permission)},
        defaultBucket: 'one',
        onNotice: (notice) => notices.add(notice.message),
      );
      final opening = cellar.open();
      while (permission.states == 0) {
        await eventLoopTurn();
      }
      final disposing = cellar.dispose();
      permission.answers.complete();
      // Less than the second an open waits for an answer.
      await Future.wait([opening, disposing]).boundedStep(
        const Duration(milliseconds: 900),
        'the dispose ends the wait of the open',
      );
      expect(notices, hasLength(1));
    });

    test('one that answers later still tells it, once', () async {
      final permission = _SlowPermission();
      final told = Completer<StorageNotice>();
      final cellar = Cellar.withBackends(
        {'one': _PlacedBackend(permission)},
        defaultBucket: 'one',
        onNotice: told.complete,
      );
      addTearDown(cellar.dispose);
      await cellar.open().boundedStep(
        const Duration(seconds: 2),
        'open returns while the permission is asked',
      );
      permission.answers.complete();
      expect(
        await told.future.boundedStep(
          const Duration(seconds: 2),
          'the notice arrives',
        ),
        isA<StorageNotice>()
            .having((n) => n.message, 'message', contains('requestPersistence'))
            .having((n) => n.bucket, 'bucket', isNull),
      );
    });
  });

  group('the notice about a maxAge that cannot be applied, at open', () {
    const aging = Lifecycle(maxAge: Duration(days: 7));

    /// What `onNotice` heard at the open of a cellar whose bucket `cache` lies
    /// on [backend].
    Future<List<String>> noticesOf(
      StorageBackend backend, {
      Lifecycle lifecycle = aging,
      bool trusted = true,
      void Function(StorageNotice notice)? onNotice,
    }) async {
      final notices = <String>[];
      final cellar = Cellar.withBackends(
        {'cache': backend, 'other': InMemoryBackend()},
        defaultBucket: 'other',
        lifecycles: {'cache': lifecycle},
        trustedNow: trusted ? () async => DateTime.utc(2026) : null,
        onNotice: onNotice ?? (notice) => notices.add(notice.message),
      );
      await cellar.open();
      await cellar.write('k', Uint8List.fromList([1]), bucket: 'cache');
      await cellar.dispose();
      return notices;
    }

    final keepsNone = <String, StorageBackend Function()>{
      'a layer that offers no stamps': () =>
          ForwardingBackend(InMemoryBackend()),
      'a part store without conditions': () =>
          PartStoreBackend(store: MemoryPartStore(conditions: false)),
    };
    for (final MapEntry(key: name, value: build) in keepsNone.entries) {
      test('$name: one notice that names the bucket and the rule', () async {
        final notices = await noticesOf(build());
        expect(notices, hasLength(1));
        expect(
          notices.single,
          allOf(
            contains('maxAge'),
            contains('"cache"'),
            contains('trustedNow'),
            contains('BackendCapabilities.ageStamps'),
          ),
        );
      });

      test('$name: none without a trustedNow or without a maxAge', () async {
        expect(await noticesOf(build(), trusted: false), isEmpty);
        expect(
          await noticesOf(build(), lifecycle: const Lifecycle(maxBytes: 100)),
          isEmpty,
        );
      });
    }

    test('none where the backend keeps stamps', () async {
      for (final backend in <StorageBackend>[
        InMemoryBackend(),
        PartStoreBackend(store: MemoryPartStore()),
        ChunkedBackendUpgrade(
          oldStore: InMemoryBackend(),
          current: InMemoryBackend(),
        ),
      ]) {
        expect(
          await noticesOf(backend),
          isEmpty,
          reason: '${backend.runtimeType}',
        );
      }
    });

    test(
      'it carries the name of the bucket, and prints as its message',
      () async {
        final notices = <StorageNotice>[];
        await noticesOf(
          ForwardingBackend(InMemoryBackend()),
          onNotice: notices.add,
        );
        expect(notices.single.bucket, 'cache');
        expect('${notices.single}', notices.single.message);
      },
    );

    test('one that throws fails no open', () async {
      final heard = <Object>[];
      await runZonedGuarded(
        () => noticesOf(
          ForwardingBackend(InMemoryBackend()),
          onNotice: (message) => throw StateError('the app threw'),
        ),
        (error, stack) => heard.add(error),
      );
      expect(heard.whereType<StateError>(), hasLength(1));
    });
  });
}
