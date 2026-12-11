# cellar — Architecture

> **Type:** architecture · **Scope:** cellar · **Status:** SHIPPED · **Last verified:** 2026-12-03

How the package is wired. Two barrels, two backends, two decorators,
one facade; one conformance contract pinning them all, on the VM and in
real Chrome. For capability status see
[`CAPABILITY_ROADMAP.md`](CAPABILITY_ROADMAP.md); for maintenance
recipes see [`UPDATING.md`](UPDATING.md).

cellar is an app-private object store: bytes by key, one API on iOS,
Android, macOS, Windows, Linux, web — and servers. Pure Dart: no
Flutter SDK, no plugins (Flutter apps front it with
`package:cellar_flutter`, which resolves storage roots via
path_provider and re-exports this API; [How and where](#how-and-where)
says which code belongs to which package). It is not a database (no
queries beyond prefix listing), not a file picker, not a sharing tool —
for "give a file to the user," use device_io.

The sections run from the contract to the file tree, then through the
mechanisms, then to the CI and the tests. Each section says a thing once
and names the file, type or test that holds it. A number that can change
is not copied here: the name of what holds it is. A fact that lives in
two files (a string a test pins) names both files and the test that
compares them.

---

## The contract

Eleven guarantees. Every decision in this document serves one of them.
Each names the test, or says that none exists.

1. **One interface, every backend.** `StorageBackend`
   (`lib/src/core/storage_backend.dart`) is the whole surface a store
   implements: buffered, stream and range reads and writes, metadata,
   listing, copy, delete and `dispose`. Every method is
   implementable by every backend — filesystem, IndexedDB, both
   decorators, and anything you implement. A thing that can't honor that
   is a capability, a value beside the contract: `StorageBackend.capabilities`
   (`BackendCapabilities`, see [Capabilities](#capabilities)) holds the
   object to call for each one, or null when the backend cannot. Volumes
   and handles (`materialize`) are the shipped examples. Absence is declared,
   never thrown from inside an operation, and the layer the application
   talks to turns a call that needs a missing capability into one error,
   `CapabilityMissingError`. Nobody asks what type a backend
   is. Held by `StorageBackendConformance` in
   `lib/src/testing/storage_backend_conformance.dart`, which
   `runStorageBackendConformance` runs in every runner, and, for each stack the
   package builds, by the capability tests of `test/batteries/stack_battery.dart`,
   `test/platform/native/file_system_volumes_battery.dart` and
   `test/platform/web/volumes_battery.dart`.
2. **Keys are a grammar, not paths.** `/`-separated segments matching
   `[a-zA-Z0-9][a-zA-Z0-9._-]*`; no traversal, no leading/trailing or
   doubled `/`, no Windows-unsafe characters. `validateKey` /
   `validatePrefix` (exported) are the single source of the rules.
   Routing is by bucket and encryption is per-write via `WriteOptions`,
   never by what a key looks like. Two rules go beyond the grammar, and both
   are the same on every platform (see [The key rule](#the-key-rule)):
   a write refuses a key with a segment that names one of cellar's own
   filesystem files (`validateKeyForWrite`, `InvalidKeyError`), and a write
   refuses a key that would be both an object and a folder of objects
   (`KeyConflictError`). Reads, `head`, `exists`, deletes and listings
   refuse neither, so an object stored under such a key by an older version
   stays reachable. Held by `test/batteries/core_battery.dart`, by
   `test/batteries/key_namespace_battery.dart` (the first rule and the
   conflict through the facade, over every stack, the filesystem and the
   browser), and by the "a key is never both an object and a folder of
   objects" group of `storage_backend_conformance.dart`, which every backend runs.
3. **Prefixes are raw string prefixes, S3-style.** `list('photos')`
   matches `photos/a` AND `photos_old/b`; end with `/` to scope to a
   pseudo-directory. Same rule on every backend. Held by the "raw
   string-prefix contract" group of `storage_backend_conformance.dart`.
4. **Stream-first, constant memory.** `writeStream`/`readStream` are
   the primary paths; buffered `write`/`read` are small-file sugar.
   `readRange` touches only the overlapping chunks (encrypted and
   chunked included). Nothing reads a whole object to do part of a job,
   and nothing has to hold a whole bucket: `list` returns every object under
   a prefix at once and suits a small bucket, while `listPage` is the way to
   enumerate a large one. A page holds at most `limit` entries and a cursor
   for the rest. It promises that an object that exists for the whole walk
   is returned exactly once, however small the limit. It promises no order,
   no minimum page size (a page may hold fewer entries than `limit`, or
   none, while its cursor is not null), and no sizes beyond the stored
   bytes: an entry's size is what the object occupies in the store, an
   encrypted object's as stored, because the plaintext size is in metadata
   and reading metadata is what makes `list` slow. An object written,
   replaced or deleted while a walk runs may be seen or missed. A cursor is
   opaque and means something only to the backend that made it, for the
   same prefix; any other is an `ArgumentError`, as is a limit below 1.
   Held by the `readRange` group and the `listPage` group of
   `storage_backend_conformance.dart`, run on every backend and stack of both
   runners.
5. **Typed errors end to end.** The sealed `StorageError` family
   (`lib/src/core/errors.dart`) is the only failure vocabulary.
   Not-found is decided by existence, not by exception subtype, so
   dart:io-compatible backends behave identically. Nothing is silently
   swallowed. A write refused for lack of space is a `StorageFullError`
   (a `WriteError`); on web, any failed write is a `WriteError`, never a
   bare `StateError`. A store that cannot be read is a `ReadError`, and a
   missing key is still a `ObjectNotFoundError`, decided by existence. No
   `FileSystemException` and no `StateError` that reports a storage failure
   reaches a caller of either backend: on the filesystem two private
   wrappers of `FileSystemBackend` (`_writing` and `_reading`) are the only
   place a `FileSystemException` becomes a `StorageError`, and every public
   method runs in one; the error number for "the disk is full" is the
   operating system's own, answered by `FileSystemOs.isStoreFull`. What
   stays a plain throw is a caller's mistake: the dispose guard's
   `StateError`, an `ArgumentError`, and the error of a stream the caller
   supplied. An error names the key the CALLER used, never a record of a
   decorator's own: a `StorageError` from the store below that names an
   object's `k__manifest` or `k__g3__c7` is rethrown by `ChunkedBackend`
   (`_naming`, and `_namingPrefix` for `list` and `deletePrefix`, which
   report the prefix) as the same type with the caller's key, and the
   original failure as its `cause` when the type has none (`rekeyed` in
   `lib/src/core/error_keys.dart`; a `KeyConflictError` also maps the record
   it names in `conflictsWith` to its object). The tenant prefix of a
   `StorageScope` (and of a `Cellar` with a `keyPrefix`) is how it stores
   keys, never something a caller sees: every call of the scope that reaches
   the backend runs in one wrapper (`_forCaller`, and `_forCallerStream` for a
   stream), which rethrows any `StorageError` whose key lies under the prefix
   as the same error, with its type, cause and stack, naming the key the caller
   wrote (`rekeyed`; a `KeyConflictError` maps both its keys). A call across
   two scopes (`copyToScope`, `copyVolumeToScope`) names a source key by
   the source scope and a destination key by the destination scope. An error
   whose key is not under the prefix passes through as it is, and a scope with
   no prefix adds nothing to the call. The errors the scope raises itself name
   the caller's key already. Held by the "errors name the caller's key" group of
   `scope_battery.dart`; `EncryptedBackend` passes keys through
   and rekeys only the plaintext copy of `materialize`. A materialized
   copy that fails on the filesystem is a write of the key: a full disk
   is a `StorageFullError`. Held by `core_battery.dart`, the "missing key"
   and "copy" groups of `storage_backend_conformance.dart`,
   `test/platform/native/file_system_errors_battery.dart` (every mutation of
   every write path fails once, and every read path), the "an error names
   the key the caller used" groups of `chunked_commit_battery.dart` and
   `encrypted_battery.dart`, and the "a full store is typed", "a failure
   outside a write transaction is typed" and "a callback that throws
   settles its call" groups of
   `test/platform/web/indexed_db_commit_battery.dart`.
6. **Writes are atomic.** Every filesystem body write (`write`,
   `writeStream`, `copy`) fills a randomly named temp
   beside the key and renames it over the key, so a process killed at any
   point leaves the old body or the new one, whole, and never truncates a
   body in place; on Windows the rename replaces in one step. A returned
   filesystem write is stored to the bucket's durability level: the temp's
   data is flushed before the rename, and the key's folder (and the parent
   of each folder the write created) is flushed after it. A returned
   delete flushes its folder, so it does not come back. A leftover
   temp is removed by `sweepTombstones` once it is a day old. IndexedDB
   chunked writes are generation-tagged so a torn write never mixes
   generations; a failed stream leaves the previous object fully intact.
    A returned IndexedDB write is stored: each record write, delete,
    copy and metadata change runs in one transaction and returns when
    that transaction has completed, not when one of its requests has
    succeeded (**The IndexedDB write transaction**). Held by
    `test/platform/web/indexed_db_commit_battery.dart`.
    The chunk layer changes an object in one step where the bytes are in
    hand, deletes only records that are exactly an object's own, and leaves
    no leftover a later write cannot reclaim (**The chunk layer**). Held by
    `test/batteries/chunk_records_battery.dart`,
    `test/batteries/chunked_commit_battery.dart`,
    `test/batteries/chunked_atomic_battery.dart` and the "chunk layer over
    the browser" group of `test/platform/web/indexed_db_commit_battery.dart`.
    A metadata change keeps the object's `lastModified` on every backend,
    held by the "does not move lastModified" case of
    `storage_backend_conformance.dart`.
   Process kills are tested at every mutation, and power cuts over every
   disk state the fake disk allows after each mutation (limits in
   **Durability mechanics**). A flush that fails fails the write and is
   never retried. Metadata lives in sidecars so `head` and `list` never
   parse bodies.
   **Metadata never lies about its body.** `head` and `list` return the
   content type and metadata that were written with the bytes that are
   there now, or, when a crash interrupted a replace, those written with
   the bytes before it. Never a mix of the two, never torn, never those of
   a body that is gone. Held by
   `test/platform/native/file_system_sidecar_battery.dart`, which runs every
   write path over every prior state of the key at every crash point.
   Every string cellar persists (directory, database and store names,
   metadata keys, sidecar filenames) is frozen, so a rename cannot orphan
   stored data. Held by the "failed writeStream" group of
   `storage_backend_conformance.dart`,
   `test/platform/native/file_system_kill_battery.dart`,
   `test/platform/native/file_system_power_cut_battery.dart`,
   `test/platform/native/file_system_flush_calls_battery.dart`,
   `test/platform/native/file_system_partial_state_battery.dart`,
   `test/platform/native/file_system_sidecar_battery.dart` and
   `test/platform/native/frozen_strings_battery.dart`.
7. **Creator disposes.** A backend disposes only what it constructed.
   Decorators never dispose the backend they wrap; `Cellar.dispose()`
   disposes the backends it built and leaves `withBackends`-provided
   ones to the caller. After `dispose`, every operation throws
   `StateError` (`DisposeGuard`, `lib/src/core/dispose_guard.dart`). Held
   by the "dispose" group of `storage_backend_conformance.dart` and
   `cellar_battery.dart`.
8. **No cryptography shipped.** Encryption is a seam: the app
   implements `ObjectEncryptor` + `EncryptionKeyResolver`, and the
   `EncryptedBackend` decorator applies them with streaming chunks and
   per-chunk MACs. Encrypted files are self-describing (magic header);
   identifying a file never consults external state. An encrypted streamed
   write is one commit of the inner backend: its plaintext size is not known
   until the stream ends, but follows from the stored length and the chunk
   size, which the encryptor's header carries before the first byte is
   stored, so that chunk size goes into the commit's metadata
   (`cellar.encryptionChunkSize`) and `head` and `list` derive the size with
   no byte read. An encryptor may choose its own chunk size: the stored one
   is the header's. An object an older version stored (a size in
   `originalSize`, or no size at all) is read as before. Held by
   `test/batteries/encrypted_battery.dart` and
   `test/batteries/encrypted_one_commit_battery.dart`, which run against a
   fake encryptor from `test/harness/`.
9. **Operations on one key at the same time are safe on one machine for the
   filesystem, across every window and worker of the origin for IndexedDB in
   a secure context, and inside one process for everything else.** On the
   filesystem every instance on the machine that uses the bucket's folder, a
   second isolate or a second process included, is coordinated by lock files
   (**The commit lock**), and every commit has a time of its own
   (**The bucket's clock**). A conditional change (`ifAbsent`, `ifMatch`) is
   checked inside that commit, under the same locks (**Etags and
   conditions**). On the web, every change of one object (a write, a delete,
   a metadata change, a move, the cleanup readers owe) is held to the
   manifest it was decided from, so two instances on one database, in two
   tabs, never lose each other's change: a conditional change is exact, and
   an unconditional one reads again and lands whole. Over IndexedDB in a
   secure context, every operation is atomic against every other window and
   worker of the origin on the same store (**Two tabs on one store**): a read
   finishes on the object it started on, or with `ObjectNotFoundError` when a
   prefix delete removed it; a streamed write that a prefix delete crossed
   fails with `WriteError`; the last commit wins whole; chunks kept for
   another tab's reader are removed by the next commit or delete of the key,
   or by the next sweep. A page with no Web Locks coordinates only inside
   one instance, and says so once. Inside one backend instance: each
   mutation of a key lands
   whole, and the last one to commit wins, with its own bytes, content
   type and metadata together; a read that has started sees one object
   from start to end, the one it started on, even when the key is
   overwritten or deleted meanwhile; a long fill never holds a key, since
   a stream being written takes no lock while it fills and only the commit
   is serialised (the exceptions are a streamed write through the
   encryption layer, which holds its key until its stream ends, and a
   chunk-layer `move`, which holds both keys from the read of its source to
   the end of its commit); and `deletePrefix` while a write under it is
   filling leaves the key with no object or a whole one, the write failing
   with `WriteError`, never an unreadable object. A `deletePrefix` holds
   every key under its prefix (`KeyQueue.runPrefix`), so a commit of one
   lands before the delete starts or after it ends, and a write that starts
   while the delete runs starts after it, on every stack (a streamed write,
   `copy` on the filesystem passes through the queue
   once before it creates its folder and temp). A buffered filesystem write
   holds its key for its short fill, since its bytes are in memory. The encryption layer
   serialises every change of one key, but `deletePrefix` through it takes
   no queue, since it would wait for a stream: a streamed write that a
   prefix delete crosses ends as the inner backend's own streamed write
    does (over the chunk layer, with `WriteError`).
   Encrypted reads see one object too: `readStream` and
   `read` consume one read of the inner object and cut it into chunks
   themselves, and `readRange`, which needs several inner calls, is checked
   against the inner head before and after and starts over (at most four
   attempts, then `ReadError`) when the object changed under it. Held by
   `test/batteries/key_queue_battery.dart` (the per-key queue) and
   `test/batteries/same_key_battery.dart`, run over every stack, and, for
   the instances of one machine, `test/platform/native/file_system_two_instances_battery.dart`,
   `file_system_lock_battery.dart` and `stress/file_system_soak_battery.dart`. The
   limits: a filesystem with no file locks (a network share), two
   processes on one chunk-layer store, and a browser page with no Web Locks are
   not covered; `patchMetadata` on native is still a read followed by a write,
   so two patches of one key at once can lose one of them; and a stream
   that never ends keeps its temp or its chunks (and, through the encryption
   layer, its key) until the process ends.
10. **No `kIsWeb` in consumer code.** Every method works on every
    backend; where a platform genuinely can't deliver a behavior (e.g.
    `inCacheRoot` on web), the parameter is accepted and the no-op is
    documented. The one exception is `Cellar.atPath` — native-only by
    definition (the dev brought a filesystem path), throwing
    `UnsupportedError` at `open()` on web so misuse fails loud. Held by
    `test/platform/native/cellar_at_path_battery.dart` for the native side;
    no test holds the web throw.
11. **A caller's metadata cannot touch cellar's.** A layer keeps its own
    facts in the metadata map of the layer below, so what one layer is
    given as "the caller's metadata" is the application's plus the names of
    every layer above it. Each layer therefore owns its names and no
    others: `chunkedMetadataNames` and `encryptedMetadataNames` in
    `lib/src/core/reserved_metadata.dart`, whose stored spellings are
    frozen. A layer writes its names after what it was given, so nothing
    from above can replace them; it removes them from every `ObjectInfo` it
    returns (the encryption layer's answer leaves as `ObjectInfo.encrypted`);
    and it refuses its own with an `ArgumentError` that names the key and
    the layer, never another layer's. The application's names are checked
    once, at the top: `Cellar` and `StorageScope` call `validateMetadata`,
    which refuses every reserved name and every name that begins `cellar.`
    (`reservedMetadataPrefix`, held for names a later version adds). So
    what a caller reads is what a caller wrote, and reading metadata and
    writing it back always works. Held by the "reserved metadata names" and
    "validateMetadata" groups of `core_battery.dart`, the "Caller metadata
    over every stack", "Reserved metadata names at the facade" and "Each
    layer refuses only its own names" groups of `stack_battery.dart`, and a
    guard in `make test-guards` that these names are strings in no other
    file of `lib/`.

---

## Glossary

One name per concept. A name in this table means the same thing in the
code, the tests and every document; a word that names one thing here is
never used for another.

| Name | Meaning |
|---|---|
| backend | A class implementing `StorageBackend` over one storage system: `FileSystemBackend`, `IndexedDbBackend`, a decorator, or one an app writes (`lib/src/core/storage_backend.dart`). |
| decorator | A backend that wraps another backend and adds one behavior: `ChunkedBackend`, `EncryptedBackend` (`lib/src/decorators/`). |
| facade | `Cellar`: the type apps use. It holds one backend per bucket and adds buckets, key prefixes, lifecycle and change events (`lib/src/cellar/cellar.dart`). |
| bucket | A name with optional rules attached (`BucketConfig`, `lib/src/cellar/bucket_config.dart`). Backends do not know buckets; the facade routes by them. |
| etag | `ObjectInfo.etag`: an opaque string that names one state of an object, the token of a conditional change (`ifMatch`). |
| error | A failure that can happen at run time is a subtype of the sealed `StorageError` and is meant to be caught; a programmer's mistake is a real `Error` outside it (see [Errors](#errors)). |
| keyPrefix | One namespace applied to the whole cellar, stamped on the way in and stripped on the way out. |
| scope | `StorageScope` (`lib/src/cellar/storage_scope.dart`): the view of one backend that applies the key prefix and speaks scope-relative keys. |
| object | Bytes stored under a key, with metadata; described by `ObjectInfo` (`lib/src/core/object_info.dart`). |
| filesystem | The files and folders the operating system keeps, and one of them where its rules matter: whether it has file locks, whether a rename stays inside it, what a flush asks of it. A network share is a filesystem. One word, never "file system". |
| disk | The hardware under a filesystem: where a flush makes data arrive, the cache it keeps, the room it has. Never "drive", except in a vendor's own words. |
| volume | A space inside a bucket that an engine opens in place and rewrites, never an object. Sealed type `Volume` (`lib/src/core/volume.dart`); capability `VolumeHost`; the doors are `Cellar.volumes` and `StorageScope.volumes` (`lib/src/cellar/volumes.dart`). |
| incarnation | The identity a volume gets when it is made: a random id in the folder name on native and in the database name on web. A delete removes it, and a later `create` makes a new one. |
| capability | Something a backend may lack, offered as a field of `BackendCapabilities` (`lib/src/core/backend_capabilities.dart`): the object to call, or null (`volumes`, `chunkStore`, `mover`, `storedBytes`, `verifier`, `materializer`, `persistence`; `conditions` is a bool). Read from `StorageBackend.capabilities`, never found by a type test. A call that needs a missing one throws `CapabilityMissingError`. |
| persistence | Whether the system may delete a bucket's bytes on its own, as the enum `StoragePersistence` (`lib/src/core/storage_persistence.dart`): `persistent` (only the user or the application deletes them), `bestEffort` (the system may delete them to free space) or `unknown` (cellar cannot tell). Asked with `Cellar.persistence`, requested with `Cellar.requestPersistence`. |
| PersistencePermission | The capability behind `persistence` (`lib/src/core/storage_persistence.dart`), offered as `capabilities.persistence`: `state()` reads what holds now and `request()` asks the system for the grant. `IndexedDbBackend` offers one over `navigator.storage`; a refusal is `bestEffort`, never an error. |
| world | One of the two runtime targets: native (`dart.library.io`) or web (`dart.library.js_interop`). |
| durability level | `Durability` (`lib/src/core/durability.dart`), set per bucket: `relaxed` keeps every object whole through a power cut but may lose the last writes; `strict` also keeps every write that has returned. |
| seam | A place where one concern is isolated behind an interface. `FileSystemOs` (`lib/src/backends/file_system/os/file_system_os.dart`) is the OS seam. |
| roots | `StorageRoots` (`lib/src/cellar/storage_roots.dart`): the caller-supplied support and cache directories of a native cellar: the app's answer to "where" ([How and where](#how-and-where)). |
| lifecycle | `Lifecycle` (`lib/src/cellar/lifecycle.dart`): the eviction rules of one bucket. |
| inCacheRoot | `Lifecycle.inCacheRoot`: the bucket's folder is under `StorageRoots.cache` when true and under `StorageRoots.support` when false, on every native platform. The platform decides what it does with its cache folder. |
| materialize | Turning a key into a handle a platform tool can use: a `MaterializedFile` on native (`path`, never null, and `uri` as a `file:` URI), a `MaterializedUri` on web (`uri`, a Blob URL of a file of the origin private file system), both under the sealed `MaterializedObject` (`lib/src/core/materialized_object.dart`). A capability, `ObjectMaterializer` (`lib/src/core/object_materializer.dart`) offered as `capabilities.materializer`, never a method of `StorageBackend`. |
| battery | A test suite, a library with no `main` that exposes one function, that no file names as its own entry point: platform-blind ones in `test/batteries/`, the rest under `test/platform/` and `test/stress/`. The conformance and conditions batteries there are adapters: the checks are in `lib/src/testing/`; the same-key battery is an adapter plus the probes of cellar's own layers. |
| runner | A `*_test.dart` entry under `test/runners/` that executes batteries in one world. |
| conformance | The exam every backend passes: `StorageBackendConformance` (`ConditionsConformance` for conditional changes, `SameKeyConformance` for operations on one key at the same time), the checks in `lib/src/testing/`, exported by `package:cellar/testing.dart`. The adapters `runStorageBackendConformance`, `runConditionsBattery` and `runSameKeyBattery` in `test/batteries/` run them as one test per check. |

---

## The file tree

Alpha-sorted as the IDE shows it (folders first); the order is the
reading order. Three entrypoints in `lib/`, no kitchen-sink barrel:

```
lib/
  cellar.dart                ← the Cellar facade (most apps import this)
  cellar_lowlevel.dart       ← backend assembly kit (compose your own stack)
  testing.dart               ← the checks for a backend of your own (no test framework)
  src/
    backends/                ← the real backends, nothing else
      file_system/
        file_system_backend.dart          ← conditional switch — import this
        file_system_backend_native.dart   ← the dart:io impl, OS-BLIND
        file_system_backend_stub.dart     ← web stub (mirrors the surface)
        os/                               ← the FileSystemOs seam (see **The platform seam**)
          file_system_os.dart             ← the port + POSIX default + current()
          apple_backup_exclusion.dart     ← backup exclusion via CFURL FFI, iOS and macOS
          ios_file_system_os.dart         ← the iOS flush and lock numbers
          macos_file_system_os.dart       ← the macOS flush and lock numbers
          windows_file_system_os.dart     ← tombstoned deletes + rename-over
      indexed_db/
        indexed_db_backend.dart           ← switch · _web impl · _stub
        browser_persistence.dart          ← BrowserPersistence, pure Dart
        browser_storage.dart              ← reads navigator.storage (web only)
    cellar/                   ← the product: facade + config + machinery
      default_backend/        ← what the plain Cellar() builds:
                                FileSystemBackend on native, IndexedDB on web
      bucket_config.dart      ← per-bucket config form + name validation
      cellar.dart             ← the facade (three constructors, one lifecycle)
      cellar_change.dart      ← the events on `Cellar.changes`
      cellar_encryption.dart  ← encryption config form
      lifecycle.dart          ← eviction rules + factory shortcuts
      lifecycle_runner.dart   ← the timer + eviction pass
      persistence_notice.dart ← whether open tells that storage may be deleted
      storage_roots.dart      ← the caller-supplied support and cache roots
      storage_scope.dart      ← tenant prefixing; results are scope-relative
    core/                     ← the contract every backend implements
      backend_capabilities.dart · chunk_store.dart
      dispose_guard.dart · volume.dart · volume_host.dart
      errors.dart · key_validation.dart · materialized_object.dart
      object_info.dart · object_materializer.dart · storage_backend.dart
      storage_persistence.dart · write_options.dart
    decorators/               ← wrap any backend
      chunked/                ← chunk-and-manifest (fixed-size records)
      encrypted/              ← transparent encryption + the two BYO interfaces
      forwarding/             ← ForwardingBackend, the base for your own decorator
    testing/                  ← the checks a backend of your own must pass
      storage_backend_conformance.dart ← the StorageBackend contract, as checks
      conditions_conformance.dart      ← ifAbsent, ifMatch and etags, as checks
      same_key_conformance.dart        ← operations on one key at the same time, as checks
      contract_check.dart · report.dart ← ContractCheck, ConformanceReport
      suite.dart · expect.dart  ← the kit: collector, expect and the matchers
test/                         ← batteries, runners, platform suites (see Test architecture)
example/
  main.dart                   ← the runnable tour; its output is pinned by test-example
  README.md
tool/                         ← scripts; the stamped ones are listed in
                                stamped-files.txt
  analyze_core.sh             ← suppression-comment ban + dart analyze (stamped)
  lint_shell.sh               ← shellcheck + bash 3.2 scan (stamped)
  platforms_gate.sh           ← pana platform attribution (stamped)
  verify_web_gate.sh          ← the web gate for a Flutter example (stamped)
  verify_web_gate_dart.sh     ← the web gate for a pure Dart showcase (stamped)
  upgrade_pana.sh             ← compares the pana pin with pub.dev (stamped)
  check_changelog_shape.sh    ← the changelog shape wall (stamped)
  check_migration.sh          ← the migration guide wall (this repo's own)
  commit-types.txt            ← the commit types the commit-msg hook accepts
  versions.env                ← PANA_VERSION, the one pin local to this repo
  stamped-files.txt           ← the list of stamped files
  support.yaml                ← what runs where, and why; the rows are written from it
  support/                    ← the stamped tool that reads it (`make support`)
docs/                         ← this file, UPDATING, CAPABILITY_ROADMAP, MIGRATION
assets/                       ← the README banner images
```

Tree story: **backends** (the storage systems) → **cellar** (the
assembled product) → **core** (the contract) → **decorators** (the
wrappers).

Composition rules (inconsistencies are bugs):

- `core/` imports nothing internal — it's the vocabulary everything
  else speaks.
- `decorators/` and `cellar/` import only `core/` (plus, for the
  facade's default wiring, the backend switch files).
- Each backend folder is self-contained — sibling backends never
  import each other.
- Adding a backend = a sibling folder under `backends/` implementing
  `StorageBackend`, optionally a `lib/cellar_<name>.dart` barrel.
  `cellar/` and `core/` are never touched — that's what
  backend-agnostic means structurally.
- Decorators implement `StorageBackend` and wrap any backend; the
  facade is decorator-blind.

Decisions considered and rejected, kept so they aren't relitigated:
hoisting `cellar/cellar.dart` to `src/cellar.dart` (name-collides with
the entrypoint one level up); moving the crypto interfaces to `core/`
(they're the encryption contract, not the storage contract — one
folder is the entire seam); splitting `errors.dart` (a sealed hierarchy
must live in one library); a fixed `Shelf` enum instead of named
buckets (carried two dimensions in one enum and froze the taxonomy —
apps name their own buckets and migrate freely via `moveBucket`).

What the package does not build, and what would reopen it: a
first-party remote backend is not built, because `StorageBackend` and the
conformance battery let an app bring its own; it returns only if a real
consumer's read and write patterns drive it. Per-key TTL, key queries and
cross-cellar sync are refused with no reopening condition; the reasons
are the WONT_DO rows of [`CAPABILITY_ROADMAP.md`](CAPABILITY_ROADMAP.md).

---

## The platform seam

The word "platform" does not appear inside `lib/src/`. There are
two runtime worlds: **native** (`dart.library.io`) and **web**
(`dart.library.js_interop`). Three rules wire them:

| Rule | Detail |
|---|---|
| Plain name = the switch | `x.dart` is the conditional re-export and the ONLY file anything outside the folder imports. `x_native.dart` / `x_web.dart` are the impls; `x_stub.dart` is the default target. Nothing outside a backend's folder imports a suffixed file. |
| Stub is the default target | pub.dev's analyzer attributes to every platform whatever the DEFAULT conditional target imports; a `dart:io` default silently drops web. Stubs mirror the impl's full cross-platform surface so the analyzer resolves real signatures. `make platforms` (pana) guards this. |
| Suffix trio → folders at three | A world's side holds at most two files as suffixed siblings. The day one side reaches three files, it graduates to `native/` / `web/` subfolders with plain filenames inside. `file_system/os/` is the shipped example of a graduated concern. |

**The FileSystemOs seam** is the one place OS identity exists:
`FileSystemOs.current()` holds the package's only `Platform.isX`
branches. The interface is the port for every file operation of
`FileSystemBackend`, the four OS quirk points (delete, rename-over,
tombstone sweep, backup exclusion) among them. It speaks paths and small
value types, never a `dart:io` type, so an implementation needs no real
file: a test can stand an in-memory disk behind it. `DefaultFileSystemOs`
is the POSIX behavior; Windows/macOS/iOS subclasses override ONLY their
quirk. `FileSystemBackend` itself is OS-blind and takes `os:` for
cross-OS testing. A new OS quirk is a new override, never an inline
branch.

Inside, cellar joins paths with `/`, which every system it runs on opens. A
path that leaves cellar goes through `FileSystemOs.systemPath`, which writes
it as the system does (backslashes on Windows, `windowsSeparators`; the path
as it is everywhere else): the `path` of a `MaterializedFile` and of a
`VolumeDirectory`.

**`flush`** makes the data of some files, then the entries of some
folders, reach the disk, to a `Durability` level. Per OS: Linux and
Android call `fsync` on each file and folder, at both levels. macOS and
iOS call `fcntl(F_BARRIERFSYNC)` at `relaxed` and `fcntl(F_FULLFSYNC)` at
`strict`, since Dart's own `File.flush` is plain `fsync` there. Windows
flushes each file with `dart:io` (`FlushFileBuffers`) and does nothing for
a folder, because the SDK renames with `MOVEFILE_WRITE_THROUGH`. The POSIX
calls go through `dart:ffi` (`os/posix_flush.dart`), which blocks the
isolate that makes them for a few milliseconds, so `flush` runs its whole
list in one `Isolate.run`: the caller's isolate never waits on the disk,
and nothing long-lived is created. A write calls `flush` twice, once for
the temp before the rename and once for the folders after it; without the
first, a rename can reach the disk before its data and leave a short or
empty object under the key. `writeFile` does not flush; the caller does.

---

## How and where

Two questions, two owners. Every piece of code that touches storage answers
one of them, and that decides the package it belongs to.

| Question | Who answers | Where the code lives |
|---|---|---|
| **How** are bytes stored on this system: locks, hard links, renames, flushes, backup exclusion, the layout under a root | cellar | `lib/src/`, with every difference between operating systems behind `FileSystemOs` |
| **Where** does this app keep its data: its support folder and its cache folder | the app | the caller's code, handed to cellar as `StorageRoots` or as the path of `Cellar.atPath` |
| What does Flutter say the app's folders are | `cellar_flutter` | `openCellar` in the [cellar_flutter repo](https://github.com/whuppi/cellar_flutter), and nothing else lives there |

**Why "how" is cellar's.** An operating system gives a lock, a link or a
flush to every program in the same way. The answer does not depend on which
app asks, so cellar can hold it once, for an app, a command-line tool and a
server alike.

**Why "where" is the app's.** The folder is a fact about the program, not
about the operating system. A server stores where its operator configured. A
command-line tool stores where its user said. A phone app stores in the
folders the system made for that app, and on Android those come from the
app's `Context` object, which the Java side of the app holds and plain Dart
has no supported way to reach. A core that worked the folder out by itself
would be right for one kind of program and wrong for the others, so cellar
takes the folder as input and never works it out: no `HOME`, `XDG_*` or
`APPDATA`, no environment read, no plugin.

**What cellar decides under a root.** Everything below the folder it was
given is "how": `<root>/<name>/<bucket>/`, the `.cellar/` folder of a
bucket, `.cellar-plaintext/`. An app never names those and
`cellar_flutter` never does.

**Where new code goes.**

| The code | Package |
|---|---|
| Behaves differently on one operating system or filesystem | cellar, as an override in `lib/src/backends/file_system/os/` |
| Changes what is stored, how it is read, or what survives a crash | cellar |
| Finds an app's folders through Flutter or one of its plugins | `cellar_flutter` |
| Finds a folder in any other way (a server's configuration, a flag) | the program that calls cellar |
| Needs the Flutter SDK for any other reason | neither: cellar stays pure Dart, and `cellar_flutter` holds no storage behavior |

`cellar_flutter` stays a thin package on purpose: one function that asks
`path_provider` for the two folders, builds the `Cellar` and opens it, plus a
re-export of this API. A storage feature added there would be missing for
every program that is not a Flutter app.

Held by `pubspec.yaml`, which lists neither the Flutter SDK nor a plugin, so
an import of one does not resolve and `make analyze` fails; and by the error
of a native `open()` without roots, which names the three ways to say where
(`default_backend/default_backend_native.dart`; the group "where a native
cellar stores is the caller's to say" of
`platform/native/cellar_at_path_battery.dart`).

---

## Durability mechanics

| Mechanism | Where | Guarantee |
|---|---|---|
| Temp + rename | filesystem writes | A crash mid-write leaves the previous object; readers never see a torn file. A move renames the existing body through the same step, and a crash leaves the source, the destination or both whole. |
| Flush | filesystem writes and deletes | A returned write is stored to the bucket's durability level, and a returned delete stays deleted. See the limits below. |
| Transaction complete | IndexedDB writes | A returned write, delete, copy or metadata change is stored: the call returns on the transaction's `complete`, and a transaction that aborts fails the call. The transaction's `durability` option is the bucket's level. |
| Generation tags | IndexedDB chunked records | A replaced object's stale chunks can't mix into a new read; the manifest record is named by one step with its chunks (or written last, over a backing without one). See **The chunk layer**. |
| Tombstones | Windows deletes (`os/windows_…`) | Windows refuses `DeleteFile` on open handles, so `delete()` renames to `<key>.cellar_tombstone.<µs>` (a rename works while every open handle shares delete access, which cellar's own streamed reads do) and removes the tombstone when possible; `sweepTombstones` at the next `open()` retries leftovers. `list`/`head` skip tombstone paths, and a write refuses a key with a segment that contains the tombstone marker, so a tombstone cannot collide with an object written by this version. A streamed read that is open stops neither a delete nor an overwrite on any OS, and reads the object it opened to the end. On Windows a handle without delete sharing that a program opened on the key's own file refuses both: the change is tried again for a second and then fails with a `WriteError`. A shared `materialize` is a hard link, so a program that holds that path stops neither; it only keeps `dispose()` from removing the link, which the sweep removes later. POSIX pays nothing — plain `File.delete()`. |
| Sidecar metadata | `.meta.json` (filesystem) / record fields (IndexedDB) | `head`/`list` are body-free and cheap, and on the filesystem the sidecar is two generations long. See **The filesystem sidecar** below. An unparseable sidecar reads as no metadata and is left where it is; the next write replaces it. Where metadata IS the body (an IndexedDB record missing required fields) there is no truth to rebuild from → `CorruptedObjectError`. That's the package-wide convention: recover silently when truth exists, throw typed when it doesn't. |
| Backup exclusion | iOS and macOS (`kCFURLIsExcludedFromBackupKey` via CFURL FFI; on macOS it writes the attribute Time Machine reads) | `BucketConfig(osBackup: false)` excludes the bucket root; the attribute inherits to everything under it. Applied lazily on first write through the OS seam; a failure degrades to the safe backed-up state and never fails the write. No-op on Android (per-app manifest territory), Linux, Windows, web. `osBackup` lives on `BucketConfig`, not `Lifecycle` — backup and eviction are independent axes (a permanent bucket can be backup-excluded; a cache can be backed up). Default `true`: user data lands in iCloud without the dev thinking about it. |

### Limits of the durability promise

- On web the level is the transaction's `durability` option, which the
  browser may treat as a hint: `relaxed` lets it report a commit before the
  data is on the disk, `strict` asks it to wait. A browser may also evict an
  origin's data whatever the level.

- `relaxed` does not promise that the last writes before a power cut
  are still there. Each is gone whole, never corrupt. Only `strict`
  promises a returned write survives, and only on the operating systems
  where a flush reaches the media.
- Apple documents `F_BARRIERFSYNC` by one line in the kernel header
  (`fsync + issue barrier to drive`). The promise that a rename cannot reach
  the disk before the data it names rests on that line and on the
  behavior of the disk, which no test here can observe.
- On a filesystem that has no barrier command (FAT, a network share),
  `relaxed` on Apple platforms is a plain `fsync` there: the call after a
  failed `F_BARRIERFSYNC` is made on any failure, whatever the error
  number. A plain `fsync` orders nothing in the disk's cache.
- `strict` fails rather than promise what the disk cannot do: a failed
  `F_FULLFSYNC` fails the flush, and the message says the disk could not
  make the write durable to the `strict` level and names the path.
- The error number in a flush failure's message is read after the call
  returns and is best effort.
- A failed flush fails the write with a `WriteError` (a `StorageFullError`
  when the error number says the disk is full) whose `cause` is the
  `FileSystemException`, like every other native file failure.
- The power-cut tests run on a fake disk (`VolatileFileSystem`) that
  builds every disk state the unflushed work allows. It proves the order
  of the calls cellar makes, not what a real disk or filesystem does with
  them. A rename between two folders never removes the old name before the
  new one is on the disk, so a crash leaves the old name, the new name or
  both; the fake builds those three and no state with neither. Windows, iOS and Android run the real flush only in CI's full
  matrix or on a device.
- A body changed or restored from outside cellar, so that it matches
  neither identity in its sidecar, keeps the metadata last written.
- Two replaces of one key with the same size inside one tick of the file
  system's clock and with different metadata cost one extra read of a body
  to compute a checksum that is missing: in the writer for a side that was
  copied by the operating system or written by 1.0.0, and in a reader that
  meets a crash between the sidecar and the body.
- On web the level is accepted and not used yet.

### The filesystem sidecar

`<key>.meta.json` is one JSON object. `contentType` and `metadata` at its
top are the current object's, where version 1.0.0 put them. Two fields
describe a replace:

- `body` identifies the bytes the top fields were written with: `size`,
  `modified` (microseconds since the epoch, UTC, as the filesystem reports
  it for the flushed temp before it is renamed) and, for bytes that passed
  through Dart, `crc32`.
- `previous` holds `contentType`, `metadata` and `body` of the object that
  was at the key when the replace began (`body` is null when the key held
  none). `replaceMetadata` writes no `previous`.

A sidecar from 1.0.0 has the two top fields only and reads as current with
no identity. The modification time of a filled body's temp is the time the
commit takes from the bucket's clock (**The bucket's clock**), set before
the body's identity is taken and so before the sidecar names it; a moved
body keeps its own time.

**The reader** (`head`, `list` and `copy` use it) stats the body, then:

1. no sidecar, or one that is not a JSON object: no content type, no
   metadata, and nothing deleted;
2. the body matches `previous`'s size and time and not the current
   identity: the previous content type and metadata;
3. the body matches both and they differ in content type or metadata: when
   both carry a `crc32`, the one that matches the CRC-32 of the body, the
   current one if neither does;
4. anything else, a body that matches neither included: the current
   content type and metadata.

**The writer** (`write`, `writeStream`, `copy`) fills
and flushes a body temp, then commits a sidecar describing both outcomes
(a temp, flushed, renamed over, its folder flushed), then renames the body
temp over the key (the commit point) and flushes the folders. When the
new body has the same size and modification time as the one it replaces
and the metadata differs, the writer first computes the checksum of each
side that has none, so the reader can always tell them apart. When the new
object has no metadata and a sidecar existed, that sidecar is written first
and deleted last, without a flush; in a bucket that keeps a checksum it is not
deleted (**Checksums**). A sidecar is never rewritten in place.
`replaceMetadata` commits a sidecar the same way, or deletes it and flushes
when the new metadata is empty (it keeps it where the bucket keeps a
checksum), and throws `ObjectNotFoundError` for a key
with no object. `delete` removes the body and flushes, then removes the
sidecar and flushes. A sidecar without a body is ignored; a body without
its sidecar would be an object that lost its metadata, so the body goes
first. `deletePrefix` removes the loose files it finds in two phases, every
body and then every sidecar, with one flush of each folder after each
phase, so the cost is two flushes per folder however many objects it
removes. A prefix that ends with `/` removes a folder in one step.

**A move goes through the same writer.** `FileSystemBackend.move` renames the
object's body instead of writing a new one: no temp is created, no byte of the
body is read, written or flushed, since its bytes are not new. The sidecar of
the destination names the moved body by the source file's size and modification
time (the rename keeps both) and, when the source's own sidecar holds it, its
CRC-32, and keeps the destination's old object as `previous`; it is committed
first. The source file is then renamed over the destination: the one commit
point. The move then looks at the source name once: a rename between two
names of one file does nothing, and a crash can leave a body under both names,
so when the source name is still there and `FileSystemOs.sameFile` says it is
the moved file, that name is removed; a different file there is another
writer's object and stays, with its sidecar. The destination's folder and the
source's are flushed, and the source's sidecar is deleted last, without a
flush, unless a different file holds the source name. The look costs one
`fileExists` call per move, and a `sameFile` call only when the source name is
still there. `sameFile` is `FileSystemEntity.identical`, which compares the
files the two paths resolve to (two names of one file, not two files with the
same bytes, and not a link and its target). When neither side has a sidecar and
the source has no metadata, a move is the rename and the folder flush. A folder
the move creates is flushed before the rename, since the rename removes the
only other name of the body. A failure before the rename leaves the source body
and its sidecar as they were; the cleanup of a failed call removes only the temps
that call made, and a moved body is never one of them. After a crash the disk
holds one of three states, each with the object's own content type and metadata
under every name it has: the source whole with the destination as it was; the
destination whole; or both names for the one body, which a rename between two
folders can leave. A second `move` of the same pair then completes, or finds
the source gone. Held by `platform/native/file_system_move_crash_battery.dart`,
which crashes a move at every one of its mutating calls and builds every disk
state of `VolatileFileSystem`, in one folder and between two, over a free
destination and over objects with other metadata, with the same size and
modification time, and with no metadata, and which fails each mutating call in
turn; and by `platform/native/file_system_move_battery.dart` for the cost and on a
real folder.

### The commit lock

A second isolate of one app (a background handler with a `Cellar` of its own)
and a second process (an app extension, a service) can use the folder of a
bucket the first one uses. Every commit of the filesystem backend is atomic
against every one of them. The backend's queue (law 9) orders what one
instance does; the lock files order the instances.

**Why `flock`, and not Dart's own lock.** `RandomAccessFile.lock` is an `fcntl`
record lock on Linux, Android, macOS and iOS. Such a lock belongs to the
process, so a second isolate of the same process is granted a lock the first
holds. `flock(2)` belongs to the open file description: every open of the file
excludes every other, in one process or in two, and the kernel drops the lock
when its holder dies. Cellar calls it through `dart:ffi`
(`lib/src/backends/file_system/os/posix_lock.dart`), on a descriptor of its
own, opened with `O_CLOEXEC` so a process cellar's host starts never keeps a
lock alive. The file is opened with two arguments, and a file that is not
there (the open failed) is created through `dart:io` and opened once more:
`open` is variadic in C, and a variadic call through a fixed `dart:ffi`
signature passes its third argument wrongly on Apple arm64. On
Windows the lock is `RandomAccessFile.lock(FileLock.exclusive)` on one byte
far past the content, so the file stays readable and writable through other
handles.

**The lock never blocks the isolate.** `FileSystemOs.lockFile` asks without
waiting (`LOCK_NB`) and, while the lock is held, asks again after a pause that
grows from 50 microseconds to 5 milliseconds. After the wait (30 seconds, the
constructor's `lockWait`) it throws a `FileSystemException`, which the backend
reports as a `WriteError`; the key is as it was and the commit's temps are
removed.

**Sixteen files.** Each bucket's root holds `.cellar/locks/0` to
`.cellar/locks/f`. A key's commit takes the file of its stripe,
`keyHash(key) & 15`; a move takes the two stripes of its keys, and
`deletePrefix` takes all sixteen, always in index order. Every operation that
changes what a reader can see takes them: a write, a copy, a streamed write
a delete, a metadata change, a move and a prefix delete. A body's fill takes
none. A change of a volume takes one more file, `.cellar/locks/10`, for its
whole length (see [Volumes](#volumes)); no object change takes it. A move and a metadata change read the object they change inside the
lock, so what they read is what they change. Locks are taken after the
instance's own queue for the key and in this order only: the key queue, the
stripe locks, then the clock's lock. Two holders therefore never wait on each
other. Within one instance, the holders of one stripe also wait in a queue of
their own, so they never poll for a lock their own instance holds.

**A lock never outlives a commit.** It is taken for the commit and released
when the commit ends, on every way out. iOS ends a suspended app that holds a
file lock on a file in a container that processes share, so a lock held for
longer than a commit would end the app. A lock file is never deleted, not by
`deletePrefix('')` nor by a sweep: a lock file deleted while another instance
holds it open would silently stop excluding anyone. A descriptor whose isolate
was killed in the middle of a commit stays open, and its lock with it, until
the process ends.

**Where locks are not supported** (a network filesystem answers `ENOLCK`,
`EOPNOTSUPP` or `ENOSYS`), `lockFile` answers a handle that holds nothing,
`FileSystemOs.lockSupported` turns false, and the backend works as a single
instance does: the queue and the clock still run in the process. The first
commit tells the `onNotice` callback of the constructor once. No write fails
because a lock is missing; instances on such a filesystem are not coordinated with
each other. `Cellar` passes no callback. The chunk layer and the browser are
still one process.

Held by `test/platform/native/file_system_two_instances_battery.dart` (two
backends on one fake disk, one held in the middle of its commit),
`file_system_lock_battery.dart` (the port, across isolates and a killed process)
and `stress/file_system_soak_battery.dart` (two isolates, then two processes, on a real
folder).

### The bucket's clock

`.cellar/clock` holds two 64-bit numbers, least significant byte first: the
last time issued, in microseconds since the epoch, and the number of commits
ever made. A commit holds its stripes, locks the clock file, reads both,
takes `stamp = max(now, last + 1)` and `commits + 1`, writes them back in
place, in one write at offset 0 (`FileSystemOs.overwriteFile`), never
truncating the file, so a process killed meanwhile leaves the old pair or
the new one, and without a flush (after a power cut the time has moved on
anyway), and releases the clock's lock. A clock file that is missing or short starts from
now and zero. Then:

- a commit that writes a new body sets its temp's modification time to the
  stamp before it takes the temp's facts for the sidecar and before the
  rename; at `Durability.strict` the temp is flushed once more after that,
  inside the lock;
- a commit of a sidecar (a write, a metadata change, a move) sets the sidecar
  temp's modification time to the stamp before its rename;
- a move keeps the body's time (law 6 on moves); a delete and a prefix delete
  set none. Every commit counts one: a write, an overwrite, a copy, a delete
  of an object that exists, a metadata change, a move and a `deletePrefix`.
  A read, `head`, a listing, a delete of a missing key and a write that fails
  before its commit count none.

So every body and sidecar a commit writes carries a time no other commit of
the bucket carries, across instances, restarts, a delete followed by a write,
and a system clock set back. `ObjectInfo.lastModified` and
`ObjectEntry.lastModified` of a filesystem object are these times, so an
object rewritten with the same size is told from the one an earlier listing
saw, and the lifecycle runner no longer deletes it as unchanged.
`FileSystemBackend.readClock()` answers the last time and the count; another
instance has written since a count was read when the count is different now.

Held by `test/platform/native/file_system_clock_battery.dart` and, for two
processes, `stress/file_system_soak_battery.dart`.

**The cost,** measured on 2026-12-05 on one Mac (load average 4): the latency
of each of 5,000 writes of 1 KiB objects to a real temp folder, one at a time
and 16 at a time, with the lock and the clock and without them (the version
before), run back to back.

| Writes | Version | Median | 95th percentile | Worst |
|---|---|---|---|---|
| one at a time | with lock and clock | 748 µs | 1,355 µs | 19,396 µs |
| one at a time | before | 632 µs | 913 µs | 366,259 µs |
| 16 at a time | with lock and clock | 3,676 µs | 5,236 µs | 10,980 µs |
| 16 at a time | before | 2,963 µs | 3,884 µs | 5,853 µs |

A second run of the new version gave medians of 814 µs and 3,622 µs. The worst
times differ more between runs than between the versions. A write costs about
0.1 to 0.7 ms more at the median: the lock files, the clock's read and write,
and the time set on the temp.

### Etags and conditions

Read-then-write logic needs "write only if nobody changed it since I looked".
`ObjectInfo.etag` is an opaque string that names one state of an object,
and `ifAbsent` and `ifMatch` on a write, `ifMatch` on a delete and on a
metadata change make the change conditional on it. A condition that does not
hold throws `PreconditionFailedError` (`key`, `expected`, `actual`) and
changes nothing: no body, no sidecar, no time from the clock, no commit
counted, no stored-bytes report, nothing announced, and the write's temps are
removed. A condition is checked before anything else, so `ifMatch` on a key that
holds no object is `PreconditionFailedError` with `actual: null` on `delete`
and `replaceMetadata` too, never `ObjectNotFoundError`.

**What an etag is made of.** On the filesystem it is the modification time of
the body and of the sidecar, in microseconds since the epoch, each in base 36
and joined by `-`, with `0` for an object that has no sidecar: `2f8k3a1b-2f8k3a1b`,
`2f8k3a1b-0`. Every commit stamps what it writes with a time no other commit of
the bucket has (**The bucket's clock**), so two commits never give one pair.
File facts alone would not do: a coarse clock gives two commits in one tick, a
reused inode gives a new object the old identity, and a delete and a write
inside one tick leave the same size and time. The sidecar's time is part of it
because a metadata change leaves the body alone. `head` and `list` take the
sidecar's time from a `statFile` that replaces the existence check they made
before, so they cost no call more; the time is taken before the sidecar is
read, so a sidecar replaced in between gives an etag older than the content
read with it, never newer, and a write that uses it as `ifMatch` fails and the
caller reads again. `ObjectEntry`, the entry of `listPage`, has no etag:
`listPage` reads no sidecar.

**One repeat, and it is correct.** An object with no metadata, given metadata
and then cleared of it again, has the etag it had at first: the sidecar's
time goes back to `0`, and the body has not changed. It is the same object as
at first, same bytes and no metadata, so equal etags mean an equal object. A
move keeps the body's time and stamps the destination's sidecar when it
writes one, so a key a move lands on never takes the etag of another object
it held before (a body moved away and back is the same object).

**Where the check runs.** Inside the stripe lock of the key, before the clock is
touched: in the commit of a write, and in the locked body of `delete` and
`replaceMetadata`. Every instance on the machine takes that lock, so the check is
exact against every isolate and process that uses the folder. A write also
checks once before it fills, outside the lock, so a caller does not stream a
gigabyte to learn that its condition already fails; that check decides
nothing, and the one under the lock is the one that counts. A bucket whose
folder is missing holds no object: `ifAbsent` writes, `ifMatch` fails with
`actual: null`. `copy` and `move` take no condition.

**On the chunk layer and in IndexedDB.** The raw IndexedDB store gives every
record a field `rev`: the letter `r` and 24 lowercase hex digits drawn from
`Random.secure()` (96 bits), new on every put and every metadata change. It is
the record's etag, so two instances need no shared counter and two puts
never give one etag. A record written by 1.0.0 has no `rev`: its etag is
`t` and its `writtenAt` in milliseconds, and the next put gives it an `r`
etag, so a store written before etags stays readable and takes an
`ifMatch` of what `head` showed. The raw store checks a condition in the
transaction of the change: a `get` of the key, then the put, the delete or the
metadata change from its answer. An unconditional write stays one put with no
read. The etag of an object on the chunk layer is the etag of its
manifest record; a volume is no object, so `head` of its key answers null and
`delete` with `ifMatch` on a key that is only a volume fails with
`actual: null`. `listPage` entries carry no etag.

The chunk layer holds every change to the manifest it was decided from, in
three moves inside the key's queue: read the manifest `M` with its etag,
decide from `M` (the caller's condition, the size before for the stored-bytes
report, the generation), apply only if the manifest is still `M`.
Over a chunk store the step carries `unchanged: {manifest record: M's etag}`
(or no record), checked inside the step before anything of it is visible and
before the key rule, so a commit that lost its race reports that and never a
key conflict decided from a stale view; over a backing with conditions and no
chunk store the manifest's own write, delete or metadata change carries
`ifAbsent` or `ifMatch: M's etag`. When the apply fails with a
`PreconditionFailedError` that names the manifest record, another instance
changed the object between the read and the apply: the round closes its
stored-bytes report with `after == before` (nothing changed), and the change
goes back to the read. A caller's condition that no longer holds is then found
at the decide move, with the true `actual`. After 32 rounds the change throws
`WriteError('the object kept changing')`. The exactness is the browser's: read
and write transactions over overlapping stores run one at a time across every
connection and tab of the origin, so a step that checks `M` and then applies
cannot be passed by another step. A streamed write or `copy` checks the
caller's condition once before the fill (a `head`, which decides nothing),
fills once, and loops around the commit step only: a second round re-reads the
manifest, and never fills again. A move names
both manifests in `unchanged`, the source as read at the start; when the source
changed, the copy is discarded and the move starts again from the read of the
source (at most 8 times), and when only the destination changed the commit
round repeats. A metadata change over a chunk store is one `changeMetadata` with
`ifMatch` and needs no loop; over a backing with conditions and no chunk store
it is the loop, so a write of another instance between the read and the
write is never overwritten.

Between the read and the apply a round asks nothing of the other instances and
lists nothing. The step removes, with the manifest it replaces, the chunk
records that manifest names: they are known from `M`, they are no writer's, and
the step holds only for `M`. A round that worked out all the garbage first
would take longer the more garbage the key held, and would lose to the other
instances more often the more there was to remove. Every other piece of garbage
is looked for once the step has landed, by the commit while it still holds the
key alone, by the cleanup readers owe, and by the sweep, in one order: list the
key's chunk records, ask which of their generations a writer is filling, read
the manifest, remove what no writer fills and the manifest does not name. That
removal carries no condition on the manifest and cannot lose to another
instance. It needs none: a chunk record was put by a writer holding its
generation or by a step that put its manifest with it, so a generation that has
records and no writer either died or was committed, and one that was committed
is the manifest's or was replaced; no write takes a generation twice, so what
the manifest does not name after the writers were asked about is no object's
again. A failure of that removal over a chunk store is not the caller's, whose
change is made: the cleanup is owed.

**The cost on the web,** measured on 2026-12-06 in headless Chrome on one Mac
with the machine busy (load average 5 to 7), the version before and this one
alternating, two rounds each. The browser's timer reads in steps of 0.1 ms, so
a median below 1 ms is good to about that step. `write` of 1 KiB to 2,000
distinct keys: median 0.4 and 0.3 ms before, 0.4 and 0.3 ms now; 95th
percentile 1.0 and 0.6 ms before, 0.7 and 0.5 ms now. 2,000 overwrites of one
key: median 0.6 and 0.4 ms before, 0.5 and 0.4 ms now; 95th percentile 1.3 and
0.8 ms before, 0.8 and 0.7 ms now. 2,000 `head`s: median 0.1 and 0.0 ms before,
0.1 and 0.1 ms now. `list` of 5,000 objects, median of three runs: 123 and
127 ms before, 152 and 133 ms now (the three runs of one round spread from 119
to 174 ms, wider than the difference). A write adds one `get` of the manifest
record inside its step, which the numbers do not show above that noise.

What the loop does not cover is what happens to the chunks around it: who is
filling a generation, who is reading a key and when old chunks may go. That is
the next section's.

**Two tabs on one store.** What a tab keeps in its own memory knows nothing of
another tab, so the layer asks a coordination (`ChunkCoordination`, under
`lib/src/decorators/chunked/`, not exported) instead. Over IndexedDB it is Web
Locks, shared by every window and worker of the origin, and its names come
from one function each (`readLockName`, `fillLockName`; the handle lock below
is not the chunk layer's, and its name comes from `handleLockName` beside them):

- `cellar r <db> <key>`, the read lock. A reader holds it shared from before it
  reads the manifest until it has finished. A commit that removes chunk records
  asks for it exclusively with `ifAvailable`, and runs its read, decide, apply
  round while it holds it: it gets the lock, and removes garbage, only when no
  reader and no other commit has the key. A reader that arrives meanwhile
  waits for the commit.
- `cellar f <db> <key> <generation>`, the fill lock. A streamed write, a move
  and a buffered write over a backing with no chunk store hold it exclusively
  from before the first chunk until the commit or the discard has ended. A
  buffered write over a backing with no chunk store has the shape of a streamed
  write: its chunks are put once, under the fill lock and outside the hold of
  the key, and only its commit rounds run on the key. A
  commit asks (shared, `ifAvailable`) before it removes a generation's records:
  a held lock means a writer is filling.
- `cellar h <db> <instance>`, the handle lock. A backend object holds it
  exclusively from before its first materialized file is made until its last
  handle is released, so a sweep that is granted it knows the instance is gone.
  `<instance>` is 16 hex digits drawn once per backend object.

The exclusive request is only ever tried, never queued. A waiting exclusive
request would hold back every shared request made after it, so a reader that
started after a blocked commit would wait behind a reader that never ends; with
`ifAvailable` a commit that cannot get the key goes on without removing
anything, notes the cleanup as owed, and the next commit, delete or sweep of
the key removes the records. The same name from the same window conflicts as
it does from another tab, so one tab's layers see each other the same way.
Names encode `<db>` and `<key>` with `Uri.encodeComponent`, so the spaces split
a name one way. A hold is the promise a lock request's callback returns, and
only the release function settles it: the browser releases it by itself when
the page unloads or the worker ends, and the layer releases it in a `finally`
on every path.

A move takes `alone` on its source, then its destination, nested, each
without waiting, after it has let go of its own read of the source, so no
refusal can leave a key held while the other is waited for: a key it did not
get keeps its records and its cleanup is owed.

**Generations are random**: `(a + 1) * 10^9 + b`, `a` from `Random.secure` below
999,999 and `b` below 10^9, so at least 10^9 (never a generation a 1.0.0 store
used) and below 10^15 (exact as a JavaScript number, and the most digits
`chunk_records.dart` accepts). Two writers pick the same one with a chance of
one in 10^15, and a writer that holds its generation as filling draws again
when `holdFill` answers null (another writer holds that one), at most 8 times,
then fails with `WriteError`.

**`present`.** A prefix delete removes the chunks of a write that is filling,
in any tab. The commit of a streamed write and of a move therefore names its
own chunk records in `ChunkStore.applyAtomically(present:)`, which
fails the step with `ObjectNotFoundError` for a record that is gone, with one
`getAllKeys` over the range of the names in IndexedDB; the layer turns that
into `WriteError` and removes the chunks that are left. Over a backing with no
chunk store the layer lists its own chunk records just before the manifest
write and fails the same way. A step cannot check what a lock says, so this is
the store's own truth and holds without Web Locks too.

**The sweep** (`ChunkedBackend.sweep()`) removes what no commit will: chunk
records of a key that is never written again (a tab that died mid-stream).
It walks every record key in pages of 500, yields between pages, and reads
the manifests of a page's keys at most 32 at once, with no hold: a key whose
chunk records on the page the manifest names all costs that one read. For a
key with records the manifest does not name it asks for the key alone without
waiting, asks which of those generations are being filled, reads the manifest
again, and removes the records the manifest does not name and no writer fills,
in one step. The writers are asked before the second read
of the manifest, so a write that has released its generation has already
committed it. `dispose` waits for
the page in flight and the walk stops there. `initBackendForBucket` and
`initDefaultBackend` start it without waiting, and ignore its failure, only
when the coordination reaches every tab: a sweep that cannot see another
tab's writers could remove what they are filling. A direct user of
`IndexedDbBackend` calls it.

**Without Web Locks** (a page that is not a secure context, or an old browser)
`IndexedDbBackend` uses the in-memory coordination, which coordinates one
instance and nothing else, and tells `onNotice` once that two tabs on that
store are not coordinated. Every change is still held to the manifest it was
decided from, and a streamed write that a prefix delete crossed still fails,
but a commit in one tab can remove the chunks another tab is reading or
filling.

**The limit.** Old chunks kept for another tab's reader stay until the next
commit or delete of the key or the next sweep, which can be a long time for a
key nobody writes again. A tab that is discarded without unloading keeps its
locks until the browser drops it.

**A backend without conditions** (`capabilities.conditions` false: a backend of
your own, the in-memory test backing built without them, and a chunk layer
over either) returns null etags and throws
`CapabilityMissingError` for `conditions` for a call that carries a condition,
before it changes anything. It never performs the call without the condition. The
encryption layer and `ForwardingBackend` pass conditions and etags through
untouched and answer their inner backend's `conditions`; a streamed encrypted
write is one commit of the inner backend, so the condition is on it and the
etag read afterwards is the one the write made.

**`patchMetadata`** is a read and a conditional write where the backend has
conditions: it reads the object, builds the merged metadata and writes it with
`ifMatch` of the etag it read; when that fails it reads again, at most 16
times, then throws a `WriteError` that says the object kept changing. Two
patches of different names started together both land. With `ifMatch` it makes
one attempt. Where the backend has no conditions it is the read and the write it
was, and two patches at once can lose one.

**The cost,** measured on 2026-12-05 on one Mac, against the version before
(the commit lock and the clock), on a real temp folder with the machine busy
(load average 4 to 8). `list('')` of a bucket of 20,000 objects of 1 KiB, half
with metadata: ten rounds, each the median of three listings, parent and new
alternating; the lowest round was 610 ms before and 617 ms now (+1%), the
median of the ten rounds 658 ms before and 673 ms now (+2%). The listing costs
no call more, since the sidecar's `statFile` replaces its existence check.
`head` of one object, 5,000 times: median 20 to 24 µs before, 21 to 30 µs now.
Writes of 1 KiB, 5,000 times: the unconditional write took a median of 831 and
933 µs before and 1,012 µs now in the quieter run, a difference about as large
as the one between the two runs of the version before, and a `head` followed by a write with `ifMatch` took a median of 1,187 µs
and a 95th percentile of 2,369 µs, against 894 µs and 1,380 µs for a `head` and
a plain write before. A run made while the load doubled gave medians of 21 µs,
2,470 µs and 1,247 µs and is no measure of either version.

Held by `lib/src/testing/conditions_conformance.dart` (every stack: the cases on one that
checks conditions, the refusal on one that does not),
`platform/native/file_system_conditions_battery.dart` (two instances with one held
in its commit, a failed condition against the clock and the reports, a thousand
rounds with a frozen clock, a model of etags over 2,000 steps, `patchMetadata`),
the conditional groups of `file_system_kill_battery.dart` and the counter tests of
`stress/file_system_soak_battery.dart` (two processes and two isolates adding one to one
object 2,000 times each).

### The key rule

Two rules say which keys a write accepts. Both give the same answer on every
platform, because an app built in a browser must not fail on a phone.

**Names cellar keeps.** On the filesystem an object `x` with a content type or
metadata keeps them in `x.meta.json`, a write fills `x.cellar_write.<hex>` and
renames it over `x`, and a Windows delete renames `x` to
`x.cellar_tombstone.<µs>`. A key `x.meta.json` would be overwritten by the
metadata file of `x`, a key that is a write temp's name would be renamed away,
and a listing hides all three. `validateKeyForWrite` (in
`lib/src/core/key_validation.dart`, beside `validateKey`) throws
`InvalidKeyError` naming the segment when any segment ends in `.meta.json` or
contains `.cellar_write.` or `.cellar_tombstone.`. The three strings are
declared there and the filesystem backend takes them from there; the
"frozen strings" test pins their text. `StorageScope` applies it in `write`,
`writeStream`, the destination of `copy`, `move` and `copyToScope`,
`replaceMetadata`, `patchMetadata`, `volumeCreate` and the destination of
`copyVolumeToScope` and `moveVolumeToScope`; `Cellar` reaches every one of its creating calls
(`copy` and `move` with `toBucket`, `copyPrefixAcrossBuckets`,
`moveBucket`) through them. Reads, `head`, `exists`, `delete`, `deletePrefix`
and listings use `validateKey`, so an object that an earlier version stored
under such a key on web stays readable and deletable. On the filesystem such a
key was already unreachable by listing, since a listing hides cellar's own
files; `list` and `listPage` keep hiding them. Held by
`test/batteries/key_namespace_battery.dart`.

A fourth name belongs to cellar: `.cellar-state`, the record a bucket's runner
keeps (see the lifecycle section). No segment may start with a dot, so every
call refuses it with `InvalidKeyError`, and the scope hides it from listings,
sizes and reports. Held by `test/batteries/state_scope_battery.dart`.

A fifth name belongs to cellar on the filesystem: the folder `.cellar` at the
root of a bucket, which holds the lock files and the clock (**The commit
lock**), the volumes, their trash and staging, and the handles of
`materialize`. No key can lie in it, for the same reason, and no walk, listing,
count, sweep or empty-folder removal reaches it; `deletePrefix('')` leaves it
and its files in place. Held by
`test/platform/native/file_system_reserved_folder_battery.dart`.

**An object or a folder of objects, never both.** A store that keeps an object
as a file at its key's path cannot hold `a` and `a/x`: one needs a file named
`a`, the other a folder named `a`. Cellar keeps the body at that path, because
a caller can be handed the path itself (`materialize`), so
the limit is applied everywhere. A write, `writeStream` or `copy` whose key has
an ancestor that is an object, or whose key is the folder of an object, throws
`KeyConflictError` with the key and one conflicting key (the nearest ancestor
that is an object, or one object below the key), and writes nothing. A volume
is not an object and takes no part in the rule: `a` and `a/b` may both be
volumes, and a volume may have the key of an object. The rule stops a conflict
from being created, so a key that already holds an object is never refused: an
overwrite creates nothing, and a store that an earlier version wrote on web,
holding both `a` and `a/x`, keeps working for both keys. Only a new key that
would join the conflict (`a/y` beside them) is refused. On the
filesystem such a pair cannot exist. Each backend enforces the
rule where it costs least, and `runStorageBackendConformance` holds every
backend and stack to it:

- `FileSystemBackend` adds no call on the way in. The filesystem refuses the
  write, and the backend turns the refusal into the error, deciding by looking
  at the path, never by the error number. When creating the key's folder fails
  and a name on the way is a file, the conflict is the nearest ancestor that is
  an object. When the rename onto the key fails and the key's path is a
  folder, the conflict is an object below it; a folder with no object below it
  (empty folders left by deleted objects) is removed and the rename goes once
  more, unless a file that is not an object keeps it from being removed, in
  which case the write fails as a `WriteError` whose cause names that file.
  Only two kinds of file that are not objects are cleared, and only on this
  failure path: a write temp, and a metadata file with no object beside it,
  each over a day old, the age after which `sweepTombstones` treats a write as
  dead (a write in flight is never that old). Cellar removes a file only when
  it can tell the file is its own, since version 1.0.0 let a caller store an
  object under a key that looks like one of cellar's files. A write temp is
  one when its name ends with the temp marker and 16 lower-case hex digits (a
  `tempName` of another shape is never recognised). A metadata file is one when
  its whole content is a sidecar as cellar writes one
  (`Sidecar.isWrittenByCellar`, stricter than the reader `Sidecar.parse`), so
  it is read only when it is over a day old with no object beside it. Anything
  else, with the same marker or ending, is kept and stops the write with an
  error that names it. The limit: a caller's 1.0.0 object under such a key
  whose content is, byte for byte, the shape of cellar's own metadata file
  cannot be told apart, and is treated as cellar's after a day without an
  object beside it. Anything younger stops it, since
  it can belong to an operation in flight (a move's prepared metadata file has
  no temp beside it). A crash between the two deletes of a `delete`, or between
  a move's rename and its last delete, can leave such a metadata file, and a
  dead process leaves its temp; without this, the key would stay blocked for
  ever. `sweepTombstones` also removes such a metadata file and such a write
  temp once they are a day old, and never touches a metadata file whose object
  is there. A write that
  fails this way removes its temp and the metadata file it had just added. Held
  by `platform/native/file_system_leftover_battery.dart` and
  `platform/native/file_system_foreign_files_battery.dart`.
- `ChunkedBackend` over a chunk store checks inside the commit.
  `ChunkStore.applyAtomically` takes `writtenAt` (a put's stored time,
  for a move) and `absent` (the manifest records of
  the key's ancestors, which must not exist), `noManifestUnder` (a record
  prefix, `<key>/`, under which no manifest may exist) and `unlessExists` (the
  key's own manifest record, whose presence waives both). The raw IndexedDB
  backend places the checks first, in the same transaction, and places the
  writes only after every check has answered, so nothing is written before
  they pass and the waiver lookup sees the store as it was. It looks under the prefix with a key cursor that
  holds one key at a time and stops at the first manifest record (chunk
  records and leftovers of a dead write are not objects), and looks for the
  key's own record only when a check found a conflict. A violation aborts the
  transaction. A streamed write or
  `copy` also checks once before its first chunk, so it fails early, and the
  commit's check is the one that counts. Without a chunk store the layer makes
  the same checks as separate calls before it writes, and two writers can pass
  each other there: the two keys are different keys, and take different
  locks.
- The IndexedDB registry checks in the transaction that registers a database
  file. `InMemoryBackend` and the other test backends check themselves.

The cost, measured on 200 buffered writes of 4 KiB to a key four segments deep
(`a/b/c/kNNN`), one write at a time, through `Cellar` with the default stack:
in headless Chrome a write opened the same transactions (one read-write, two
read-only) with and without the check. The median write took 0.8 ms without the
check and 0.9 to 1.0 ms with it, in three rounds on a quiet machine. Two later
runs of three rounds, on a machine with a load of about 25, gave 0.8 to 1.8 ms
without and 1.0 to 2.0 ms with it, so the difference is smaller than the noise
of that machine. The check does cost one more step of the transaction: the
writes are placed after the checks have answered, so the transaction waits for
one round of answers. Inside the read-write transaction the check adds one key
cursor (it takes no step when nothing lies under the key), one key read of the
registry, and two existence counts for each ancestor (6 at depth 4, 2 at
depth 2, none at depth 1). On the filesystem the two
medians were the same (the happy path runs the same calls, 2.6 to 4.2 ms with
or without the rule, which is noise), and a write at depth 1, 2 and 4 makes
the same calls to the disk as before. A chunk layer without a chunk store makes
one `exists` per ancestor plus one `listPage` before a write: 0, 1 and 3
`exists` calls at depth 1, 2 and 4, and one `listPage` at each depth. Over a chunk store, a
buffered write makes no separate call, and a streamed write makes the same
`exists` calls plus one `listKeys` page.

The limits: two writers at once can still create such a pair, since the two keys
are different keys and take different locks, and the operating system then
refuses the second on the filesystem,
as a `WriteError`. Looking for an object under a key steps a key cursor over
the keys under `<key>/` until it meets a manifest record: with nothing under the
key it takes no step, and with an object under it the steps are the keys that
sort before the manifest (the chunk records of that object), one at a time.
That is the cost of refusing a write, and a write that is not refused pays it
only when something lies under its key.

### The filesystem listing

`list` and `listPage` share one walk, which lists a folder at a time and
never recursively. Within a folder it takes the entry names sorted by code
unit, files and folders together, and enters a folder where its name falls.
That is not key order: `dir.k` sorts before `dir/k` as a key and after it in
the walk, which is why a page promises no order and the cursor is a position
in the walk, not a sort key. A key may not be both a file and a folder (see
[The key rule](#the-key-rule)), so the walk never meets one name twice. It skips sidecars, write temps and
tombstones, as `list` always has.

- **A page.** The cursor is `k` and the key of the last entry examined. A
  page costs one `statFile` for each entry it returns, issued in batches of
  32, and no sidecar read: the size and time come from the stat. It looks
  one entry past its limit to know whether the walk is done, which costs the
  names of a folder but no stat.
- **A resumed page.** The walk compares the cursor with the names of each
  folder it reaches, one component at a time. Names before it are skipped
  without being entered, the folder the cursor passes through is entered and
  resumed inside, and names after it are taken. A resumed page therefore
  lists the folders on the path to its cursor (the root and one folder for
  each level of depth the cursor is under it), plus the folders it enters to
  fill the page, and no folder that lies wholly before the cursor. It does
  not cost the tree before the cursor. In a tree of 1,000 objects in
  `g/s/o` folders, the last page of 10 lists four folders: the root, `g09`,
  `g09/s08` and `g09/s09`.
- **Memory.** The walk holds the names of one folder for each level of depth
  it is in. That is the one limit: a single folder that holds a very large
  number of objects holds that many names while it is walked, however small
  the page.
- **`list`.** It takes the keys of the whole walk, then reads the metadata
  of 32 objects at a time (each read holds at most one open file, so 32
  stays far below the descriptor limit of every platform) instead of one
  after another.

Held by `platform/native/file_system_list_page_battery.dart`, which counts the
calls the backend makes through the `FileSystemOs` port.

### The IndexedDB write transaction

A request's `success` event does not mean its transaction will commit: the
transaction can still fail after it, and the IndexedDB standard says to
listen for the transaction's `complete` event instead. So every write of
the raw IndexedDB backend (`write`, `delete`, `deletePrefix`, `copy`,
`replaceMetadata` and the volume registry's writes) goes through one
private helper, `_write`, and no write reaches the request-level read helper.
The records a volume copy writes into the destination database use the
same transaction code, with the destination key in their errors. A write of the
registry opens no counted commit: it is no change of an object.

- **One transaction per call.** The helper opens one read-write transaction
  over the stores the call needs and completes the call's future on the
  transaction's `complete`. `copy` and `replaceMetadata` read and write inside
  that transaction, so no other write can land between the two.
  `deletePrefix` deletes the key range with one request.
- **The body cannot await.** The helper takes a synchronous function that
  places requests. A Dart `await` between two requests would let the
  transaction commit before the second one was placed, so the helper's
  parameter is a plain function: nothing in it can be awaited. A body
  written `async` still type-checks, so the helper refuses one at run time:
  it aborts the transaction and throws a `StateError`. That check is not
  covered by a test.
- **Failures are typed.** An aborted transaction fails with the error the
  browser gave it, a request error, or what the body threw. A
  `QuotaExceededError` (by its `name`, however it arrives) becomes
  `StorageFullError`; anything else becomes `WriteError`. After a
  backing-store error Chrome may close every connection of the origin, and the
  later writes then fail with an `InvalidStateError`; the backend remembers
  the first failure and says in that error's cause that an earlier write
  failed and that this failure might follow from it. It states no more: the
  same error name can have another cause in another browser. The remembered
  failure is forgotten when a write commits. It does not reconnect. Held by
  the "an InvalidStateError after an earlier failed write" group of
  `test/platform/web/indexed_db_commit_battery.dart`.
- **A callback cannot strand its call.** A throw inside the handler of a
  request or a transaction escapes into the page, and the future of the
  call that waits on it never completes. Every such handler (`onsuccess`,
  `onerror`, `oncomplete`, `onabort`, `onupgradeneeded`) is built by one
  helper, `_guarded`, which completes the call's future with the error:
  a `StorageError` or `StateError` as it is, anything else as a
  `ReadError` or `WriteError` by the path the call is on; a handler of an
  upgrade also aborts its transaction, so a half-built schema never
  commits. The two exceptions have no future to settle: the connection's
  `onversionchange` (it only closes the connection) and the read callback
  of a write body, whose throw aborts the transaction and so fails the
  write. Held by the "a callback that throws settles its call" group of
  `test/platform/web/indexed_db_commit_battery.dart`.
- **The level.** The transaction is opened with the bucket's `Durability`
  as its `durability` option (see **Durability mechanics**).

What the battery does not prove: a real quota abort in a real commit. Its
cases make the browser abort a transaction after its last request succeeded
or throw from `put`, which proves the waiting and the mapping.
`navigator.storage.estimate()` is not used: its number is advisory. A
browser may also evict an origin's data whatever the level.

### The chunk layer

`ChunkedBackend` (`lib/src/decorators/chunked/`) stores an object under a key
`K` as a manifest record `K__manifest` (an empty body; its metadata holds
`generation`, `chunkCount` and `totalSize`, and `cellar.crc32` when the layer
keeps a checksum, then the caller's keys) and chunk
records `K__g<generation>__c<index>`. A write takes a random generation (see
**Two tabs on one store**), puts its chunks, then the manifest naming it, then
removes the records the manifest does not name. Only the commit is serialised
in one instance, by a queue per key, and the removal runs only when no reader
of the key, in any tab, holds it.

- **Exact keys, never a prefix.** The key grammar allows underscores, so the
  prefix `a__g` also begins the records of an object stored as `a__gallery`.
  Deleting or writing a key `a` that holds no object, by a prefix built from
  `a`, destroyed `a__gallery`. The layer deletes exact record keys only, and
  takes a record for `K` when it is exactly `K__g<digits>__c<digits>`
  (`chunkRecordsOf`). Another object `U` owns `U__manifest` and
  `U__g<n>__c<m>`, and the tail splits only one way, so none of them equals a
  record of `K` unless `U` is `K`.
- **`deletePrefix`.** A prefix is a raw string prefix of KEYS, not of
  records. A prefix that is empty or ends in `/` is forwarded to the backing
  as it is: a record is a key plus a suffix, a key cannot end in `/` and a
  suffix holds none, so every record that begins with such a prefix belongs
  to an object whose key begins with it. Any other prefix can end inside a
  record's suffix or inside another key's `__g` (`a__g` begins the chunks of
  `a` and the records of `a__gallery`; `a__man` begins the manifest of `a`).
  The layer lists the records under it, takes those whose owner's key begins
  with the prefix (a manifest's key, or a chunk record's, by
  `chunkRecordOwner`), and removes each owner whole by exact record keys: the
  manifest first, then its chunks. That includes chunk records no manifest
  names. With the capability the owners go in atomic steps of at most 500
  records, an owner never split across steps; one owner larger than that is a
  step of its own.
- **Garbage.** A chunk record of `K` is garbage when the manifest does not
  name it: another generation, an index at or past `chunkCount`, or any chunk
  when there is no manifest. Every commit, and a `delete`, removes the key's
  garbage except the chunks of a generation a writer, in this tab or another,
  is still filling, so a shorter rewrite keeps no tail. A write that fails
  removes the chunks it put, best effort. Garbage that neither removed (a tab
  that died mid-stream, a failed removal) is removed by the next commit or
  delete of that key, or by the sweep. A `delete` removes the manifest and
  every such chunk record of the key, whatever its generation, so a deleted
  key leaves nothing behind. While a read of the key is running in any tab,
  the chunk records stay and the next commit, delete or sweep removes them. A
  `deletePrefix` removes the chunks of the writes that are filling a key under
  the prefix: each fails with `WriteError` at its commit, which names its own
  chunk records as present.
- **The commit with the capability.** A backing may offer three steps beyond
  the contract (`ChunkStore`, offered as `capabilities.chunkStore`): key-only listing, a
  batch of puts and exact deletes applied all or nothing, and a metadata
  change that keeps the written time. The raw IndexedDB backend offers them
  (`getAllKeys`, and one `_write` transaction each). A buffered `write`
  puts every chunk, the manifest and the removal of the chunks it replaces in
  one transaction. `writeStream` and `copy` put each chunk as it fills (a
  transaction cannot stay open across a stream) and commit with one
  transaction: the manifest and the removal of the chunks it replaces.
  `delete` removes the manifest and its chunks in one transaction. Garbage of
  the key beyond those chunks, when there is any, goes in a transaction after
  it. `replaceMetadata` is one transaction, and the metadata
  change takes the generation, chunk count and size it finds in that
  transaction, so a write that committed meanwhile keeps its pointer.
  `list` reads keys, then each manifest record once, and no chunk.
  `listPage` pages the same keys: `listKeys` takes an `after` key and a
  `limit`, and a page asks for `limit` RECORD keys, so an object's chunk
  records fill a page too and a page may return fewer manifests than the
  limit, or none. The cursor is `r` and the last record key examined, so a
  page of chunk records only still moves the walk on, and it is null once
  fewer records than the limit come back. Over a backing without the
  capability the layer passes the backing's own `listPage` through, and
  keeps the manifests among its records. An entry's size is the manifest's
  `totalSize`.
- **The commit without it.** Over any other backing the same work is ordered
  single-record steps: chunks, manifest, removal of the garbage;
  a delete removes the manifest first, then the chunks; a metadata change
  reads the manifest and calls the backing's `replaceMetadata`, both inside the
  key's queue. A reader still sees the old object or the new one, never a
  mix. The limits: more garbage after a failure, and a write from another
  process that commits between a metadata change's read and its write has its
  pointer overwritten with the old generation, whose chunks are gone, so the
  object is unreadable.

Held by `chunk_records_battery.dart` (which records are a key's),
`chunked_commit_battery.dart` (a key never destroys another; every failure
point of `write`, `writeStream`, `copy`, `delete` and `deletePrefix` over a
backing with no capability), `chunked_atomic_battery.dart` (the same layer over a backing with
it) and the "chunk layer over the browser" group of
`indexed_db_commit_battery.dart` (transactions counted in real Chrome, a
listing that opens no value cursor, a commit that aborts leaves no record of
the new object).

### The IndexedDB record shape

Each bucket is its own database (`{name}__{bucket}`), so
`wipeBucket` is one atomic `deleteDatabase`. Objects above the chunk
size split into chunk records + a manifest. Per-record fields: `body`
(ArrayBuffer), `contentType`, `metadata`, `writtenAt` (ms-epoch UTC,
stamped on every put — IndexedDB tracks no timestamps, and this is what
makes `ObjectInfo.lastModified` non-null on web; a record without it is
corruption, not a compat case), and `rev` (the record's etag, new on every
put and every metadata change; a record without it reads as `t` plus its
`writtenAt`). A record's `body` is always all of its own
buffer: the browser stores a typed-array view together with its whole
underlying buffer, so `_buildRecord` copies bytes that are a slice of a
larger buffer (a chunk cut from an object) before it hands them over, and no
caller can reintroduce the copy per chunk. Schema changes bump `_dbVersion` with a
migration in `onupgradeneeded`; a new null-defaulting field needs none.

A bucket database holds two object stores, `_storeName` (the object
records above) and `_volumesStore` (the volume registry, one record per key:
`databaseName`, and under `.tombstone/<database name>` one for each database
that is to be deleted, with its `kind` (a delete or a copy) and the time it
was put); `_dbVersion` names the schema version (3), all in
`lib/src/backends/indexed_db/indexed_db_backend_web.dart`. A database made by
1.0.0 (version 1) goes straight to version 3. A development build made version
2 with the registry in a store called `engines`; the upgrade to 3 deletes that
store when it exists, and the databases a development build named
`<bucket>__engine__<key>` are not looked for, so someone who ran one removes
them from the browser's storage by hand.

Three rules govern how that schema moves and how tabs share it:

- **Schema changes are rungs, not guards.** `onupgradeneeded` reads
  `event.oldVersion` and runs an ordered ladder, each rung saying what
  the version that introduced it changed. A database at version N runs
  rungs N+1 upward; a fresh one runs all of them. A new rung is appended
  and `_dbVersion` bumped — an earlier rung is never edited, because
  installs have already run it. The versionchange transaction is passed
  in, so a rung that transforms records rather than adding a store has
  what it needs.
- **A connection closes itself when another needs to upgrade.** Every
  connection this package holds sets `onversionchange` to close, so a
  newer build in another tab upgrades instead of waiting for this tab to
  die. Operations reopen lazily, so a closed connection costs nothing,
  and a `blocked` open is therefore not an error: it proceeds as soon as
  the other connection lets go.
- **A deleted volume's database is removed by tombstone, never waited
  for.** `IDBFactory.deleteDatabase` stays pending while any connection to
  the database is open, and an engine may hold one for as long as the tab
  lives. So a delete removes the record and puts a tombstone, in one
  transaction, and then asks for the deletion without waiting: the call
  returns after the transaction. A tombstone is removed when the browser
  reports the database gone. A tab that closes first leaves it, and
  `IndexedDbBackend.sweepTombstones` asks again for every tombstone. `Cellar`
  starts it without waiting each time it opens a bucket, so an open is never
  slower for it, and it returns when each request is answered or blocked,
  never when a blocked one finishes. A copy puts the tombstone of its new
  database first and removes it in the transaction that puts the
  destination's record, so a copy that dies before that commit leaves a
  tombstone, and the sweep removes the half copy once it is a day old (see
  [Volumes](#volumes)). That transaction requires the tombstone to be there
  still.

---

## Errors

A failure that can happen at run time is a subtype of the sealed `StorageError`, which implements `Exception`, and is meant to be caught. A programmer's mistake is an `ArgumentError`, a `StateError` or another real `Error`, thrown before anything is changed and outside `StorageError`. The names stay `…Error` for both.

The family (`lib/src/core/errors.dart`): `ObjectNotFoundError`, `EncryptionKeyMissingError`, `CorruptedObjectError`, `CorruptedMetadataError`, `ChunkVerificationError`, `InvalidHeaderError`, `InvalidKeyError`, `KeyConflictError`, `WriteError` and its `StorageFullError`, `ReadError`, `PreconditionFailedError` and `VolumeInUseError`. Every one carries the key the caller used.

`CapabilityMissingError`, `ArgumentError` and `StateError` are mistakes of the calling code and are not caught: `on StorageError` does not catch them, and a caller who may meet a missing capability reads `capabilities` first. Because `CapabilityMissingError` is outside the family, a layer that turns a record's key back into the caller's key handles it beside `StorageError` (`rekeyedCapability`), so it names the key the caller used too.

---

## Capabilities

What a backend can do beyond the contract is a value, `BackendCapabilities`
(`lib/src/core/backend_capabilities.dart`), read from
`StorageBackend.capabilities`. Each field is the object to call, or
null: `volumes` (a `VolumeHost`), `chunkStore` (a
`ChunkStore`, the atomic steps the chunk layer uses) and `mover` (an
`ObjectMover`, which moves an object to another key as one step of its store and
keeps the time it was written: a rename where the store has one, a copy of the
records committed in one step where it has none) and `storedBytes` (a
`StoredBytesReporter`, which says what a backend did to the stored bytes of its
objects, see [Stored-bytes reports](#stored-bytes-reports)) and `conditions`
(a bool: the backend checks `ifAbsent` and `ifMatch` inside the commit and
keeps an `ObjectInfo.etag`, see [Etags and
conditions](#etags-and-conditions)) and `otherWriters` (an `OtherWriters`,
what a backend knows of other instances that change its store, see [Other
writers](#other-writers); the filesystem backend and the raw IndexedDB store
offer themselves, the chunk and encryption layers their backing's or inner
backend's object unchanged, and the in-memory backend and `ForwardingBackend`
offer null) and `verifier` (an `ObjectVerifier`, which checks one object's
stored bytes against the checksum kept with it, see
[Checksums](#checksums); the filesystem backend and the chunk layer offer
themselves, the encryption layer its inner backend's, and the in-memory
backend and `ForwardingBackend` null) and `materializer` (an
`ObjectMaterializer`, which hands out a platform-local handle of an object, see
[Materialize](#the-facade); the filesystem backend and `IndexedDbBackend`
offer themselves, the encryption layer itself when its inner backend offers
one, and the bare chunk layer, the in-memory backend and `ForwardingBackend`
null) and `persistence` (a `PersistencePermission`, which reads and requests
whether the system may delete the bytes without asking, see
[Persistence](#persistence); `IndexedDbBackend` offers its own, the chunk and
encryption layers their backing's or inner backend's unchanged, and the
filesystem backend, the in-memory backend and `ForwardingBackend` null). The
value is fixed for the life of the backend and built once, in its constructor.

**The law.** A method of `StorageBackend` works on every backend. Anything a
backend may lack is a capability, a field of `BackendCapabilities`, present or
absent. Absence is declared, never thrown from inside an operation, and the
layer the application talks to (`StorageScope`, `Cellar`) turns a call that
needs a missing capability into one error, `CapabilityMissingError`
(`lib/src/core/errors.dart`), whose `capability` names the field (`conditions`,
`volumes`, `storedBytes`, `verifier` or `materializer`), `backend` names the
stack and `needed` says what asked for it. The one place a backend itself
refuses is a parameter that asks for a capability it declared absent: a write,
a delete or a metadata change that carries `ifAbsent` or `ifMatch` on a
backend whose `conditions` is false throws the same error, before it changes
anything, through `refuseWriteConditions` and `refuseMatchCondition`
(`lib/src/core/conditions.dart`). Two walls hold it: `make test-guards`
refuses a `throw UnsupportedError` or `throw UnimplementedError` in `lib/`
outside a `*_stub.dart`, and `test/batteries/capability_law_battery.dart`
states, by hand for every stack the runners build, the exact set of
capabilities the stack declares (`offers`), serves one small real use of each
it declares through a `StorageScope`, and checks that each one it does not
declare is refused with `CapabilityMissingError` and changes nothing; a
capability that silently appears or disappears fails there.

`conditions` is true for `FileSystemBackend`, `IndexedDbBackend` (the raw store
gives every record an etag) and the in-memory test backing, which can be built
without it; `ChunkedBackend` and `EncryptedBackend` answer their backing's and
inner backend's, and `BackendCapabilities.none()` has false.
`ForwardingBackend` answers its inner backend's `conditions` and null for the
rest of the table below.

| Backend | `volumes` | `chunkStore` | `move` | `storedBytes` | `conditions` | `verifier` | `materializer` | `persistence` |
|---|---|---|---|---|---|---|---|---|
| `FileSystemBackend` (native) | a host of its own | null | itself: a rename | its own reports | true | itself | itself | null: only the facade knows which folder it is |
| `FileSystemBackend` (web stub) | null | null | null | null | false | null | null | null |
| the raw IndexedDB store inside `IndexedDbBackend` | null | itself | null: IndexedDB has no rename | null: its records are not objects | true | null | null | null |
| `IndexedDbBackend` | a host of its own | null | the chunk layer's (below) | the chunk layer's: a volume is no object, so it reports nothing | the chunk layer's | the chunk layer's | itself | its own: a `BrowserPersistence` over `navigator.storage` |
| `ChunkedBackend(inner)` | the backing's | null | its own when the backing offers a chunk store (below), else null | its own, never the backing's | the backing's | itself | null | the backing's |
| `EncryptedBackend(inner)` | the inner backend's | null | its own when the inner backend offers one, else null (see below) | the inner backend's, without the hidden decrypt temps; null when the inner offers none | the inner backend's | the inner backend's | itself when the inner backend offers one, else null | the inner backend's |
| `ForwardingBackend` and its subclasses | null, until a subclass overrides `capabilities` | null, likewise | null, likewise | null, likewise | the inner backend's | null, likewise | null, likewise | null, likewise |
| `InMemoryBackend` (test helper) | null | null | itself, so the batteries run both of `StorageScope.move`'s paths | its own: the exact reference | true, or false when built without | null | null | null |
| `AtomicBackend` (test helper) | null | itself | null | null | its memory's | null | itself | null |

**A move keeps the time the object was written, on every stack `Cellar.open`
builds.** On the filesystem that time is the file's modification time, which
cellar never sets and a rename carries. In a record store it is a field cellar
itself stores, so the chunk layer carries it with the bytes: over a chunk store
its move copies the chunk records under the destination's names one at a time
(never the whole object in memory), then makes ONE `applyAtomically` step that
puts the destination's manifest with the source manifest's written time
(`writtenAt`) and deletes the source's manifest and chunk records, and the old
records of a replaced destination, under the key rule's checks for the
destination with the waiver for an existing destination. A crash before the
step leaves the source whole and, under the destination's names, chunk records
no manifest names; after it, the destination only, never both. The records of a
move that died are garbage like those of any dead write: the next commit to the
destination key removes every chunk record of another generation, and a delete
of it removes them all. The move reads its source as a reader, and its commit
holds both keys: the source's chunk records go in the same step when no other
read of the source is running, else the last reader removes them. A chunk layer over a backing with no chunk store cannot
put a record's time, so it offers no mover and a move there is the scope's copy
and delete, which takes the time of the copy: that is the one case outside the
stacks cellar builds itself. A move that re-encrypts (two different keys) writes
new bytes and takes a new time.

**Move.** `StorageScope.move` calls `capabilities.mover` when the backend
offers one, and copies then deletes the source when not; both go through the
scope's error wrapper, and `Cellar.move` announces the same keys either way.
`ObjectMover`'s promise: afterwards the destination holds the object with its
content type, metadata and last-modified time and the source holds none (a move
writes no bytes, so the time the object was written stays, as it does for a
metadata change); a crash leaves the source,
the destination or both, never neither, and never a destination that holds one
object's bytes with another's metadata; a missing source throws
`ObjectNotFoundError` naming it and changes nothing; the key rule of a write
applies to the destination, and a refused move leaves the source as it was.
`EncryptedBackend` moves by the keys its resolver gives, as `copy` decides:
an object that is not encrypted, two keys that do not resolve (a locked copy)
and the same key on both sides are the inner backend's move, since the
ciphertext does not depend on the storage key; exactly one resolved key throws
`EncryptionKeyMissingError` and moves nothing; two different keys re-encrypt
into the destination and then delete the source; that move writes new bytes,
so it is the one move that takes a new time. Held by the "the move
capability" group of `lib/src/testing/storage_backend_conformance.dart` (every backend that
offers one), the "move over …" groups of `batteries/scope_battery.dart` (one
result whether the stack renames or copies), the "move key-resolution matrix"
group of `batteries/encrypted_battery.dart`, the "The mover" group of
`batteries/stack_battery.dart`, `batteries/move_time_battery.dart` (the time,
the records left, over a chunk store on the VM and over IndexedDB, plain and
encrypted, in Chrome), the "move" and "a step with written times" groups of
`batteries/chunked_atomic_battery.dart` (the one step, pinned) and the "a
move" group of `platform/web/indexed_db_commit_battery.dart` (the requests of
the commit, and a commit that aborts).

`ForwardingBackend` (`lib/src/decorators/forwarding/forwarding_backend.dart`)
is the public base for a decorator of one's own: it forwards the whole
contract to `inner`, and it obeys the ownership law like the other
decorators. Its `dispose()` marks the wrapper disposed and never touches
`inner`, so every forwarded member then throws `StateError` while `inner`
keeps working for whoever built it.

Two rules:

1. **A wrapper computes its value from its inner backend's, and never offers
   what it cannot deliver.** A wrapper that does not understand a capability
   offers null for it. A layer is not what it wraps: a chunk layer is not a
   chunk store, and a wrapper that changed the bytes a volume holds would
   not offer the host.
2. **The full constructor is the wall.** Every field of the
   `BackendCapabilities` constructor is required, so a capability added later
   stops every wrapper from compiling until it decides to offer or hide it.
   `BackendCapabilities.none()` is the answer of a backend that offers
   nothing, and the default of `ForwardingBackend` apart from `conditions`,
   which it takes from its inner backend. `make test-guards`
   refuses a type test or a cast to `VolumeHost` or `ChunkStore`
   anywhere in `lib/`.

To add a capability, follow the recipe in [`UPDATING.md`](UPDATING.md).

### Stored-bytes reports

A size limit that is kept as writes happen needs a bucket's stored bytes
without a walk. `capabilities.storedBytes` (`lib/src/core/stored_bytes.dart`)
lets the store that performs a mutation say what it did, and the lifecycle
runner keeps a total from those reports between walks.

**The quantity.** Stored bytes are exactly what `listPage` answers as
`ObjectEntry.storedBytes` for a key, on the same backend at the same moment:
the body's size on the filesystem, the manifest's total size in the chunk
layer, the ciphertext size through the encrypted layer. A key that a listing
does not return (a sidecar, a write temp, a chunk record, a hidden decrypt
temp) has none and is never reported. A report of 0 means no object, so an
empty object is the same as none in a total.

**The law of a report.** There are three reports: a notice,
`StoredBytesChanging(key, before)`; `StoredBytesChanged(key, before, after)`;
and `StoredBytesUnknown(prefix)` for objects whose keys begin with a raw string
prefix and changed by an amount the backend did not measure.

- A notice is made inside the key's commit queue, after `before` is read and
  before the first step that can change what a listing answers for the key
  (the sidecar commit and body rename; the manifest put or the atomic step;
  the delete of a body or a manifest), synchronously. The queue is not
  reentrant, so a report is made from inside the routine that holds the key.
- Every notice is closed, on every path: by `changed` once the commit point
  has passed (`after == before` when the mutation failed before it and nothing
  changed), or by `unknown` when the backend cannot say what happened, as
  when the source of a move cannot be checked after the rename. A failure
  after the commit point still closes with what is true. A move gives a notice
  for each of its two keys.
- A mutation that changes nothing a listing answers and never starts a commit
  (a delete of a key that does not exist, a refused key, a failure before
  `before` is read) makes neither.
- The closing `changed` is made before the mutation's future completes,
  synchronously. A caller that awaits a write and then asks a listener's total
  sees the write in it.
- Reports for one key arrive in the order the mutations committed, and each
  one's `before` is the previous one's `after`: the size is read inside the
  key's commit queue, never before it.
- A prefix delete and every other change of objects that is not measured
  report `unknown` before the work starts and again after it ends,
  also when it fails part way, so a count that began in between is spoiled by
  the second.
- A listener that throws does not fail the mutation and does not stop the
  other listeners; the error goes to `Zone.current.handleUncaughtError`.

Nothing relies on when a listing changes relative to a report. A layer over a
backing that goes on working after its record is visible (a chunk layer over a
store whose `write` returns later than the record can be read) reports later
than a listing can show the change, and the notice, which names the key before
the first visible step, is what a walk relies on.

**Who reports what.**

| Layer | Operation | Report |
|---|---|---|
| `FileSystemBackend` | a commit at a key (write, writeStream, copy's destination, move's destination) | a notice with the body file's size read in the queue before the sidecar commit, and `changed` when the commit ends: the new size once the body is renamed, the old one when it failed before |
| | `move`, the source | a notice with the notice of the destination, closed by `changed(source, size, 0)` once the source name is gone, or `unknown(source)` when another file holds the name afterwards or the name cannot be checked |
| | `delete` | a notice with the size from the stat, closed by `changed(key, size, 0)` once the body file is deleted |
| | `deletePrefix` | `unknown(prefix)` before the work and after it, also when it fails part way |
| | the volume operations | nothing: a volume is no object, and no listing shows a change of one |
| `ChunkedBackend` | a commit (write, writeStream, copy, move's destination) | a notice with the manifest's total size read inside the commit, closed by `changed` once the manifest is put or the atomic step succeeded (the old size when it failed) |
| | `move`, the source; `delete` | a notice, closed by `changed(key, total, 0)` in the same place |
| | `deletePrefix` | `unknown(prefix)` before the work and after it |
| `EncryptedBackend` | all | the inner backend's, without notices and changes of a key with the decrypt-temp marker |
| `StorageScope.storedBytes` | all | with a key prefix `p`: notices and `changed` for a key under `p/` with the prefix stripped, others dropped; `unknown(q)` as `unknown(q without p/)` when `q` begins with `p/`, as `unknown('')` when `p/` begins with `q`, else dropped; a notice or `changed` of the bucket's record (see the lifecycle section) is always dropped |

`replaceMetadata`, leftover sweeps, tombstones, sidecars, temps and
`materialize` report nothing.

**The runner's total.** `LifecycleRunner.knownBytes(bucket)` is the stored
bytes of a bucket when the runner knows them, else null (`estimatedBytes` is
the looser number, in the lifecycle section of the facade). Outside a walk a
`changed` report moves the total and an `unknown` report makes it unknown; a
notice changes nothing. A scope whose backend reports nothing never has a known
total. The timer that starts a pass never arms a delay longer than
`timerStep` (one day), since a browser fires a timer of more than 2^31 − 1
milliseconds at once: a long `runInterval` is waited out in steps.

**A walk beside writes.** A walk reads pages for a while and reports arrive
meanwhile. The listing is unordered and its cursor opaque, so the runner
cannot ask whether the walk has passed a key. It keeps the sum of the keys it
meets that no report named, follows each key a report or a notice names (at
most `maxTouched` of them, default 1024), and settles each at the end: a key
the walk met after its first report counts as its last reported size, any
other as its last reported size less its first reported `before`. A notice
puts its key among the followed ones before any listing can show the change,
which is why the rule needs no timing: whether a listing shows a change
before or after its report, the key is followed already. The keys whose
notice is open when the walk starts are followed from its first page. The runner's own age
evictions take no room among the followed keys. The result is exact unless an
`unknown` report arrived, more keys than `maxTouched` were named, a notice
was still open when the walk ended (its commit has not said what it did), or a
key that existed was deleted during the walk and not met after it (the one
case of the rule itself: the walk either counted the key before the delete or
reached its place after, and nothing says which). Then the total stays what
the reports made of it (maybe unknown) and the walk's number is only an
estimate. Every pass reseeds the total.

**What a report cannot see.** A rename that the operating system hides from a directory read running at the
same moment, are seen only by the next walk. The writes of another process or
browser tab are seen through [Other writers](#other-writers).

Held by `batteries/stored_bytes_battery.dart` (the reports of every stack, the
law, the scope's mappings; with `platform/native/file_system_stored_bytes_battery.dart`
for the silence of volumes, every notice closed and a report made exactly when
the listing changes at every point where a filesystem operation fails, and
`platform/web/volumes_battery.dart` in Chrome),
the "the stored bytes it knows" and "a layer that reports after its record is
visible" groups of `batteries/lifecycle_battery.dart` (the runner, a walk beside
writes and its inexact cases, over a `SlowBackend` from `harness/slow_backend.dart`
whose calls return a few turns after their record is visible), the "the timer"
group of the same file (the stepped timer), and
`batteries/stored_total_model_battery.dart` (seeded random sequences compared
with a fresh walk, over the slow stack too).

### Other writers

A second instance on one store (another tab, process or isolate) writes without
telling the first, so a total kept from one instance's reports is false the
moment the other commits. `capabilities.otherWriters` (`OtherWriters`,
`lib/src/core/other_writers.dart`) lets a backend say so: `mark()` answers a
number that is different from the last answer when another instance has
committed since, `settle()` completes when every commit counted before the last
`mark()` is visible to a listing. A commit of this instance, whether it
succeeds or fails and however many are in flight, never moves the mark. A
backend that cannot tell offers null, and the runner then works as it does for
one writer.

**Where the count lives.** On the filesystem it is the number of commits in the
bucket's clock file (`.cellar/clock`), which every commit raises under the
clock's lock; the backend subtracts the commits it made itself, so the mark is
the commits of the others. On IndexedDB it is one record of the objects store at
the key `''`, the empty string (no record key is empty, and it sorts before every
other, so a range that begins after it loses nothing), raised inside the
transaction of every commit of an object: `applyAtomically`, `changeMetadata`,
`delete`, `deletePrefix` and `copy`, never a put of a chunk of a fill and never
a change of the volume registry. The range of every listing of the empty prefix begins after
it, so it is in no listing, count or sweep, and a wipe puts it back raised. The
other ranges of the store start at a key that is not empty: the checks of a
write (`present`, the look for an object under a key) and every prefix of a
key. The record of the
lifecycle runner is no object: a commit whose only records belong to the state
key leaves the count alone.

**Why the filesystem needs `settle()`.** A filesystem commit counts before its
change is visible, and holds its stripe lock from before it counts until after
its change. An instance that reads the count and then passes through every
stripe lock has waited for every commit that had counted. A commit that counts
after the read shows as a different mark later. IndexedDB counts and shows a
commit in one transaction, so its `settle()` completes at once.

**Own commits on the web.** The instance counts its own completed commits when
their transactions complete, and `mark()` reads the record through a
`readwrite` transaction that writes nothing. Transactions whose scopes overlap
run in the order they were created, and every counted commit opens the objects
store, so every commit created before a `mark()` has completed, and been counted,
before the `mark()` reads, and none created after it has: neither a commit in
flight nor a failed one (never counted, since it never completes) moves the mark.

**The runner.** Each bucket keeps the mark at which its known total was proven.
A walk takes a mark, settles, reads its pages, takes a mark again, and is exact
only if the two are equal; `countBytes` asks for the mark before it answers from
the known total, and walks when it differs. With `enforceOnWrite` each instance
holds its own view of the size, its last walk plus its own changes, within the
limit: with several instances the bucket can pass its limit by what the others
added since this instance's last walk, and the timer's pass, which always walks,
corrects it.

**Limits.** Without file locks (`onNotice` of the filesystem backend says so) the
count is not exact. A scope with a key prefix hears of commits under other
prefixes, a false alarm that costs a walk. An engine's writes to a volume are
never counted, and neither is a change of a volume's place.

**Owed cleanups.** When another instance reads a key, a commit cannot remove the
old chunks of it, and the cleanup it owes is refused. The chunk layer keeps up to
1,024 such keys, oldest first (a full set forgets its oldest, which the sweep at
the next open finds), and when any commit or delete of any key ends it tries the
cleanup of one of them in the background, exactly as the sweep treats a key with
candidates. A refusal puts the key back at the end; an empty set costs a commit
nothing.

Held by `platform/native/file_system_other_writers_battery.dart` and
`platform/web/indexed_db_other_writers_battery.dart` (the count, own commits that
fail or are in flight, the state record, the reserved record and the records
that sort after it),
`batteries/two_writers_battery.dart` (a known total against a fresh walk with a
second instance, and two writers that each enforce a limit, a pass of either
leaving the bucket within it, on the filesystem and in Chrome) and the owed-cleanup case of `batteries/chunk_coordination_battery.dart`.

### Persistence

A browser may delete everything an origin stored (IndexedDB and the origin
private file system together, so every bucket and every volume) when the
device is short of space, and Safari does it after seven days of use without
a visit, until the origin is granted persistence (`navigator.storage.persisted()`
and `persist()` of the WHATWG Storage standard). `capabilities.persistence`
(`PersistencePermission`, `lib/src/core/storage_persistence.dart`) is how a
backend says so: `state()` asks the system each time, since a grant can be
revoked, and `request()` asks it to grant and answers what holds afterwards,
a refusal being `StoragePersistence.bestEffort`, never an error.

`IndexedDbBackend` offers a `BrowserPersistence`
(`lib/src/backends/indexed_db/browser_persistence.dart`, pure Dart) over the two
calls it reads from `navigator.storage` of the global scope: a missing
`persisted` (no secure context, an old browser) is `unknown`, a missing
`persist` (a worker) leaves `bestEffort` as the answer of `request()`, and a
call that throws is `unknown`. The chunk and encryption layers pass the
capability through unchanged, since they do not change where the bytes live.

`Cellar.persistence` and `Cellar.requestPersistence` answer for the top of a
bucket's stack and never throw `CapabilityMissingError`: the capability's
answer when there is one, else, for a cellar that placed the bucket itself,
`bestEffort` for a bucket in the cache root (`Lifecycle.inCacheRoot`, where the
system deletes files when it is short of space) and `persistent` for any other,
else `unknown` (`Cellar.atPath`, `Cellar.withBackends`). Cellar never requests
on its own: a browser may show a prompt and grants more readily inside a
user's action, so the application chooses the moment. `Cellar.open` calls
`onNotice` once when a bucket meant to last (no lifecycle, or one outside the
cache root) answers `bestEffort`.

Held by `batteries/persistence_battery.dart` (every row of the browser's table
against fakes, a revoked grant, the facade over a fake permission and through
the decorators, and `lastingStorageIsBestEffort`, the decision of the notice, over fakes), the persistence ability of `batteries/capability_law_battery.dart`,
`platform/native/file_system_persistence_battery.dart` and
`platform/web/indexed_db_persistence_battery.dart` (the answer equals the
Storage API's, read directly, in Chrome).

### Checksums

A checksum notices corruption: a bad sector, a write the filesystem tore. It
is a CRC-32 (`lib/src/core/crc32.dart`) of the
bytes as the layer stores them, so under encryption it is of the ciphertext.
It does not say who wrote the bytes or whether two objects are equal, and
cellar offers no content digest: the digest of an encrypted object's plaintext
kept beside it would say what the object is.

**Where the CRC lives.**

| Stack | Place | Form |
|---|---|---|
| `FileSystemBackend` | `crc32` of the `body` of the sidecar's current entry (**The filesystem sidecar**) | eight lower-case hex digits |
| `ChunkedBackend`, `IndexedDbBackend` | the manifest's metadata, under `metaCrc32 = 'cellar.crc32'` (`lib/src/core/reserved_metadata.dart`), one of `chunkedMetadataNames`: the layer refuses it from a caller and strips it from what it answers | eight lower-case hex digits |
| `EncryptedBackend` | none of its own: the inner backend's checksum is of the ciphertext it stores | |

The name of the manifest entry carries the algorithm, as the sidecar's field
does: a stronger checksum later is another name, and an old object is never
misread.

**When it is computed.** Only for a bucket with `BucketConfig.checksum`, as the
bytes pass: `FileSystemBackend(checksum:)` and `ChunkedBackend(checksum:)`
(passed on by `IndexedDbBackend`) take the flag. The filesystem has one more
case that is no flag's: a body written with a content type or metadata is
walked for a CRC, since its sidecar holds one anyway. A write of an object with
no metadata, in a bucket with no checksum, runs no CRC pass over its bytes,
also over a key that has a sidecar, which the commit removes: that is the cost
rule, held by `platform/native/file_system_checksum_battery.dart`, which counts
the walks over a chunk. The one case that needs a CRC to tell two bodies of the
same size and time apart is computed by the commit, as before.

**The cost on the filesystem.** With the flag every commit writes a sidecar,
also for an object with no content type and no metadata, since the sidecar is
where the checksum lives. That is one more small file with its own temp, flush
and rename for each such object: a plain write is one body temp flush, one
rename and one folder flush (`flushes: 2, renames: 1`), and with the flag the
sidecar's temp flush and folder flush and its rename join them (`flushes: 4,
renames: 2`), the counts of an object that has metadata. `replaceMetadata` to
nothing keeps the sidecar. A `copy`, whose body the operating system copies,
takes the CRC from the source's entry when that entry names the source's
current body and the source is still that body after the copy, and reads the
new temp once otherwise; a `move` carries what the source's entry holds. The
sidecar of an object with no metadata is a sidecar as cellar writes one
(`Sidecar.isWrittenByCellar`), and the leftover sweep treats it like any other.
Crash safety is the sidecar's own: the checksum is written with the identity of
the body it names, so a kill at any point leaves the old object or the new one
and `verify` never reports damage for either. Over a chunk layer the CRC is
one more field of the manifest that is committed last, at no further cost.

**`verify`.** `ObjectVerifier.verify(key)` reads the stored bytes once and
compares. `FileSystemBackend` stats the body and takes the entry of the sidecar
that names it (as `head` does); no entry, or no CRC in it, is `noChecksum`.
A file that another program rewrote has another modification time, so no entry
names it and `verify` answers `noChecksum`: by cellar's rule for other writers
it is that program's object, not damage. Only damage that leaves the size and
modification time as they were (a bad sector, a torn write the filesystem did
not catch) is `CorruptedObjectError` on the filesystem; over the chunk layer any
changed chunk record is caught.
After a mismatch it stats again: another size or modification time means the
object was replaced meanwhile, and the check starts over, at most four times,
then `ReadError` whose cause says the object kept changing; the same identity
is `CorruptedObjectError`, whose `cause` names both values. It takes no key
queue, since it would hold a key for the length of a large file. The chunk layer
runs inside `readingObject`, so the generation it reads stays whole while it
compares; a manifest with no CRC is `noChecksum`, and a missing chunk stays the
error it is. `Cellar.verify` and `StorageScope.verify` call it, and throw
`CapabilityMissingError` for `verifier` over a stack with no verifier.

**`verifyReads`.** `read` compares before it returns and `readStream` when the
stream ends, ending with `CorruptedObjectError` in place of a normal end: the bytes
it delivered before are already with the caller. An object with no checksum is
read as without the flag. `readRange` and `materialize` are not checked, since
a range is a part and a handle is a link, a descriptor or a file the caller
reads by itself. On the filesystem the read takes the body's facts and its
sidecar entry before it reads (one more small read per whole read), and a
mismatch is compared with a stat taken after: a changed identity means the
object was replaced while it was read, the reader got a whole old body, and
the read stands. The chunk layer compares against the manifest the read
started on.

**The plaintext store of an encrypted bucket** that `Cellar` builds under
`.cellar-plaintext/` never gets either flag: it holds decrypted copies that are
wiped at every open.

**Held by** `batteries/checksum_battery.dart` (every stack: the operations,
one changed byte, no checksum, the flag turned on and off over a store, the
verified reads, the key overwritten while a read or a verify holds it) over the
chunk layer with and without encryption in both runners, the filesystem over a
folder, the volatile disk and under encryption, and IndexedDB;
`batteries/checksum_cellar_battery.dart` for the facade and a bucket end to end;
`platform/native/file_system_checksum_battery.dart` for the cost, the crash
safety with the flag on (`forEveryKillPoint`, `forEveryCrashState` and
`forEveryThrowPoint` over a first write, an overwrite and a move) and the four-
attempt bound; and the same-key and stored-bytes batteries, run once more with
the flag on over the filesystem and the chunk layer.

---

## Volumes

Cellar stores **objects**: bytes that land whole and are never edited
where they sit. Some things an app keeps are not objects. A database, a
model file — an engine opens them where they are and rewrites them as it
goes. A **volume** is cellar's second kind of space: a managed place in a
bucket that an engine keeps open and rewrites in place. Cellar gives it a
place and a lifetime and never reads or writes what the engine keeps in it.
No object operation, listing, count, lifecycle pass, stored-bytes report or
commit count reaches a volume, and a volume and an object may have the same
key: they are two spaces.

`Volume` is sealed and has one form per backend kind. `VolumeDirectory`
carries the absolute path of a folder the engine names its own files in.
`VolumeIndexedDb` carries the name of an IndexedDB database cellar owns for
the key, which an engine with an IndexedDB-backed virtual filesystem opens.
A consumer switches on the type exactly once, where it opens the engine;
everything above that holds a `Volume` and names no platform.

`VolumeHost` is the capability: `create` (makes the volume at a key when there
is none, does nothing when it exists), `keys` (by raw prefix, sorted), `size`, `delete`, `copyTo` and
`moveTo`. It is deliberately NOT part of `StorageBackend` — a remote object
store cannot host a space an engine holds open, and the `StorageBackend`
contract is what every backend can honor. A caller finds the host by reading
`backend.capabilities.volumes`: the host, or null. `FileSystemBackend` and
`IndexedDbBackend` each offer a host of their own, a small object and not the
backend, since the backend's `delete` is an object's. `ChunkedBackend` and
`EncryptedBackend` are not hosts: each offers the host of what it wraps, the
same object, or null when that has none. `StorageScope` throws
`CapabilityMissingError` for `volumes` on a null.

**The contract, on every platform.** A delete or move of a volume an engine
holds open either succeeds and cuts that engine off, or throws
`VolumeInUseError` having changed nothing. It never damages a volume, and it
never waits on the engine. It is exact on safety and best effort on loudness:
an engine with every file already open may go on writing into a deleted
volume until it closes them.

**Fencing by incarnation.** Each time a volume comes into being it gets a
random incarnation id (16 hex digits from `Random.secure()`), which is part of
what the engine is given. A delete removes the incarnation, and a later `create`
makes a new one with a new path or a new database name, so an engine that was
still open on the old one can never touch the new one. That is why a delete
needs no lease and no lock held for the life of an engine: an operating
system lock is held only for the length of a commit.

**Volumes bypass encryption and most settings.** The engine owns the bytes
and reads them through its own handle, so `EncryptedBackend` offers the inner
host as it is. A bucket's location, backup flag and `keyPrefix` apply to a
volume; its size limit, eviction, durability, encryption, checksums and
etags do not. An app that needs the contents encrypted asks the engine to
encrypt them.

**The doors and the bulk operations.** `Cellar.volumes` and
`StorageScope.volumes` answer one small object, `Volumes`, with `create`, `list`,
`size`, `delete`, `copy` and `move`; on a `Cellar` each takes `bucket:` (and
`copy` and `move` `toBucket:`), and on a scope those are null. `copy` and
`move` of one key are volume operations and do not look at objects, and the
object `copy` and `move` do not look at volumes. The bulk operations act on
the objects and then on the volumes under the same prefix, at the `Cellar` and
scope level: `deletePrefix`, `wipeBucket` and `wipeOnOpen` delete every volume
whose key begins with the prefix, `moveBucket` (its `filter` sees volume keys
too) and the prefix copies move or copy them after the objects. A volume that
refuses (`VolumeInUseError`) does not stop the rest: the others are done, and
one error names those that stayed. Any other failure ends the operation at
once, with every volume it did not reach where it was; an object part that
fails leaves the volumes untouched. A backend's own `deletePrefix` stays an
object operation.

### The per-backend truths

The one place the two backends genuinely differ.

| | Filesystem (native) | IndexedDB (web) |
|---|---|---|
| where a volume lives | `<bucket>/.cellar/volumes/<key>/.v<16 hex>/`, a folder where no key can lie (a key segment starts with a letter or a digit) | a database `{bucket db}__volume__{16 hex}`, registered in the bucket's `volumes` store by key |
| `at(key)` | under the volume lock (`.cellar/locks/10`): find a `.v…` folder under the key, else create one, flush the folders it created. More than one (only possible without file locks) answers the first by name | one transaction reads the record and puts a new one when there is none |
| creates storage | the folder; the engine names its files in it | no — the engine creates the database |
| `delete` | under the lock, rename the incarnation folder to `.cellar/trash/<id>` in one step, flush, and remove the key's empty folders; after the lock, remove the trash folder. A rename that fails because a file is open (Windows) throws `VolumeInUseError` with nothing changed | one transaction removes the record and puts a tombstone for the database, then the delete of the database is asked and never waited for |
| `move` in a bucket | one rename of the incarnation folder to a new incarnation under the destination key | one transaction re-keys the record: the database is not copied |
| `move` to another bucket | the same rename; across filesystems, a copy that commits and then a delete of the source | a copy that commits, then a delete of the source |
| `copy` | copy every file into `.cellar/staging/<id>/`, flush, rename it into place as the destination's incarnation. Every source file's size and modified time are taken before and after, and a change fails the copy with `VolumeInUseError` and removes the staging folder | a tombstone for the new database first, a whole-database copy (stores, key paths, auto-increment, indexes, keys and values), then one transaction puts the destination's record and removes the tombstone. No in-use net exists |
| `size` | the bytes of the files under the incarnation | a cursor walk over the records of the database, paid here and nowhere else |
| what a crash leaves | `trash/` and `staging/` hold only what cellar put there; the sweep at open (`sweepTombstones`) empties `trash/` at once and `staging/` once a folder is a day old, best effort | a tombstone, which `IndexedDbBackend.sweepTombstones` asks the browser to delete again, started without waiting for each bucket a `Cellar` opens; a copy's only once it is a day old |
| time, commit count, stored-bytes report | none: a volume change is no object change | none: the registry writes count no commit |

Rules that follow from the table:

- **Close the engine before deleting its volume.** On Windows an open file
  makes the delete throw. On POSIX the engine's open files keep working on a
  folder that is gone from the volume space. On web the browser deletes the
  database when the last connection closes, and a tab that closes first leaves
  a tombstone for the next sweep.
- **`size` on web is a byte count, not the engine's notion of file size.** It
  sums every record of every object store: a record counts as its
  `byteLength` when it is an ArrayBuffer or a view of one, as its UTF-16 code
  units times two when it is a string, and as zero otherwise. A virtual
  filesystem keeps a file's contents in one store and its bookkeeping in
  another, and both are counted. Zero means the engine has not created the
  database yet.
- **A copy of a volume an engine is writing is not consistent.** Cellar cannot
  make it so. Close the engine, or use its own tool: SQLite's backup or
  `VACUUM INTO`, LMDB's copy, RocksDB's checkpoint.
- **A lock on the whole volume space of a bucket, for a commit only.** The
  filesystem takes one lock file for the length of each step that changes
  what a volume's place is: finding or making an incarnation, a rename and its
  flush, the removal of a key's empty folders. Volume changes are rare, and one
  lock makes the folders of a key, which other keys share, safe to remove. A
  lock is never held for long work, since the operating system may kill a
  suspended app that holds one (iOS does, in a shared container): a copy fills
  its staging folder with no lock held, and the recursive removal of a deleted
  volume's trash runs after the lock is let go. A move between two buckets
  holds both buckets' locks, taken in the order of the buckets' folder names so
  two moves in opposite directions never wait on each other, only for its
  rename; where that fails because the two are on different filesystems, the
  volume is copied with no lock held, and then, under both locks, the source's
  incarnation is checked to be the one that was copied, the copy is renamed
  into place and the source is renamed to the trash. A source that changed
  incarnation meanwhile discards the copy and throws `VolumeInUseError`, and a
  source that is gone throws `ObjectNotFoundError`.
- **What a copy is filling is not what a delete left.** The sweep at open
  removes a delete's leftovers (`trash/` on the filesystem, a delete's
  tombstone on web) at once, since nobody uses them. A copy that is being
  filled belongs to another instance that may be running now: its staging
  folder (the folder's own modified time against the clock) and its tombstone
  (the time it was put, which a record carries beside its kind) are removed
  only when they are over a day old, as a Windows tombstone is. A copy that
  runs past a day can be swept, and then it fails instead of committing: on the
  filesystem the rename into place finds the staging folder gone, and on web
  the commit transaction finds its tombstone gone, and either is a
  `WriteError` for the destination key with no volume put there.

Held also by `platform/native/file_system_volume_concurrency_battery.dart` (a copy
in flight against another instance's sweep, the day rule, no lock held across a
copy or a removal, a source that vanishes) and, on web, the "a copy in flight",
"the sweep of tombstones" and "the schema" groups of
`platform/web/volumes_battery.dart`.

Held by `platform/native/file_system_volumes_battery.dart` (the fence, one
incarnation under a race, that objects never see a volume, the operations and
the copy net), `platform/native/file_system_volume_crash_battery.dart` (a kill or
a power cut at every step of a delete, a move and a copy over the volatile
disk), `platform/native/file_system_volume_bulk_battery.dart` (the bulk
operations and the refusal), the "a stack over a backend with no volumes" group
of `batteries/stack_battery.dart`, and `platform/web/volumes_battery.dart` in
Chrome.

---

## The facade

`Cellar` composes everything. Construction is synchronous; `open()` is
the explicit async step that does the real IO (bucket directories,
backup attributes, tombstone sweep, `wipeOnOpen`). Same lifecycle for
every constructor:

- **`Cellar(name, buckets, …)`** — the platform default backend per
  bucket: `FileSystemBackend` on native, `IndexedDbBackend` on web
  (built by `default_backend/`). Native roots are CALLER-SUPPLIED via
  `roots: StorageRoots(support:, cache:)` — required at open(). The
  core never guesses locations: no HOME/XDG/APPDATA conventions, no
  plugin asks, no environment reads. A native open() without roots
  throws one teaching error (pointing at cellar_flutter for Flutter
  apps, explicit roots/atPath for everyone else). Web ignores roots —
  IndexedDB has no directories. Finding an app's folders belongs to
  `cellar_flutter`'s `openCellar`, never to the core: see
  [How and where](#how-and-where).
- **`Cellar.atPath(path, …)`** — the dev brings a filesystem root
  (Downloads, external storage, anywhere path_provider doesn't reach).
  Native-only; also the plugin-free door tests use.
- **`Cellar.withBackends({...})`** — ready-made backends per bucket
  (the low-level kit's entry; caller disposes what it provided).

Decorator application per constructor: `Cellar(name:)` and
`Cellar.atPath` apply only `EncryptedBackend` (when `encryption:` is
configured). Chunking is not applied on native — files go straight to
disk; on web, `IndexedDbBackend` chunks internally (records have a
practical size cap) and that chunking is invisible above it. Wanting
`ChunkedBackend` over any other backend means composing it yourself and
passing the stack to `Cellar.withBackends`.

The structural model — two organizational concepts:

- **Buckets** divide data by category. A bucket is a NAME with
  optional rules attached (`BucketConfig`: lifecycle, encryption
  default, backup opt-out). Names match `[a-z][a-z0-9_]*`; `system_`
  is reserved; validated at construction. Backends know nothing about
  buckets — the facade holds one `StorageScope` per bucket and
  routes by the optional `bucket:` parameter (present on every data
  method; defaults to `defaultBucket`). Cross-bucket operations
  (`copy` and `move` with `toBucket`, `moveBucket`
  with optional key filter) stream through the facade, carrying
  metadata. A move onto the same key in the same bucket (`move`, with
  or without `toBucket`) does nothing to the object and announces nothing,
  and a missing object still throws `ObjectNotFoundError`: a move that copies
  then deletes would, on one key, delete the object. `moveBucket` onto the
  same bucket throws `ArgumentError`. A `move` within one bucket is a rename
  where the backend offers `capabilities.mover`; a `move` into another bucket and
  `moveBucket` are always a copy then a delete, because two buckets are two
  backends: their cost is the object's bytes twice, whatever the backends are,
  and a crash between the two steps leaves the object in both buckets.
  `moveBucket` walks the source with `listPage`, a hundred keys at a time, and
  moves and deletes each key a page returned: a page promises every object that
  exists for the whole walk, so the deletes cost the walk nothing, and nothing
  holds the whole bucket or reads every object's metadata. The keys of a page
  and the key its filter receives are the ones the caller wrote.
  `patchMetadata` is `head` then `replaceMetadata` with the merged map and
  the content type `head` returned: one crash-atomic step on one key, not
  a method of the backend contract.
- **keyPrefix** applies one namespace across the whole cellar (tenant
  scoping: `'user/$uid'`). One cellar = one namespace; apps needing
  several open several cellars. `StorageScope` stamps the prefix on
  the way in and strips it on the way out — results speak the same
  scope-relative keys callers write with, so a listed key round-trips
  into `read()` unchanged. `wipeBucket` deliberately ignores the
  prefix (wiping is a bucket-level op; per-tenant cleanup is
  `deletePrefix('')`, which honors it).

**Lifecycle.** Per-bucket `Lifecycle(maxBytes, maxAge, wipeOnOpen,
runInterval, inCacheRoot, canEvict, onEvicted, enforceOnWrite, evictTo, order)` with `Lifecycle.cache(...)` and
`Lifecycle.scratch()` shortcuts. One background timer per cellar asks for a
pass on every bucket with a `maxAge` or `maxBytes`; `runLifecycle()` asks for
the same pass on demand, for every such bucket or for one; `shrinkTo(bytes)`
runs a one-off pass that evicts the oldest objects until the bucket holds at
most `bytes`, with no age rule. `inCacheRoot: true` (the `cache` default)
puts the bucket's folder under `StorageRoots.cache`, and false under
`StorageRoots.support`, on every native platform. What the system does with
its cache folder is the platform's: iOS and Android may delete it under
storage pressure. It changes nothing with `Cellar.atPath`,
`Cellar.withBackends` and on web. Cellar's own rules run everywhere
regardless; the system's deletion is never the load-bearing story.

*A pass* walks one bucket with `listPage`, 256 entries a page, and never
calls `list`. It adds each entry's `storedBytes` to a total, so `maxBytes`
counts what the bucket takes in the store, an encrypted object's stored size
included. An entry older than `maxAge` is evicted at once. Any other entry
may become a candidate: the pass keeps the 8,192 oldest it has seen, ordered
by `(lastModified, key)`, so objects written at one instant go by key. After
the walk, when the total is over `maxBytes`, the pass evicts candidates oldest
first until the total is at or under the target (`evictTo`, which is
`maxBytes` unless set; see below). When candidates run out with the total
still above the target, it walks again, and it ends when the total is at or
under the target or when a whole walk removed nothing. Memory is one page, the
candidates and the keys whose eviction failed, whatever the bucket holds. Held
by the "bounded memory and order" group of
`test/batteries/lifecycle_battery.dart`, which runs the pass with a page of
three and four candidates and counts the walks, and by its "the walk" group,
which proves no call to `list`.

*Objects that may not be evicted.* A walk that left no candidate out offered
every object that may be evicted, and each has been tried, so the pass ends
there: another walk could find nothing. When the objects `canEvict` keeps
alone exceed `maxBytes`, the bucket is over its limit and stays over it, so
with `enforceOnWrite` every new object is evicted as soon as it is written
(`onEvicted` reports each), at the cost of one walk for each write. The
answer is to keep less than the limit.

*Not chasing a writer.* A walk that held every candidate it needed, and ends
with the bucket above its target only because writes landed while it ran, does
not walk again once the bucket is within `maxBytes`: with writes arriving as
fast as evictions, a pass that walked until it reached the target would walk
three or four times to evict a few objects each time. A walk that left
candidates out for the count bound walks again until the target.

*The candidates a pass needs.* When the runner knows the bucket's estimated
size before a walk (the estimate below), the walk also keeps no candidate that
the older ones already cover: `need` is the estimate minus the target, at
least one byte, and an entry is dropped from the newest end while the entries
older than it sum to `need` or more. A pass that evicts three hundred objects
of four hundred therefore holds about three hundred candidates and finishes in
one walk, where a count bound alone would have walked again whenever it needed
more than it held. The first pass after open, and the first after a change the
backend could not measure, has no estimate and uses the count bound alone. A
walk that left a candidate out for the need, and whose candidates then failed
to delete, walks again: the failed keys are skipped from then on, so each such
walk moves the pass forward. No queue of candidates is kept between passes: it
would save a walk only when a pass leaves candidates unused, which is when the
bucket is small and a walk is cheap, while a large bucket uses them all. The
candidates are a binary max-heap by `(lastModified, key)` whose top is the
newest entry held: an offer costs a logarithm of the entries held, however the
listing orders the bucket (a sorted list took up to eight thousand moves per
offer when the listing returned newer objects first), and one sort when the
walk ends puts what is left in eviction order. The "candidate set" group of
the lifecycle battery holds it against a plain statement of the rule over 200
seeded offers, and bounds 200,000 offers newest first to a second.

*Two numbers per bucket.* `known` is the total when the runner can prove it
equals a walk. `estimate` is the total as far as the runner can tell: every
walk sets it, exact or not, every `changed` report moves it, and it is null
only before the first walk, after an `unknown` report, and after a walk during
which one arrived (what that walk counted may be gone). When `known` is not
null the two are equal. A walk that could not settle one deleted key leaves
the estimate off by at most that key's size. Enforcement reads the estimate: a
limit is not a promise to the byte, and waiting for an exact total would make
a busy bucket walk again and again. `LifecycleRunner.estimatedBytes` and
`Cellar.storedBytes` (which answers the known total without a call of the
store, and otherwise counts the bucket with one walk that evicts nothing) are
the two ways to read it; every bucket is registered with the runner, with or
without a `Lifecycle`.

*Enforcing on write.* `Lifecycle.enforceOnWrite` (it needs `maxBytes`) asks
for a pass on every `changed` report of the bucket whose `after` is larger than
its `before`, when the estimate is null or over `maxBytes`. The decision is
made inside the report callback with no await and no call of the store, so a
write that leaves the bucket within its limit costs nothing; the pass starts a
microtask later, outside the store's own commit, and is not awaited by the
write. Any number of triggers during a pass make the bucket's one extra pass,
and a pass that only writes asked for looks before it walks: when it starts
and the estimate is known and at or under `maxBytes`, it ends with no listing.
A pass a caller asked for (`runLifecycle`, the timer, `shrinkTo`,
`storedBytes`) always runs whole, and so does the one extra pass when a caller
is among those who want it. A
pass that fails goes to `onEvictionError` with a null key, once, and the next
growing write asks again. The target of such a pass is `evictTo`, or nine
tenths of `maxBytes` when unset: a bucket evicted exactly to its limit would
walk for every write after that, while the gap lets one walk buy room for a
tenth of the limit (with an `evictTo` equal to `maxBytes`, a walk for every
write over the limit, which the lifecycle battery counts). `Cellar.open`
throws `ArgumentError` for `enforceOnWrite` or `evictTo` without `maxBytes` and
for an `evictTo` outside 0 to `maxBytes`, and `CapabilityMissingError` for
`storedBytes`, naming the bucket in `needed`, when its backend reports no
stored bytes, before any pass or wipe runs.
Held by the "enforceOnWrite" and "the candidates a pass needs" groups of the
lifecycle battery, the "Cellar: enforceOnWrite over every stack" and
"Cellar.storedBytes" groups, `platform/native/file_system_enforce_on_write_battery.dart`,
and the `enforceOnWrite` runs of `batteries/stored_total_model_battery.dart`.

*What a write costs.* Measured on 2026-12-05 on one loaded Mac (load average
14.7 before and 9.2 after), over a real folder with objects of 1 KiB under keys
three segments deep: a bucket sitting at its limit, then 2,000 more objects
written one at a time, the time each `write` call took.

| Bucket at its limit | Lifecycle | Median | 95th percentile | Worst | Walks | Evicted |
|---|---|---|---|---|---|---|
| 2,000 objects | none | 1.03 ms | 2.30 ms | 60.51 ms | 0 | 0 |
| 2,000 objects | `enforceOnWrite`, default `evictTo` | 0.96 ms | 1.96 ms | 9.80 ms | 9 | 2,055 |
| 20,000 objects | none | 0.71 ms | 1.56 ms | 8.30 ms | 0 | 0 |
| 20,000 objects | `enforceOnWrite`, default `evictTo` | 0.83 ms | 1.92 ms | 7.04 ms | 1 | 3,715 |

The smaller bucket has room for 200 writes at a time, so 2,000 writes need
about ten passes, and made nine walks in all: a pass walks once, and the extra
pass that writes during a pass ask for lists nothing when the pass brought the
bucket under its limit. The larger bucket cost one walk: the first write
counted it, and the pass that followed evicted down to the target while the
writes went on, so it removed more than a tenth, and the rest of the 2,000
writes fit in the room.

*An eviction* looks at the object again first. An object that is gone is not
announced and no longer counts. An object whose `lastModified` is not the
one the walk saw was rewritten, and it is kept and still counted. Only an
object that is unchanged is deleted, then announced to `Cellar.changes` and
to `Lifecycle.onEvicted` with its reason (`maxAge`, `maxBytes` or
`shrinkTo`) and the key the caller wrote. A delete that fails is reported
through `onEvictionError` once for the pass, the key is skipped for the rest of
it, and its bytes stay counted, so newer objects are evicted in its place; a
pass in which every candidate fails ends after one walk. `canEvict` is asked
before an object becomes a candidate or is evicted for age; a kept object
still counts toward the limit, so a bucket whose objects all stay ends over
the limit without an error, and a `canEvict` that throws fails the pass. A
callback that throws is reported with the object's key and does not stop the
pass. Held by the "the walk", "bounded memory and order" and "Lifecycle
callbacks" groups of the lifecycle battery, which run over the in-memory
backend, the chunk layer and the encrypted layer.

*Keeping what is read.* `Lifecycle.order` is `EvictionOrder.oldestFirst`
(the default: the order above) or `EvictionOrder.unreadFirst`, which keeps what
the application reads without writing on a read. The runner of such a bucket
holds two bit sets in memory, `current` and `previous`, of `bits` bits each. A
read sets one bit of `current`, `hash(key) & (bits - 1)`; an object is marked
when its bit is set in either set; nothing is stored on a read, nothing is
allocated, and no mark is ever cleared for one key. `Cellar.read`,
`readStream`, `readRange` and `materialize` tell the runner the bucket and the
key, synchronously, before they call the scope, so a read that then fails has
marked all the same (a key that did not exist yet is then kept when it is
written, until the bit ages out). `head`, `exists`, `list` and `listPage` are
not reads, and neither are the reads cellar makes for a `copy` into another bucket and
`moveBucket`.

The hash is 32-bit FNV-1a over the key's UTF-16 code units
(`lib/src/core/key_hash.dart`), written in the package because the bits are
saved and loaded again: `String.hashCode` is not promised to give one number on
the VM, in a browser and across runs. The multiplication works on two 16-bit
halves, since a browser holds an integer as a double and loses the bits above
2^53 of a plain product of two 32-bit numbers.

*The size of the marks.* `bits` is the smallest power of two that is at least
eight times the object count of the bucket's last walk, within 1,024 and 2^20
(128 KiB a set). It changes only when a walk's count asks for a size at least
four times larger or smaller than the one in use, and then both sets start
empty: the keys are not known, so no mark can move to its new bit.

*The order.* A pass does not offer a marked object to the candidates: it
counts toward the total, and `canEvict` is not asked about it. Among the
unmarked the order is the oldest written first, so a pass is still one walk
bounded by need. `maxAge` ignores marks, and `shrinkTo` follows them.

*Turns.* The marks age in turns: `previous` is dropped, `current` becomes
`previous`, and a new empty `current` starts. A turn happens when the stored
bytes the bucket has evicted for size since the last turn, in any pass
(`shrinkTo` included), reach the bucket's own target, the one `_rulesOf`
computes: `evictTo`, else nine tenths of `maxBytes` with `enforceOnWrite`,
else `maxBytes`. That is one turnover of the bucket, so a `shrinkTo` to a small
size does not wipe the recency. A bucket with no `maxBytes` (only `shrinkTo`
ever evicts for size there) turns over at the stored bytes it held when the
pass began: the estimate before the walk, else that walk's total, never under
one. An object read at least once in two
turnovers stays. A turn also happens inside a pass, when its walk skipped a
marked object, evicted every candidate, and the bucket is still above the
target: the pass turns the marks and walks again. A pass makes at most two such
turns, and after the second it ignores marks until it ends, so a mark never
holds a bucket over its limit. The bound of each loop: a walk ends with the
backend's cursor; a pass makes at most two walks for a turn, and after the
second turn no walk skips an object, so the walks that follow are the ones
that the rule of the pass above already bounds (each removes an object or
moves past a failed delete). Marks that every object holds therefore end a
pass within three walks.

*What is approximate, and in which direction.* A bit is chosen by a hash, so
an object nobody read can share a bit with a read one and stay too until the
bit ages out: the order keeps too much, never too little, and an object that
was read is never evicted early. It is not a least-recently-used order. It
says nothing about which of two read objects was read last, only that each was
read in the last two turnovers. It resembles the generations of recency that
multi-generation page reclaim keeps, and claims no more than that.

*The record.* A bucket with `unreadFirst` or `enforceOnWrite`, and no
`wipeOnOpen`, keeps one small object through its scope's backend at the key
`.cellar-state` under the scope's key prefix. A key segment must start with a
letter or a digit, so no caller can name it, and it collides with nothing. The
scope hides it everywhere: `list`, `listPage`, `storedBytes(prefix:)` and `listKeys` leave
it out, its changes are dropped from the scope's stored-bytes view (so the
runner's walk, its total and its eviction never see it, and its own save
raises no report), and `deletePrefix('')` removes it like everything else, so
the bucket then starts without one. `StorageScope.readState` and `writeState`
are the only ways to it, and the write is unencrypted: it holds no object's
bytes and no key. Its content is JSON, `{"v":1,"bits":N,"current":"<base64>",
"previous":"<base64>","turnBytes":N,"estimate":N or null,"objects":N or
null}`; a record that does not parse, holds another `v`, or gives sets that
are not `bits` bits is ignored and replaced by the next save.

`Cellar.open` loads it for each bucket that keeps one: the marks and
`turnBytes` as they were, and `estimate` and `objects` as the runner's
estimate only, never as the known total, since nothing proves they equal a
walk. After a restart `enforceOnWrite` therefore needs no counting walk,
`Cellar.storedBytes` still counts once, and every walk corrects the estimate.
A load that fails is reported through `onEvictionError` and is not an error of
`open`. The runner saves as the bucket's own exclusive job, like a pass: at
`Cellar.dispose` before any backend is disposed, when something changed, and
while the cellar is open `stateInterval` (five minutes) after the first change
since the last save, by a one-shot timer armed only when there is something to
save, in steps of `timerStep`. A failed save goes to `onEvictionError` with a
null key and is tried again after the next change. A process that dies
without closing leaves the last saved record: marks a few minutes old and an
estimate that misses what was written since. That is what a hint is.

Held by `batteries/key_hash_battery.dart` (fixed vectors, and 10,000 random
keys against a `BigInt` implementation, on the VM and in Chrome), the
"unreadFirst" groups of `batteries/eviction_order_battery.dart` (the order, the
turns, the other rules, what a read is, the size of the marks),
`batteries/eviction_order_model_battery.dart` (100 seeded random traces against
a plain statement of the rule with exact marks, over the in-memory backend and
a chunked stack), `batteries/state_scope_battery.dart` (the hidden record, over
every stack), `batteries/state_record_battery.dart` (round trip, restart with
`enforceOnWrite`, stale and damaged records, the save timer, close), and
`platform/native/file_system_state_battery.dart` for a real folder.

*One pass at a time.* A bucket runs one pass at a time. A pass asked for
while one runs marks that one more is wanted, however many ask, and each of
those callers completes when that extra pass has ended. `Cellar.dispose` stops
the timer, then waits for every running pass to stop before any backend is
disposed; a pass looks at the closing flag before each page and each eviction,
so no call reaches a backend once `dispose` has returned. A pass that fails as
a whole is reported through `onEvictionError` with a null key on the timer and
retried at the next tick, and is thrown to the caller of `runLifecycle` or
`shrinkTo`. Held by the "one at a time, and close" and "one more pass, never
two" groups of the lifecycle battery.

*Not promised.* Two processes on one store each run their own passes, and
cellar does not coordinate them. Without `enforceOnWrite` a limit is met at
the end of a pass, not at every write: the bucket may exceed it until the next
pass. With it, a bucket can exceed its limit by what is written while a pass
runs, by one deleted key's size when a walk could not settle it, by an object
larger than the limit (it goes only when it is the oldest of what may be
evicted: written last, it takes every older object with it and then goes
itself, and a bucket it pins with `canEvict` stays over its limit), and by
objects `canEvict` keeps; a backend that reports no stored bytes cannot
enforce on write. A walk follows
what `listPage` promises: an object written or deleted while it runs may be
seen or missed, and a pass that never stops finding new objects has no bound
but the writer's. The wait of `dispose` is as long as the backend call a pass
has in flight.

*What no test holds.* A failed `open` disposes the backends the cellar built
(never those of `Cellar.withBackends`), but no test sees it: a disposed
backend of the cellar's own cannot be reached from outside, so the failed-open
tests cover the `withBackends` and `atPath` origins by what they leave behind
(no timer, `open` works again), and none covers `Cellar(name:, roots:)`.

**Materialize.** `materialize(key)` returns the platform's notion of a
usable handle, a sealed `MaterializedObject` of two types: a `MaterializedFile`
on native (`path`; a hard link of the stored file when unencrypted and shared,
so nothing is copied), a `MaterializedUri` on web (`uri`, a Blob URL of a file
of the origin private file system) — with `decrypt`/`exclusive`
axes, `isSnapshot` saying whether it is a copy that stays until dispose, and
`dispose()` as the caller's end of the deal. Deleting or overwriting a key never invalidates a live handle. The full
per-backend behavior matrix lives on `ObjectMaterializer.materialize`'s doc
comment. A stack whose `capabilities.materializer` is null (the in-memory
backend, a bare chunk layer) hands out no handle: `StorageScope.materialize`
and `Cellar.materialize` throw `CapabilityMissingError` for `materializer`.

On the filesystem a handle lives at `.cellar/handles/<instance>/<n>/<name>`:
one instance folder per backend object, one folder per handle, the key's last
segment as the name. A shared handle is a hard link; `exclusive: true` is a
copy there. Neither takes a lock: a link names the old file or the new one,
each whole. While a backend object holds any handle it touches the file
`lease` in its instance folder every ten minutes, and the sweep of another
object removes an instance folder, with its links, once its lease is a day
old, by the clock and the age of a write temp. Where links are refused on
Linux and Android (Android refuses them to apps), the handle is the path of
a descriptor the backend keeps open, `/proc/<pid>/fd/<n>`: a snapshot, with
no folder, lease or sweep, and the kernel closes the descriptor when the
process dies. Where the filesystem makes no links on any other system, the
handle is the stored file itself, `isSnapshot` is false, and `onNotice` says
so once. The limits: a process suspended for more than a day while another
instance opens the store loses the names of its handles (a file it already
has open or mapped is not affected); a descriptor path means nothing to a
process of another user and carries no extension. The descriptor case is
proven on Linux and by the reading of Android's policy, and not yet run on
a device. Held by
`test/platform/native/file_system_handle_battery.dart`.

On the web a handle is a file of the origin private file system at
`cellar-handles/d-<db>/<instance>/<n>`: one folder per backend object, `<n>`
counting from 0. `materialize` reads the object's chunks one at a time into the
file, then hands out a Blob URL of it, cut to the object's content type when it
has one. A browser reads such a file back at any size, which a Blob built in
memory does not: in headless Chrome a Blob of 512 MB or more failed to read,
and a file did not at 3 GB. The file is the handle's own, and only its
`dispose()` removes it, so a write or a delete of the key leaves it as it was.
While a backend object has a handle it holds the Web Lock
`cellar h <db> <instance>`. `sweepTombstones`, which a `Cellar` starts for each
web bucket, asks for the lock of every other instance folder under
`cellar-handles/d-<db>/` with `ifAvailable`: when it is granted the instance is
gone, and the sweep removes the folder while it holds the lock; when it is not,
the instance is alive and stays. No clock or age decides it. The copy uses the
origin's storage while the handle is held. A page with no
`navigator.storage.getDirectory`, no `createWritable` on a file handle, no Web
Locks, or one that refuses them (a `SecurityError`, `NotSupportedError` or
`TypeError` on first use) falls back to a `Blob` built from one `Blob` per
chunk, decided once per backend object and told once to `onNotice`; such a
Blob may not be readable above a few hundred megabytes. `createWritable` needs
Chrome 86, Firefox 111 or Safari 26, which is why the fallback exists. Only
Chrome is measured. Held by `test/platform/web/indexed_db_blob_battery.dart`.

The plaintext of an encrypted object never goes into its bucket. `Cellar`
gives each encrypted bucket on native a store of its own for it,
`.cellar-plaintext/<bucket>/` under the cache root of
`Cellar(name:, roots:)` (`<cache>/<name>/`) or under the path of
`Cellar.atPath`: a `FileSystemBackend` that asks the system to leave it out of
a backup, and that the bucket's `list`, stored total and `bucketNames` never
show. A shared handle of an encrypted object is a handle of an entry there,
and the entry lives while a handle of this instance holds it: the last
`dispose()` removes it, and every open wipes the store, so a crash leaves nothing
for longer than the next open. An exclusive handle is a one-shot entry in the
same store, removed at its `dispose()`. Where an engine builds the encryption
layer itself (`Cellar.withBackends`), the caller gives it a `decryptCache` of
their own; without one, the layer writes the copy into the bucket's own
backend, under a hidden key that the first `materialize` of a later layer
sweeps. The cost is one sentence: an encrypted object is decrypted again at
the first `materialize` after its last handle was disposed, which is the price
of leaving no plaintext at rest. On the web the plaintext still passes through
the bucket's own database, but only for the length of the call: the handle is
a snapshot, so the one-shot entry is deleted before `materialize` answers, on
every platform where the store's handle is a snapshot. Held by the
decrypt-cache group of `test/platform/native/materialize_behavior_battery.dart`
and the encryption groups of
`test/platform/native/cellar_at_path_battery.dart`.

**Changes.** `changes` is a broadcast stream the facade adds to after
each mutating call returns — `KeyChanged` for one key, `PrefixChanged`
for a prefix delete, wipe or bucket move — carrying the unprefixed key
and the resolved bucket, so a reader matching with `touches(key,
bucket:)` re-reads for itself. A lifecycle pass announces each key it
evicted, on the timer's tick as well as `runLifecycle()`, so a pass
that deletes nothing wakes nobody; the volume operations announce nothing,
since a volume is no object and the facade never writes what an engine keeps
there. A `deletePrefix` that carried volumes announces its prefix as before.

Intentionally NOT in the facade: per-key TTL (design key names so
eviction can target by prefix), user-visible file storage (device_io's
job), queries beyond prefix listing, cross-cellar sync.

---

## CI/CD architecture

Every CI job runs one `make` target, so the same command runs locally
and in a workflow. The shared mechanics live in `whuppi/ci`; this section
holds only what is cellar's own. The shared doc is
`docs/ARCHITECTURE.md` in the [whuppi/ci](https://github.com/whuppi/ci)
repository, and the version a workflow uses is the tag in its `uses:` line.

### Vocabulary

| Word | Means here |
|---|---|
| `check` | The full gate before a pull request: the `check` target in the `Makefile` lists its parts. |
| `analyze`, `analyze-floor`, `lint-shell`, `platforms` | The static gates: resolve, format and analyze; analyze `lib/` against the oldest allowed dependencies; shell lint; pana platform attribution. |
| `test-guards` | The mechanical rules over the test suite and the changelogs (see **Test architecture**). |
| `test`, `test-unit`, `test-web` | Run the batteries: on the VM, in a real browser, or both. The browser is Chrome unless `BROWSER` names another (see **Browsers**). |
| `support`, `support-write` | Check `tool/support.yaml` against the lists written from it (the quick list of `ci.yml`, the rows of `full-test.yml`, the `check:` line, `docs/SUPPORT.md`); write them again. |
| `test-example` | Run the example battery, which pins the output of `example/main.dart`. |
| `verify-example` | Compile `example/main.dart` to a release executable and run it. |
| `hooks`, `format`, `clean` | Local helpers; no workflow calls them. |
| runner | In a workflow, the GitHub machine a job runs on. In the tests, a file under `test/runners/`. |
| platform | In a gate or a workflow, an operating system or a pub.dev platform tag. In `lib/src/`, the word is not used: the code says world. |

### Workflows

| Workflow | Trigger | Kind |
|---|---|---|
| `ci.yml` | Pull request to `dev` or `prod`; manual dispatch with a runner choice | Local: one job per gate target through the `make-target` action, and a `CI Gate` job that evaluates them |
| `full-test.yml` | The `ready-to-test` label on a pull request; Mondays at 03:00 UTC on `dev`; manual dispatch with a portability toggle and a filter | Local: a matrix of `test-unit`, `test-web` (one group of rows per browser), `test-example` and `verify-example` across Linux, macOS and Windows |
| `debug-ssh.yml` | Manual dispatch | Local: opens an SSH session to a runner through a `whuppi/ci` action |
| `upgrade-check.yml` | Daily at 08:00 UTC; manual dispatch | The `shared` job is a thin caller of the `whuppi/ci` reusable workflow; the `pins` job is local (see `docs/UPDATING.md`, **Flutter version pinning**) |
| `release.yml` | A push to `dev` or `prod` that touches `CHANGELOG.pre.md` or `CHANGELOG.md`; manual dispatch | Thin caller of the `whuppi/ci` release workflow |
| `pr-checks.yml` | Pull request to `dev` or `prod` opened, edited, pushed or reopened | Thin caller |
| `triage.yml` | An issue opened; a pull request opened or pushed (`pull_request_target`) | Thin caller |
| `retry.yml` | A `CI` or `Full Test` run completes (`workflow_run`) | Thin caller |
| `unattended-failures.yml` | Daily at 09:00 UTC; manual dispatch | Thin caller: one issue labelled `ci-unattended-failure` while the newest scheduled `Full Test` run is red |
| `auto-close.yml` | Daily at 09:00 UTC; an issue labeled or commented | Thin caller |
| `labels.yml` | A push to `dev` that touches `.github/labels.json`; manual dispatch | Thin caller |

A thin caller holds triggers, permissions and inputs; the jobs are in
`whuppi/ci`. The privileged triggers (`pull_request_target`,
`workflow_run`) are allowed by `.github/zizmor.yml` only while the shared
workflow keeps its guards.

The shared doc covers the rest, under these headings: "make-target — the
orchestration contract" (how a job provisions a runner and runs a make
target), "The repo guard" (why privileged workflows check the owner),
"What stays consumer-side" (what a package owns) and "The release surface"
(the changelog-driven release engine).

---

### Browsers

Nothing in the web code is written for one engine: it rests on the web
standards, and the same runner file proves it in each browser.

- **One target, the browser a variable.** `make test-web` runs
  `test/runners/web_runner_test.dart` in the browser `BROWSER` names, Chrome
  by default, which is what a local `make check` runs. `full-test.yml` runs
  it in Chrome and Firefox on Linux, macOS and Windows, and in Safari on
  macOS, the one system that has it. The rows are the record of what is run
  and at which version; no version is repeated in a doc.
- **A browser test never skips by engine.** A difference between engines is
  written as an expectation, so every browser row runs the same tests. A
  test that skips itself says why, by what the stack under test can do.
- **A browser row that ran nothing is red.** `dart test` exits 0 when every
  test was skipped. `tool/web_report_check.dart` reads the run's report and
  fails the target unless every suite ran in the browser the row names and
  at least one test ran and passed; it prints each skip reason with its
  count.
- **What a CI machine needs is the row's, never the Makefile's.** Firefox
  asks the user before it grants persistence and waits for the answer, so
  the row's `firefox: true` answers that prompt; Safari is driven through
  `safaridriver`, which the row's `safari: true` switches on, and which the
  `test` package uses from 1.33.0 on.
- **Supported is wider than run.** The rows run the newest version of each
  desktop browser. Older versions, and the browsers on phones, are supported
  and not run; the comment beside the web rows in `full-test.yml` says which
  and why, so the gap is written where the rows are.

## Test architecture

Feature tests are written once as platform-blind **batteries**
(`test/batteries/`, no `_test` suffix, never run directly) and executed
by thin **runners** on every world — the batteries×runners shape exists
precisely for cellar's situation: ONE interface contract running under
many configurations.

The invariants every test keeps:

1. **One assertion, every world.** The same assertion runs on the VM and
   in every browser of the matrix; a result that differs by platform or by
   browser is a red build, not an unknown.
2. **What may differ is quarantined.** It lives in `test/platform/`,
   where it can be listed by filename.
3. **One charter per battery.** A battery owns one subject (the
   conformance contract, the core vocabulary, the scope, one decorator,
   the facade, the change stream, the decorator stacks) and a claim lives
   in one battery.
4. **A new backend starts with one call.** Its first test is one
   `runStorageBackendConformance` invocation in each runner, which runs the
   checks of `lib/src/testing/` (see **The testing library**), and one
   `runCapabilityLaw` invocation beside it, which pins what the stack offers
   (see **Capabilities**).
5. **A persisted string is pinned.** A rename that reaches a stored name
   fails `test/platform/native/frozen_strings_battery.dart`, which compares
   the public constants, the keys and filenames a real write produces,
   and the source text of the browser-only literals.
6. **A test must be able to fail.** Every assertion answers: if the
   feature silently did nothing, does this go red? If not, it is not a
   test.

```
test/
  batteries/    the specs: conformance and conditions (adapters that run
                the checks of lib/src/testing/ over any backend, one test
                per check), the testing library's own agreement with
                package:test, core vocabulary, scope, chunked, encrypted,
                cellar facade, decorator stacks
  harness/      in-memory backend, faulty and atomic backends, a capability
                wrapper, fake encryptor,
                temp dirs, and the volatile filesystem: an in-memory
                FileSystemOs that keeps durable and pending state apart
                and builds every disk state a crash may leave
  example/      the example battery: pins every line example/main.dart
                prints
  guards/       tests of the suite itself: the bound every test carries
  platform/
    native/     batteries only a real disk can host: FileSystemBackend
                (+ its conformance run), the OS seam, atPath, the
                materialize matrix, the frozen-strings pin
    web/        suites only a browser can host: Blob-URL materialization,
                volumes over real IndexedDB databases
  stress/       batteries tagged `stress`: two processes or isolates on one
                real folder for thousands of commits
  runners/
    native_runner_test.dart         every platform-blind battery on the VM
    native_file_system_runner_test.dart
                                    every battery of platform/native/
    native_model_<mode>_runner_test.dart
                                    the stored-total model over a real
                                    folder, one runner per mode
    native_stress_runner_test.dart  the stress batteries
    web_runner_test.dart            the IDENTICAL batteries in a real browser,
                                    plus IndexedDB conformance, Blob, and
                                    volume suites
    example_runner_test.dart        the example battery, on the VM
```

`make test-guards` enforces the shape mechanically, one guard per
bullet (the `test-guards` target in the `Makefile` holds each one):

- `tool/check_changelog_shape.sh`: the shape of every changelog entry.
- `tool/check_migration.sh`: the newest entry with a **Breaking:** bullet
  has its section in `docs/MIGRATION.md`, from version 2.0.0 on.
- Browser imports (`package:web/`, `dart:js_interop`) appear only in
  the web runner and `test/platform/web/`.
- No `dart:ffi` in `test/`: tests drive the OS seam, not syscalls.
- `dart:io` in `lib/src/backends/file_system/` only under `os/`; the
  backend imports `FileSystemException` alone, to catch what the port
  throws.
- No empty directory in `lib/` or `test/`.
- No 64-bit ByteData accessor in `lib/` or `test/` (dart2js has none).
- No two test files share a name.
- `dart:io` appears only under `test/platform/native/` and
  `test/stress/`, in the runners and `test/guards/`, or in a file marked
  `vm-only:`.
- No `*_test.dart` outside `test/runners/` and `test/guards/`.
- Every battery is imported by both runners; a `test/platform/web/`
  battery by the web runner alone, a `test/platform/native/` battery by
  the native file system runner alone, a `test/stress/` battery by the
  native stress runner alone, a `test/example/` battery by the example
  runner alone.

The failures an editor meets: a new battery missing from a runner →
`test-guards` fails. A `dart:io` import outside `test/platform/native/`
without `vm-only:` → fails. A 64-bit ByteData accessor → fails. A
`*_test.dart` file outside the runner and guards folders → fails. A
breaking changelog entry without its migration section → fails.

This repo's `example/main.dart` is a runnable pure-Dart tour of every
capability — and the integration surface: `make test-example` pins each
line it prints, and `make verify-example` proves a compiled release
executable runs against the package; CI runs both on Linux, macOS, and
Windows runners. The Flutter showcase — the example app, its host-VM journeys
and the per-platform integration smokes through the real path_provider —
lives in the [cellar_flutter repo](https://github.com/whuppi/cellar_flutter),
which depends on the published `cellar` release, never on a checkout of
this repo. Real-OS legs for THIS repo (Windows tombstones, real Chrome
IndexedDB) run in its full-test CI matrix.

---

## The testing library

`package:cellar/testing.dart` ships the checks a backend of the
application's own must pass: `StorageBackendConformance`,
`ConditionsConformance` and `SameKeyConformance`, each a list of
`ContractCheck` (a name, an optional bound, a `run()`) and a `run()` that
reports. A suite asserts nothing; the caller decides what to require, by the
report or by one test per check.

`SameKeyConformance` holds the checks that need only the backend: the writes of
one key while another write is filling, the reads while the key is overwritten,
deleted or removed by a prefix. The probes that hold a call open inside a stack
(`holdNextWriteStreamEnd`, `holdNextRangeRead`, `holdNextDeletePrefix`) stay in
`test/batteries/same_key_battery.dart`: they assert how cellar's own layers are
built, not what a backend must do, so no hook enters the public API.

- **The collector** (`lib/src/testing/suite.dart`). A suite function takes a
  `Suite` and declares groups, set-ups, tear-downs and checks on it, in the
  vocabulary a test file uses, so a check's body is a test's body. Each
  `run()` of a check runs the set-ups from the outside in, the body, the
  cleanups the body added, last first, and the tear-downs from the inside
  out, whatever the body did; the body's failure wins over a tear-down's. A
  group whose set-up never started is not torn down. A check that is about
  something the backend does not offer ends with `notApplicable`.
- **The kit** (`lib/src/testing/expect.dart`). `expect`, `expectLater`,
  `fail` and the matchers the checks use, each with the meaning of the
  matcher of the same name in `package:matcher`; a mismatch throws
  `ConformanceFailure`. `test/batteries/testing_library_battery.dart` holds
  the kit to `package:test` with a table of pairs.
- **The asynchronous rule.** In `package:test`, `expect(future, throwsA(...))`
  does not wait, and the test is kept alive until the matcher settles. A
  check has no framework to keep it alive, so `Suite.expect` registers each
  asynchronous matcher's future with the running check, and the check awaits
  every one after its body returns. The conformance bodies call
  `Suite.expect` as their `expect`.
- **No framework is a dependency.** A package that imports `package:test`
  from `lib/` makes every consumer carry it, and a test framework does not
  load in a production build. `make test-guards` refuses `package:test`,
  `package:matcher` and `package:test_api` under `lib/`, and `dart:io`,
  `dart:js_interop` and `package:web` in the testing library, which is the
  same on every platform.

---

## The one-line summary

> **One `StorageBackend` contract, pinned identically on the VM and in real Chrome by one conformance battery, is implemented by two backends and wrapped by two decorators under one `Cellar` facade that adds buckets, a key prefix and a lifecycle, with capabilities, volumes the first, as a value beside the contract.**
