/// The lifecycle runner: how a pass walks a bucket, what it deletes, and what
/// it leaves behind when it is interrupted — pure, runs on every platform.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';
import 'package:test/test.dart';

import '../harness/fake_encryptor.dart';
import '../harness/in_memory_backend.dart';

void runLifecycleBattery() {
  _walk();
  _interruption();
  _storedBytes();
}

/// An in-memory bucket that records every call the runner makes, can hold a
/// listing open, and can act in the gap between a listing and what follows.
class _Probe extends ForwardingBackend {
  _Probe() : super(InMemoryBackend());

  InMemoryBackend get memory => inner as InMemoryBackend;

  /// Every call, as `list`, `listPage`, `head:key` or `delete:key`.
  final List<String> calls = [];

  /// The calls made after [closed] was set.
  final List<String> callsAfterClose = [];

  /// Set by a test when `Cellar.close` has returned.
  bool closed = false;

  /// Listings that began with no cursor: the walks started.
  int walksStarted = 0;

  /// While set, a listing waits for it before it answers.
  Completer<void>? hold;

  /// Completes when the first listing has begun.
  final Completer<void> listingBegun = Completer<void>();

  /// Runs once, after the next listing has its answer and before the caller
  /// sees it: an object can change between what a walk saw and what follows.
  Future<void> Function()? afterListing;

  void _log(String call) {
    calls.add(call);
    if (closed) callsAfterClose.add(call);
  }

  Future<void> _gap() async {
    if (!listingBegun.isCompleted) listingBegun.complete();
    final waiting = hold;
    if (waiting != null) await waiting.future;
  }

  Future<void> _after() async {
    final act = afterListing;
    afterListing = null;
    await act?.call();
  }

  @override
  Future<List<ObjectInfo>> list(String prefix) async {
    _log('list');
    walksStarted++;
    await _gap();
    final result = await super.list(prefix);
    await _after();
    return result;
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  }) async {
    _log('listPage');
    if (cursor == null) walksStarted++;
    await _gap();
    final result = await super.listPage(prefix, cursor: cursor, limit: limit);
    await _after();
    return result;
  }

  @override
  Future<ObjectInfo?> head(String key) {
    _log('head:$key');
    return super.head(key);
  }

  @override
  Future<void> delete(String key) {
    _log('delete:$key');
    return super.delete(key);
  }
}

Uint8List _bytes(int n, [int fill = 7]) =>
    Uint8List.fromList(List<int>.filled(n, fill));

/// A cellar over [probe] with one lifecycle bucket named `cache`, closed
/// after the test.
Future<Cellar> _open(
  _Probe probe,
  Lifecycle lifecycle, {
  CellarEncryption? encryption,
}) async {
  final cellar = Cellar.withBackends(
    {'cache': probe},
    defaultBucket: 'cache',
    lifecycles: {'cache': lifecycle},
    encryption: encryption,
  );
  await cellar.open();
  addTearDown(() async {
    final waiting = probe.hold;
    if (waiting != null && !waiting.isCompleted) waiting.complete();
    await cellar.close();
  });
  return cellar;
}

/// Writes [count] objects named `k000`, `k001`, … of [size] bytes each, the
/// number in the name being the order of age: `k000` is the oldest.
Future<void> _fill(Cellar cellar, _Probe probe, int count, int size) async {
  for (var i = 0; i < count; i++) {
    final key = 'k${i.toString().padLeft(3, '0')}';
    await cellar.write(key, _bytes(size));
    probe.memory.setLastModified(
      key,
      DateTime.utc(2020).add(Duration(days: i)),
    );
  }
}

String _key(int i) => 'k${i.toString().padLeft(3, '0')}';

void _walk() {
  group('Lifecycle pass: the walk', () {
    test('lists in pages, never with list, and evicts the oldest', () async {
      final probe = _Probe();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 580));
      await _fill(cellar, probe, 600, 1);

      await cellar.runLifecycleNow();

      expect(probe.calls.where((c) => c == 'list'), isEmpty);
      // 600 objects at 256 a page: three pages, one walk.
      expect(probe.calls.where((c) => c == 'listPage'), hasLength(3));
      expect(probe.calls.where((c) => c.startsWith('head:')), hasLength(20));
      expect(probe.calls.where((c) => c.startsWith('delete:')), hasLength(20));
      expect(probe.memory.objectCount, 580);
      for (var i = 0; i < 20; i++) {
        expect(await cellar.exists(_key(i)), isFalse, reason: _key(i));
      }
      expect(await cellar.exists(_key(20)), isTrue);
    });

    test('an object rewritten after the walk is not deleted', () async {
      final probe = _Probe();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 15));
      await _fill(cellar, probe, 3, 10);
      probe.afterListing = () => probe.memory.write(_key(0), _bytes(10, 9));

      await cellar.runLifecycleNow();

      expect(probe.calls, isNot(contains('delete:${_key(0)}')));
      expect(await cellar.read(_key(0)), _bytes(10, 9));
      expect(await cellar.exists(_key(1)), isFalse);
      expect(await cellar.exists(_key(2)), isFalse);
    });

    test('an object someone else deleted is not announced, and the total '
        'still converges', () async {
      final probe = _Probe();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 15));
      await _fill(cellar, probe, 3, 10);
      probe.afterListing = () => probe.memory.delete(_key(0));
      final announced = <String>[];
      final sub = cellar.changes.listen((change) {
        if (change is KeyChanged) announced.add(change.key);
      });

      await cellar.runLifecycleNow();
      await pumpEventQueue();
      await sub.cancel();

      expect(announced, [_key(1)]);
      expect(await cellar.exists(_key(2)), isTrue);
      expect(await cellar.exists(_key(1)), isFalse);
    });
  });
}

void _interruption() {
  group('Lifecycle pass: one at a time, and close', () {
    test('passes asked for together do not interleave: one runs, one more '
        'follows', () async {
      final probe = _Probe()..hold = Completer<void>();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 1000));
      await _fill(cellar, probe, 3, 10);

      final passes = [
        cellar.runLifecycleNow(),
        cellar.runLifecycleNow(),
        cellar.runLifecycleNow(),
        cellar.runLifecycleNow(),
      ];
      await probe.listingBegun.future;
      await pumpEventQueue();
      expect(probe.walksStarted, 1);

      probe.hold!.complete();
      await Future.wait(passes);
      expect(probe.walksStarted, 2);
    });

    test('close completes only after a running pass has stopped', () async {
      final probe = _Probe()..hold = Completer<void>();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 15));
      await _fill(cellar, probe, 3, 10);

      var passDone = false;
      final pass = cellar.runLifecycleNow().then((_) => passDone = true);
      await probe.listingBegun.future;
      var closeDone = false;
      final closing = cellar.close().then((_) => closeDone = true);
      await pumpEventQueue();
      expect(closeDone, isFalse);

      probe.hold!.complete();
      await closing;
      expect(passDone, isTrue);
      await pass;
    });

    test('no call reaches the backend after close has returned', () async {
      final probe = _Probe()..hold = Completer<void>();
      final cellar = await _open(probe, const Lifecycle(maxBytes: 15));
      await _fill(cellar, probe, 3, 10);

      final pass = cellar.runLifecycleNow();
      await probe.listingBegun.future;
      final closing = cellar.close();
      probe.hold!.complete();
      await closing;
      probe.closed = true;
      await pass;
      await pumpEventQueue(times: 50);

      expect(probe.callsAfterClose, isEmpty);
      expect(probe.calls.where((c) => c.startsWith('delete:')), isEmpty);
      expect(probe.memory.objectCount, 3);
    });
  });
}

void _storedBytes() {
  group('Lifecycle pass: maxBytes counts stored bytes', () {
    test('an encrypted object counts what the bucket holds, not what a read '
        'returns', () async {
      final probe = _Probe();
      final cellar = await _open(
        probe,
        const Lifecycle(maxBytes: 100),
        encryption: CellarEncryption(
          encryptor: FakeEncryptor(),
          keyResolver: const FixedKeyResolver('key'),
        ),
      );
      // Ten plaintext bytes are 46 stored: 32 of header and 4 of check.
      await _fill(cellar, probe, 3, 10);
      expect(probe.memory.totalBytes, 138);

      await cellar.runLifecycleNow();

      expect(await cellar.exists(_key(0)), isFalse);
      expect(await cellar.exists(_key(1)), isTrue);
      expect(await cellar.exists(_key(2)), isTrue);
      expect(probe.memory.totalBytes, 92);
    });
  });
}
