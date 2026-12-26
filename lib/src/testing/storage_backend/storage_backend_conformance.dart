import 'dart:async';

import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/conformance_bucket.dart';
import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/kit/report.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/capabilities_law.dart';
import 'package:cellar/src/testing/storage_backend/copy_law.dart';
import 'package:cellar/src/testing/storage_backend/damaged_object_law.dart';
import 'package:cellar/src/testing/storage_backend/dispose_law.dart';
import 'package:cellar/src/testing/storage_backend/encryption_asked_law.dart';
import 'package:cellar/src/testing/storage_backend/key_shape_law.dart';
import 'package:cellar/src/testing/storage_backend/letter_case_law.dart';
import 'package:cellar/src/testing/storage_backend/list_page_law.dart';
import 'package:cellar/src/testing/storage_backend/materialize_law.dart';
import 'package:cellar/src/testing/storage_backend/metadata_law.dart';
import 'package:cellar/src/testing/storage_backend/missing_key_law.dart';
import 'package:cellar/src/testing/storage_backend/move_law.dart';
import 'package:cellar/src/testing/storage_backend/prefix_law.dart';
import 'package:cellar/src/testing/storage_backend/read_range_law.dart';
import 'package:cellar/src/testing/storage_backend/round_trip_law.dart';
import 'package:cellar/src/testing/storage_backend/special_names_law.dart';
import 'package:cellar/src/testing/storage_backend/write_atomicity_law.dart';

/// The [StorageBackend] contract, as an executable specification.
///
/// Every backend cellar ships — the filesystem, IndexedDB, the part store and
/// the encryption layer over each — and any custom [StorageBackend] must pass
/// this suite identically. That uniformity is the entire point of the
/// interface: `on ObjectNotFoundError`, prefix listing, metadata round-trips, and range reads must mean the same
/// thing on every substrate. Divergence is a bug in the backend, not a reason
/// to loosen the contract.
///
/// The suite asserts nothing: [checks] are the individual promises and [run]
/// reports what a backend did with them.
final class StorageBackendConformance {
  /// A suite over the backends [create] makes.
  const StorageBackendConformance({
    required this.create,
    this.checkTimeout = const Duration(seconds: 30),
    this.timeFactor = 1,
    this.damageObject,
  });

  /// A fresh, empty backend for each check.
  ///
  /// Its argument is the name of the bucket the backend is built for: give it to
  /// an encryption layer, which binds every object to it. A stack with no
  /// encryption may ignore it.
  final FutureOr<StorageBackend> Function(String bucket) create;

  /// How long one check may run before it fails, on the reference
  /// machine: the one cellar's own tests are timed on.
  final Duration checkTimeout;

  /// Multiplies [checkTimeout], for a machine slower than the reference machine.
  final double timeFactor;

  /// Damages the object at a key, for the checks about a damaged object.
  ///
  /// It must make the object at `key` unreadable in a way this kind of store
  /// can really be damaged (a record overwritten with garbage, a file the
  /// system refuses to read), past the backend, so that `head` of the key throws
  /// a [StorageError] while the key is still listed and still exists. `backend`
  /// is the one [create] made for the running check, and it holds an object at
  /// `key`. It must leave every other object alone.
  ///
  /// The suite then checks that a listing keeps the entry with a null `info`
  /// beside the others; that a delete, a prefix delete and a clear remove the
  /// object; that a write, a copy and a move onto it replace it when they carry
  /// no condition; that a call with a condition fails and leaves it; and that a
  /// copy and a move of it fail and change nothing.
  ///
  /// Without it those checks answer [CheckOutcome.notApplicable].
  final FutureOr<void> Function(StorageBackend backend, String key)?
  damageObject;

  /// Every check, in order. The list is the same for every backend: a check
  /// that is about a capability answers [CheckOutcome.notApplicable] at run
  /// time.
  ///
  /// Each run of a check has its own variables, cleanups and expectations, so
  /// two checks may run at the same time when `create` gives each its own
  /// backend. A check that a timeout gave up may still be using the backend
  /// `create` gave it.
  List<ContractCheck> get checks => collectChecks(
    (suite) => storageBackendChecks(suite, create, damageObject: damageObject),
    bound: checkTimeout * timeFactor,
  );

  /// Runs every check and reports; asserts nothing.
  Future<ConformanceReport> run() =>
      reportOf('StorageBackend conformance', checks);
}

/// The tag of the checks about a platform handle, which only a backend that
/// hands one out must pass.
const String materializeTag = 'materialize';

/// The tag of the checks about a damaged object, which apply only to a suite
/// that was given a `damageObject`.
const String damagedObjectTag = 'damaged object';

/// Declares every check of the contract on [s], law by law, in the order the
/// checks have always run.
void storageBackendChecks(
  Suite s,
  FutureOr<StorageBackend> Function(String bucket) create, {
  FutureOr<void> Function(StorageBackend backend, String key)? damageObject,
}) {
  late StorageBackend backend;
  s.setUp(() async => backend = await create(conformanceBucket));

  roundTripLaw(s, () => backend);
  writeAtomicityLaw(s, () => backend);
  missingKeyLaw(s, () => backend);
  metadataLaw(s, () => backend);
  prefixLaw(s, () => backend);
  listPageLaw(s, () => backend);
  copyLaw(s, () => backend);
  moveLaw(s, () => backend);
  readRangeLaw(s, () => backend);
  s.tagged(materializeTag, () => materializeLaw(s, () => backend));
  keyShapeLaw(s, () => backend);
  disposeLaw(s, () => backend);
  letterCaseLaw(s, () => backend);
  specialNamesLaw(s, () => backend);
  capabilitiesLaw(s, () => backend);
  encryptionAskedLaw(s, () => backend);
  s.tagged(
    damagedObjectTag,
    () => damagedObjectLaw(s, () => backend, damageObject),
  );
}
