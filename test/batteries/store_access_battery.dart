import 'dart:async';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/contract/store_access.dart';
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';

/// Lets the microtasks that deliver queued events run: broadcast events reach
/// their listeners in microtasks, so a few turns settle them without a timer.
Future<void> _turns() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.value();
  }
}

/// A store access reporter a test sets by hand.
final class _FakeReporter implements StoreAccessReporter {
  _FakeReporter() {
    _made.add(this);
  }

  static final List<_FakeReporter> _made = [];

  StoreAccess _access = StoreAccess.free;
  final _changes = StreamController<StoreAccess>.broadcast();
  final _ready = Completer<void>();

  @override
  StoreAccess get access => _access;

  @override
  Stream<StoreAccess> get changes => _changes.stream;

  @override
  Future<void> ready() => _ready.future;

  void set(StoreAccess next) {
    _access = next;
    _changes.add(next);
  }

  void finishOpen() => _ready.complete();

  void failOpen(Object error) => _ready.completeError(error);

  Future<void> close() => _changes.close();

  /// Closes every reporter the tests made.
  static Future<void> closeAll() async {
    final made = List.of(_made);
    _made.clear();
    for (final reporter in made) {
      await reporter.close();
    }
  }
}

/// Registers the VM tests of the worse access of two stores, with no browser.
void runStoreAccessBattery() {
  group('worse store access of two stores', () {
    tearDown(_FakeReporter.closeAll);

    test('access is the worse of the two, a null store counting as free', () {
      final first = _FakeReporter();
      final second = _FakeReporter();
      final worse = worseStoreAccess(first, second)!;
      expect(worse.access, StoreAccess.free);

      second.set(StoreAccess.heldByOlderBuild);
      expect(worse.access, StoreAccess.heldByOlderBuild);

      first.set(StoreAccess.supersededByNewerBuild);
      expect(worse.access, StoreAccess.supersededByNewerBuild);

      final onlyHeld = worseStoreAccess(null, second)!;
      expect(onlyHeld.access, StoreAccess.heldByOlderBuild);
    });

    test('no reporter on either store is no reporter', () {
      expect(worseStoreAccess(null, null), isNull);
    });

    test('changes are one event per change of the worse value', () async {
      final first = _FakeReporter();
      final second = _FakeReporter();
      final worse = worseStoreAccess(first, second)!;
      final heard = <StoreAccess>[];
      final sub = worse.changes.listen(heard.add);
      addTearDown(sub.cancel);

      first.set(StoreAccess.heldByOlderBuild);
      second.set(StoreAccess.heldByOlderBuild);
      first.set(StoreAccess.free);
      second.set(StoreAccess.free);
      await _turns();
      expect(heard, [StoreAccess.heldByOlderBuild, StoreAccess.free]);
    });

    test('ready completes when both stores are ready', () async {
      final first = _FakeReporter();
      final second = _FakeReporter();
      var done = false;
      final ready = worseStoreAccess(first, second)!.ready().then((_) {
        done = true;
      });
      first.finishOpen();
      await _turns();
      expect(done, isFalse);
      second.finishOpen();
      await ready;
      expect(done, isTrue);
    });
  });

  group('cellar store access over withBackends', () {
    tearDown(_FakeReporter.closeAll);

    test(
      'open waits for every store; the access is the worst bucket',
      () async {
        final main = _FakeReporter();
        final cache = _FakeReporter();
        final cellar = Cellar.withBackends({
          'main': _ReportingBackend(InMemoryBackend(), main),
          'cache': _ReportingBackend(InMemoryBackend(), cache),
        }, defaultBucket: 'main');
        addTearDown(cellar.dispose);
        final heard = <StoreAccess>[];
        final sub = cellar.storeAccessChanges.listen(heard.add);
        addTearDown(sub.cancel);

        var opened = false;
        final open = cellar.open().then((_) => opened = true);
        await _turns();
        expect(
          opened,
          isFalse,
          reason: 'open waits for the ready of the stores',
        );
        expect(cellar.storeAccess, StoreAccess.free);

        cache.set(StoreAccess.heldByOlderBuild);
        main.set(StoreAccess.supersededByNewerBuild);
        expect(cellar.storeAccess, StoreAccess.supersededByNewerBuild);
        main.finishOpen();
        cache.finishOpen();
        await open;
        await _turns();
        expect(opened, isTrue);
        expect(heard, [
          StoreAccess.heldByOlderBuild,
          StoreAccess.supersededByNewerBuild,
        ]);
      },
    );

    test(
      'a store that gives up its open ends open with its held error',
      () async {
        final main = _FakeReporter();
        final cellar = Cellar.withBackends({
          'main': _ReportingBackend(InMemoryBackend(), main),
        }, defaultBucket: 'main');
        addTearDown(cellar.dispose);

        final opened = cellar.open();
        await _turns();
        main.failOpen(StoreHeldError(waited: const Duration(seconds: 2)));
        await expectLater(opened, throwsA(isA<StoreHeldError>()));
        expect(cellar.isOpen, isFalse);
      },
    );
  });
}

/// A backend that offers [_reporter] as its store access, over a backend that
/// keeps the objects.
final class _ReportingBackend extends ForwardingBackend {
  _ReportingBackend(super.inner, this._reporter);

  final StoreAccessReporter _reporter;

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: inner.capabilities.volumes,
    mover: inner.capabilities.mover,
    storedBytes: inner.capabilities.storedBytes,
    conditions: inner.capabilities.conditions,
    encryption: inner.capabilities.encryption,
    otherWriters: inner.capabilities.otherWriters,
    verifier: inner.capabilities.verifier,
    materializer: inner.capabilities.materializer,
    persistence: inner.capabilities.persistence,
    leftovers: inner.capabilities.leftovers,
    ageStamps: inner.capabilities.ageStamps,
    clearer: inner.capabilities.clearer,
    keyLocks: inner.capabilities.keyLocks,
    storeAccess: _reporter,
  );
}
