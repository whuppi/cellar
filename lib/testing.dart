/// The checks a backend or a cipher suite of the application's own must pass, as
/// code to run.
///
/// Six suites ship here, with no test framework behind them:
///
/// - `StorageBackendConformance`: the `StorageBackend` contract. Round trips,
///   missing keys, metadata, listing, copy and move, ranges, key conflicts and
///   disposal mean the same thing on every backend.
/// - `ConditionsConformance`: conditional changes (`ifAbsent`, `ifMatch`) and
///   the etags they rest on, over a stack that checks them or one that
///   refuses them.
/// - `KeyLocksConformance`: the locks on keys (`capabilities.keyLocks`) that
///   hold between two instances of one store. A backend that offers none
///   passes every check as not applicable.
/// - `SameKeyConformance`: operations on one key at the same time. A read
///   that has started ends on one whole object, and the write that commits
///   last leaves one whole object, never a mix of two. Its `serializesStreams`
///   flag says whether the stack holds a key for the whole of a streamed
///   write; no capability says it, so the caller states it.
/// - `IdentityConformance`: the etags of stored objects. An etag never repeats
///   for two states of a key, over a run of writes, metadata changes, moves
///   and deletes.
/// - `CipherSuiteConformance`: the `CipherSuite` contract. Texts of every size
///   around a chunk come back, one changed bit of the ciphertext, the tag, the
///   nonce, the associated data or the key is refused, the key is copied, no
///   call leaves a trace in another, and a suite that cellar numbers gives the
///   published answers of its cipher and the published bytes of cellar's seal
///   format. It needs no backend. It cannot tell whether a cipher of your own
///   is secure.
///
/// A suite asserts nothing. It builds a fresh backend for each check, runs the
/// check, and leaves the verdict to the caller, in one of two ways. A report,
/// for one test or one script:
///
/// ```dart
/// final report = await StorageBackendConformance(
///   create: (_) => MyBackend(),
/// ).run();
/// expect(report.passed, isTrue, reason: report.toString());
/// ```
///
/// Or one test per check, so a failure names the check:
///
/// ```dart
/// final suite = StorageBackendConformance(create: (_) => MyBackend());
/// for (final check in suite.checks) {
///   test(check.name, check.run);
/// }
/// ```
///
/// Every suite gives `create` the name of the bucket it builds the stack for. A
/// stack with no encryption may ignore it. An encryption layer binds each object
/// to its bucket's name, so it takes it:
///
/// ```dart
/// create: (bucket) => EncryptedBackend(
///   inner: MyBackend(),
///   bucket: bucket,
///   encryption: encryption,
/// )
/// ```
///
/// Each run of a check has its own variables, cleanups and expectations, so
/// two checks may run at the same time when `create` gives each its own
/// backend. A check that a timeout gave up may still be using the backend
/// `create` gave it.
///
/// A check that is about something the backend does not offer, a mover or a
/// file handle, completes with `CheckOutcome.notApplicable` and counts as
/// passed in a report.
///
/// `StorageBackendConformance` takes a `damageObject`, which makes an object of
/// your store unreadable. With it the suite checks that a damaged object can
/// always be listed, deleted and replaced; without it those checks complete with
/// `CheckOutcome.notApplicable`.
///
/// The suites check one live backend. They prove nothing about what survives a
/// restart, a crash or a second process. A later minor may add checks to a
/// suite; a backend that passed may then fail until it keeps the new promise.
library;

import 'backend.dart' show PartStoreBackend;
import 'cellar.dart'
    show
        BucketConfig,
        Cellar,
        CellarEncryption,
        LifecycleFailure,
        StorageNotice,
        defaultBucketName;
import 'src/testing/fakes/memory_part_store.dart' show MemoryPartStore;

export 'src/testing/cipher_suite/cipher_suite_conformance.dart'
    show CipherSuiteConformance;
export 'src/testing/conditions/conditions_conformance.dart'
    show ConditionsConformance, ConditionsStack;
export 'src/testing/key_locks/key_locks_conformance.dart'
    show KeyLocksConformance, KeyLocksStack;
export 'src/testing/fakes/memory_part_store.dart' show MemoryPartStore;
export 'src/testing/identity/identity_conformance.dart'
    show IdentityConformance;
export 'src/testing/kit/contract_check.dart' show CheckOutcome, ContractCheck;
export 'src/testing/kit/report.dart'
    show CheckResult, ConformanceFailure, ConformanceReport;
export 'src/testing/same_key/same_key_conformance.dart'
    show SameKeyConformance, SameKeyStack;
export 'src/testing/storage_backend/storage_backend_conformance.dart'
    show StorageBackendConformance;

/// A `Cellar` that keeps everything in memory, for an application's own tests.
/// The caller opens and disposes it, and nothing outlives it.
///
/// It takes what the standard constructor takes, so a test can give it the
/// configuration of the application: the same [buckets], [defaultBucket],
/// [keyPrefix] and [encryption]. The lifecycle, the encryption mode and the
/// checksum settings of each `BucketConfig` hold as they do in a store on disk.
/// `excludeFromBackup`, `durability` and `Lifecycle.purgeable` have nothing to
/// act on in memory and are ignored. Volumes and file handles need a real
/// store: they throw `CapabilityMissingError` here.
///
/// [onLifecycleError], [onNotice] and [trustedNow] are those of `Cellar`.
Cellar memoryCellar({
  Map<String, BucketConfig>? buckets,
  String defaultBucket = defaultBucketName,
  String? keyPrefix,
  CellarEncryption? encryption,
  void Function(LifecycleFailure failure)? onLifecycleError,
  void Function(StorageNotice notice)? onNotice,
  Future<DateTime?> Function()? trustedNow,
}) {
  final configs = buckets ?? {defaultBucket: const BucketConfig()};
  return Cellar.withBackends(
    {
      for (final MapEntry(key: name, value: config) in configs.entries)
        name: PartStoreBackend(
          store: MemoryPartStore(),
          checksum: config.checksum,
          verifyReads: config.verifyReads,
        ),
    },
    defaultBucket: defaultBucket,
    keyPrefix: keyPrefix,
    encryption: encryption,
    lifecycles: {
      for (final MapEntry(key: name, value: config) in configs.entries)
        name: ?config.lifecycle,
    },
    encryptionModes: {
      for (final MapEntry(key: name, value: config) in configs.entries)
        name: config.encryptionMode,
    },
    onLifecycleError: onLifecycleError,
    onNotice: onNotice,
    trustedNow: trustedNow,
  );
}
