/// The time of a sealed object after a move, by what the store below the
/// encryption layer offers, and the kit's check of it: over a store that
/// rewrites a record within its move the time stays, and over any other mover
/// it may be the move's. Platform-blind.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart'
    show AgeKeepingMover;
import 'package:cellar/testing.dart';
import 'package:test/test.dart';

import '../harness/capability_wrapper.dart';
import '../harness/in_memory_backend.dart';
import '../harness/kit_time.dart';
import '../harness/timeouts.dart';
import 'sealed_transfers_battery.dart' show sealedBox;

const String _check =
    'the mover capability keeps the time the object was written';

final DateTime _old = DateTime.utc(2020, 1, 1);

/// Dates the object at [key] of [store] as written now.
void _dateNow(InMemoryBackend store, String key) =>
    store.setStoreDate(key, DateTime.now());

/// A store that rewrites a record within its move and, by a defect, dates the
/// moved object anew.
final class _RewritingLosesTime extends InMemoryBackend {
  @override
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) async {
    await super.moveRewritingMetadata(sourceKey, destKey, rewrite);
    _dateNow(this, destKey);
  }
}

/// A store of an application's own, whose mover is an [ObjectMover] and no
/// more. With [losesTime] it dates a moved object anew, by a defect.
final class _PlainMoverStore extends ForwardingBackend implements ObjectMover {
  _PlainMoverStore({this.losesTime = false}) : super(InMemoryBackend());

  final bool losesTime;

  InMemoryBackend get memory => inner as InMemoryBackend;

  @override
  BackendCapabilities get capabilities => BackendCapabilities(
    volumes: null,
    mover: this,
    storedBytes: null,
    conditions: true,
    encryption: false,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: null,
    leftovers: null,
    ageStamps: null,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );

  @override
  Future<void> move(String sourceKey, String destKey) async {
    await memory.move(sourceKey, destKey);
    if (losesTime) _dateNow(memory, destKey);
  }
}

/// Runs the kit's check of the time over the stacks [create] makes.
Future<CheckOutcome> _kitCheck(StorageBackend Function() create) =>
    StorageBackendConformance(
      create: (_) => create(),
      timeFactor: kitTimeFactor,
    ).checks.singleWhere((check) => check.name == _check).run();

/// The tests of the time a sealed move gives, and of the kit's check of it.
void runSealedMoveTimeBattery() {
  group('the time of a sealed object after a move', () {
    test('stays over a store that rewrites a record within its move', () async {
      final memory = InMemoryBackend();
      final box = sealedBox(memory);
      addTearDown(box.dispose);
      await box.write('a', Uint8List(100));
      memory.setStoreDate('a', _old);

      final mover = box.capabilities.mover! as AgeKeepingMover;
      expect(mover.keepsTimeOfSealed, isTrue);
      await mover.move('a', 'b');

      expect((await box.head('b'))!.lastModified, _old);
    }, timeout: t(10));

    test("is the move's over any other mover, and a plain object keeps "
        'its own', () async {
      final store = _PlainMoverStore();
      final box = sealedBox(store, mode: EncryptionMode.onRequest);
      addTearDown(box.dispose);
      await box.write('s', Uint8List(100), const WriteOptions(encrypt: true));
      await box.write('p', Uint8List(100));
      store.memory
        ..setStoreDate('s', _old)
        ..setStoreDate('p', _old);

      final mover = box.capabilities.mover! as AgeKeepingMover;
      expect(mover.keepsTimeOfSealed, isFalse);
      await mover.move('s', 's2');
      await mover.move('p', 'p2');

      expect((await box.head('s2'))!.encrypted, isTrue);
      expect((await box.head('s2'))!.lastModified.isAfter(_old), isTrue);
      expect((await box.head('p2'))!.lastModified, _old);
    }, timeout: t(10));

    test('a wrapper that passes the mover on passes the answer on', () {
      for (final (store, keeps) in <(StorageBackend, bool)>[
        (InMemoryBackend(), true),
        (_PlainMoverStore(), false),
      ]) {
        final wrapped = CapabilityWrapper(sealedBox(store), passesOn: true);
        final mover = wrapped.capabilities.mover! as AgeKeepingMover;
        expect(mover.keepsTimeOfSealed, keeps);
      }
    });
  });

  group("the kit's check of the time a move keeps", () {
    for (final mode in [EncryptionMode.required, EncryptionMode.onRequest]) {
      test('passes over a store of each kind, ${mode.name}', () async {
        expect(
          await _kitCheck(() => sealedBox(InMemoryBackend(), mode: mode)),
          CheckOutcome.passed,
        );
        expect(
          await _kitCheck(() => sealedBox(_PlainMoverStore(), mode: mode)),
          CheckOutcome.passed,
        );
      }, timeout: t(20));

      test('fails over a rewriting mover that loses the time, '
          '${mode.name}', () async {
        await expectLater(
          _kitCheck(() => sealedBox(_RewritingLosesTime(), mode: mode)),
          throwsA(isA<ConformanceFailure>()),
        );
      }, timeout: t(20));
    }

    test('fails over a plain mover that loses the time of a plain '
        'object', () async {
      await expectLater(
        _kitCheck(
          () => sealedBox(
            _PlainMoverStore(losesTime: true),
            mode: EncryptionMode.onRequest,
          ),
        ),
        throwsA(isA<ConformanceFailure>()),
      );
      await expectLater(
        _kitCheck(() => _PlainMoverStore(losesTime: true)),
        throwsA(isA<ConformanceFailure>()),
      );
    }, timeout: t(20));

    test('fails over a rewriting mover that loses the time of a sealed object '
        'alone, where the default write is plain', () async {
      await expectLater(
        _kitCheck(
          () => sealedBox(_LosesTimeOfSealed(), mode: EncryptionMode.onRequest),
        ),
        throwsA(isA<ConformanceFailure>()),
      );
    }, timeout: t(20));
  });
}

/// A rewriting store that dates anew only an object whose record the move
/// changed.
final class _LosesTimeOfSealed extends InMemoryBackend {
  @override
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) async {
    var changed = false;
    await super.moveRewritingMetadata(sourceKey, destKey, (metadata) {
      final answer = rewrite({...metadata});
      changed = answer.entries.any((e) => metadata[e.key] != e.value);
      return answer;
    });
    if (changed) _dateNow(this, destKey);
  }
}
