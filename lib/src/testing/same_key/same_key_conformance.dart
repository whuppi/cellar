import 'dart:async';

import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/conformance_bucket.dart';
import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/kit/report.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/same_key/deletes_law.dart';
import 'package:cellar/src/testing/same_key/reads_law.dart';
import 'package:cellar/src/testing/same_key/same_key_fixture.dart';
import 'package:cellar/src/testing/same_key/streamed_write.dart';
import 'package:cellar/src/testing/same_key/writes_law.dart';

/// A stack built for [SameKeyConformance], with what the suite cannot reach
/// through the contract.
final class SameKeyStack {
  /// A stack for [SameKeyConformance]: [backend] is the backend under test.
  const SameKeyStack({required this.backend, this.checkResidue, this.dispose});

  /// The backend under test.
  final StorageBackend backend;

  /// Run after each check, once every read and write of it has ended: throws
  /// when the stack kept anything it should have released (a write temp, a
  /// record no object names, an entry it keeps per key). Null when there is
  /// nothing to look behind; the check then proves only what a caller sees.
  final Future<void> Function()? checkResidue;

  /// Disposes what the stack constructed, or null when disposing the stack is
  /// enough.
  final Future<void> Function()? dispose;
}

/// Operations on one key at the same time, over a stack built by [create].
///
/// The suite covers the reads of one key while it is overwritten, deleted or
/// removed by a prefix, and the writes of one key while another write is
/// filling. A read that has started ends on one whole object, and the write
/// that commits last leaves one whole object, never a mix of two.
///
/// A suite asserts nothing: it builds a fresh stack for each check and leaves
/// the verdict to the caller. Each run of a check has its own variables, so
/// two checks may run at the same time when [create] gives each its own stack.
/// A check that a timeout gave up may still be using the stack [create] gave
/// it.
final class SameKeyConformance {
  /// A suite over the stacks [create] makes.
  const SameKeyConformance({
    required this.create,
    required this.serializesStreams,
    this.reportsProgress = true,
    this.checkTimeout = const Duration(seconds: 30),
    this.timeFactor = 1,
  });

  /// A fresh, empty stack for each check.
  ///
  /// Its argument is the name of the bucket the stack is built for: give it to
  /// an encryption layer, which binds every object to it. A stack with no
  /// encryption may ignore it.
  final FutureOr<SameKeyStack> Function(String bucket) create;

  /// How long one check may run before it fails, on the reference
  /// machine: the one cellar's own tests are timed on.
  final Duration checkTimeout;

  /// Multiplies [checkTimeout], for a machine slower than the reference machine.
  final double timeFactor;

  /// Whether the stack holds a key from the start of a streamed write to its
  /// end, so that a second write of the key waits for the first one's stream
  /// to finish. No backend cellar ships does: each commits once, when the
  /// stream ends. With true, the checks never wait for the second writer before
  /// the first has finished, and the writer that was started later wins.
  ///
  /// Required, since no capability says it: a wrong value makes a check wait
  /// until its timeout.
  final bool serializesStreams;

  /// Whether the stack's `writeStream` calls `onProgress`. False for a
  /// backend that does not; [StreamedWrite.feedFirstHalf] still returns once
  /// the writer has asked for the next chunk, without waiting for its report.
  final bool reportsProgress;

  /// Every check, in order.
  ///
  /// Each run of a check has its own variables, cleanups and expectations, so
  /// two checks may run at the same time when `create` gives each its own
  /// stack.
  List<ContractCheck> get checks => collectChecks(
    (suite) => sameKeyChecks(
      suite,
      create,
      serializesStreams: serializesStreams,
      reportsProgress: reportsProgress,
    ),
    bound: checkTimeout * timeFactor,
  );

  /// Runs every check and reports; asserts nothing.
  Future<ConformanceReport> run() => reportOf('same key', checks);
}

/// Declares every check of operations on one key at the same time on [s].
void sameKeyChecks(
  Suite s,
  FutureOr<SameKeyStack> Function(String bucket) create, {
  required bool serializesStreams,
  required bool reportsProgress,
}) {
  late SameKeyStack built;
  late StorageBackend backend;

  s.setUp(() async {
    built = await create(conformanceBucket);
    backend = built.backend;
  });

  s.tearDown(() async {
    try {
      await built.checkResidue?.call();
    } finally {
      await (built.dispose ?? built.backend.dispose)();
    }
  });

  final fixture = SameKeyFixture(
    backend: () => backend,
    serializesStreams: serializesStreams,
    reportsProgress: reportsProgress,
  );
  writesLaw(s, fixture);
  readsLaw(s, fixture);
  deletesLaw(s, fixture);
}
