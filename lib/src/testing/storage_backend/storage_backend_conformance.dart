import 'dart:async';

import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/kit/report.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/capabilities_law.dart';
import 'package:cellar/src/testing/storage_backend/copy_law.dart';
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
    this.checkBound = defaultCheckBound,
    this.timeFactor = 1,
  });

  /// A fresh, empty backend for each check.
  final FutureOr<StorageBackend> Function() create;

  /// How long one check may run before it fails, at a desk.
  final Duration checkBound;

  /// Multiplies [checkBound], for a machine slower than a desk.
  final double timeFactor;

  /// Every check, in order. The list is the same for every backend: a check
  /// that is about a capability answers [CheckOutcome.notApplicable] at run
  /// time.
  ///
  /// Each run of a check has its own variables, cleanups and expectations, so
  /// two checks may run at the same time when `create` gives each its own
  /// backend. A check that a timeout gave up may still be using the backend
  /// `create` gave it.
  List<ContractCheck> get checks => collectChecks(
    (suite) => storageBackendChecks(suite, create),
    bound: checkBound * timeFactor,
  );

  /// Runs every check and reports; asserts nothing.
  Future<ConformanceReport> run() =>
      reportOf('StorageBackend conformance', checks);
}

/// The tag of the checks about a platform handle, which only a backend that
/// hands one out must pass.
const String materializeTag = 'materialize';

/// Declares every check of the contract on [s], law by law, in the order the
/// checks have always run.
void storageBackendChecks(Suite s, FutureOr<StorageBackend> Function() create) {
  late StorageBackend backend;
  s.setUp(() async => backend = await create());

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
}
