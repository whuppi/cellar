import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';

import 'package:cellar/src/testing/kit/conformance_bucket.dart';
import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/report.dart';
import 'package:cellar/src/testing/kit/suite.dart';

/// A stack built for [KeyLocksConformance]: a backend over an empty store, and
/// a way to open a second instance of that same store.
///
/// `openSecond` must return an instance that lives in another isolate or
/// process when the store is shared between them: that is the only case that
/// finds a lock which belongs to one isolate, such as a mutex in the backend,
/// or a lock the process holds for all its isolates, which a second instance
/// in the same isolate cannot tell apart from its own. A store shared only
/// inside one isolate may return a second backend of that isolate.
final class KeyLocksStack {
  /// A stack for [KeyLocksConformance]: [backend] over an empty store, and
  /// [openSecond], which opens a second instance of that same store.
  ///
  /// `openSecond` must return an instance that lives in another isolate or
  /// process when the store is shared between them: that is the only case that
  /// finds a lock which belongs to one isolate, such as a mutex in the backend,
  /// or a lock the process holds for all its isolates, which a second instance
  /// in the same isolate cannot tell apart from its own. A store shared only
  /// inside one isolate may return a second backend of that isolate.
  const KeyLocksStack({required this.backend, required this.openSecond});

  /// The backend under test.
  final StorageBackend backend;

  /// Opens a second instance of the store [backend] is over.
  final Future<StorageBackend> Function() openSecond;
}

/// The key locks a backend offers in `capabilities.keyLocks`, over a stack
/// built by [create].
///
/// Each check runs over a fresh store. A backend that offers null answers
/// [CheckOutcome.notApplicable] for every check: null is a correct answer.
/// The suite asserts nothing; it leaves the verdict to the caller, as the other
/// suites of this library do.
final class KeyLocksConformance {
  /// A suite over the stacks [create] makes.
  const KeyLocksConformance({
    required this.create,
    this.checkTimeout = const Duration(seconds: 30),
    this.timeFactor = 1,
  });

  /// A fresh stack for each check.
  ///
  /// Its argument is the name of the bucket the stack is built for: give it to
  /// an encryption layer, which binds every object to it. A stack with no
  /// encryption may ignore it.
  final FutureOr<KeyLocksStack> Function(String bucket) create;

  /// How long one check may run before it fails, on the reference
  /// machine: the one cellar's own tests are timed on.
  final Duration checkTimeout;

  /// Multiplies [checkTimeout], for a machine slower than the reference machine.
  final double timeFactor;

  /// Every check, in order.
  List<ContractCheck> get checks => collectChecks(
    (suite) => keyLocksChecks(suite, create),
    bound: checkTimeout * timeFactor,
  );

  /// Runs every check and reports; asserts nothing.
  Future<ConformanceReport> run() => reportOf('key locks', checks);
}

/// Declares every check of the key locks on [s].
void keyLocksChecks(
  Suite s,
  FutureOr<KeyLocksStack> Function(String bucket) create,
) {
  final expect = s.expect;
  StorageBackend? backend;
  StorageBackend? other;

  s.tearDown(() async {
    await other?.dispose();
    await backend?.dispose();
  });

  s.setUp(() async {
    final stack = await create(conformanceBucket);
    backend = stack.backend;
    other = await stack.openSecond();
    if (backend!.capabilities.keyLocks == null) {
      s.notApplicable('this backend offers no key locks');
    }
  });

  KeyLocks locksOf(StorageBackend b) => b.capabilities.keyLocks!;

  s.check('a shared and an exclusive hold of one key exclude each other '
      'across instances', () async {
    final a = locksOf(backend!);
    final b = locksOf(other!);
    final shared = await a.take(
      'k',
      KeyLockSpace.change,
      exclusive: false,
      wait: false,
    );
    expect(shared, isNotNull);
    final refused = await b.take(
      'k',
      KeyLockSpace.change,
      exclusive: true,
      wait: false,
    );
    expect(refused, isNull, reason: 'an exclusive hold waits for a shared one');
    await shared!.release();
    final exclusive = await b.take(
      'k',
      KeyLockSpace.change,
      exclusive: true,
      wait: false,
    );
    expect(exclusive, isNotNull);
    await exclusive!.release();
  });

  s.check('shared holds of one key run together', () async {
    final a = locksOf(backend!);
    final b = locksOf(other!);
    final one = await a.take(
      'k',
      KeyLockSpace.pins,
      exclusive: false,
      wait: false,
    );
    final two = await b.take(
      'k',
      KeyLockSpace.pins,
      exclusive: false,
      wait: false,
    );
    expect(one, isNotNull);
    expect(two, isNotNull, reason: 'a second shared hold is not refused');
    await one!.release();
    await two!.release();
  });

  s.check(
    'the change space and the pins space of one key never meet',
    () async {
      final a = locksOf(backend!);
      final b = locksOf(other!);
      final change = await a.take(
        'k',
        KeyLockSpace.change,
        exclusive: true,
        wait: false,
      );
      final pins = await b.take(
        'k',
        KeyLockSpace.pins,
        exclusive: true,
        wait: false,
      );
      expect(change, isNotNull);
      expect(pins, isNotNull, reason: 'a change hold does not hold a pin');
      await change!.release();
      await pins!.release();
    },
  );

  s.check('a holder may call the backend on the key it holds', () async {
    final held = await locksOf(backend!)
        .take('k', KeyLockSpace.change, exclusive: true, wait: false);
    expect(held, isNotNull);
    final bytes = Uint8List.fromList([1, 2, 3]);
    await backend!.write('k', bytes);
    expect((await backend!.read('k')).length, 3);
    await held!.release();
  });

  s.check(
    'a release twice does nothing, and a dispose releases no hold',
    () async {
      final a = locksOf(backend!);
      final b = locksOf(other!);
      final first = await a.take(
        'k',
        KeyLockSpace.change,
        exclusive: true,
        wait: false,
      );
      expect(first, isNotNull);
      await first!.release();
      await first.release();
      final held = await a.take(
        'k',
        KeyLockSpace.change,
        exclusive: true,
        wait: false,
      );
      expect(held, isNotNull, reason: 'a released hold is free');
      await backend!.dispose();
      final refused = await b.take(
        'k',
        KeyLockSpace.change,
        exclusive: true,
        wait: false,
      );
      expect(refused, isNull, reason: 'a dispose releases no hold');
      await held!.release();
      final free = await b.take(
        'k',
        KeyLockSpace.change,
        exclusive: true,
        wait: false,
      );
      expect(free, isNotNull, reason: 'a hold released after dispose frees it');
      await free!.release();
    },
  );

  s.check(
    'two exclusive takes in one instance: the second is refused',
    () async {
      final a = locksOf(backend!);
      final first = await a.take(
        'k',
        KeyLockSpace.change,
        exclusive: true,
        wait: false,
      );
      expect(first, isNotNull);
      final second = await a.take(
        'k',
        KeyLockSpace.change,
        exclusive: true,
        wait: false,
      );
      expect(
        second,
        isNull,
        reason: 'a hold of one instance excludes a second take of the same key',
      );
      await first!.release();
    },
  );

  s.check(
    'a take that waits is granted once the other instance releases',
    () async {
      final held = await locksOf(backend!)
          .take('k', KeyLockSpace.change, exclusive: true, wait: false);
      expect(held, isNotNull);
      final waiting = locksOf(other!)
          .take('k', KeyLockSpace.change, exclusive: true, wait: true);
      for (var turn = 0; turn < 3; turn++) {
        await eventLoopTurn();
      }
      await held!.release();
      final granted = await waiting;
      expect(
        granted,
        isNotNull,
        reason: 'the released lock is granted to the wait',
      );
      await granted!.release();
    },
  );
}
