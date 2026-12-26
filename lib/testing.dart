/// The checks a backend, an encryptor or a cipher suite of the application's own
/// must pass, as code to run.
///
/// Seven suites ship here, with no test framework behind them:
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
///   last leaves one whole object, never a mix of two. Its `serialisesStreams`
///   flag says whether the stack holds a key for the whole of a streamed
///   write; no capability says it, so the caller states it.
/// - `IdentityConformance`: the etags of stored objects. An etag never repeats
///   for two states of a key, over a run of writes, metadata changes, moves
///   and deletes.
/// - `ObjectEncryptorConformance`: the `ObjectEncryptor` contract. An empty
///   plaintext is framed, a ciphertext that was cut, changed or put together
///   from two is refused, so is another encryption key, no two ciphertexts are
///   alike, the length of a ciphertext tells the plaintext size, and whole
///   objects come back. It takes an encryptor and two encryption keys, and needs
///   no backend. It cannot tell whether the cipher is secure.
/// - `CipherSuiteConformance`: the `CipherSuite` contract. Texts of every size
///   around a chunk come back, one changed bit of the ciphertext, the tag, the
///   nonce, the associated data or the key is refused, the key is copied, no
///   call leaves a trace in another, and a suite that cellar numbers gives the
///   published answers of its cipher. It needs no backend. It cannot tell
///   whether a cipher of your own is secure.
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
import 'cellar.dart' show Cellar, Lifecycle;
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
export 'src/testing/object_encryptor/object_encryptor_conformance.dart'
    show ObjectEncryptorConformance;
export 'src/testing/same_key/same_key_conformance.dart'
    show SameKeyConformance, SameKeyStack;
export 'src/testing/storage_backend/storage_backend_conformance.dart'
    show StorageBackendConformance;

/// A cellar with one bucket `main` over `PartStoreBackend(MemoryPartStore())`,
/// for tests. The caller opens and disposes it.
Cellar memoryCellar({Map<String, Lifecycle>? lifecycles, String? keyPrefix}) =>
    Cellar.withBackends(
      {'main': PartStoreBackend(store: MemoryPartStore())},
      defaultBucket: 'main',
      keyPrefix: keyPrefix,
      lifecycles: lifecycles,
    );
