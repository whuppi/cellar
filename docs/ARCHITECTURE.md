# cellar — Architecture

> **Type:** architecture · **Scope:** cellar · **Status:** SHIPPED

How the package is wired. Three libraries, three backends, three
decorator folders, one facade; one conformance contract pinning them all,
on the VM and in real Chrome. For capability status see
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

## What cellar is not

Cellar keeps named bytes. It owns how its bytes and records lie on a disk or in a browser store, the small record beside a body, its own leftovers, and moving its own records forward when they change. The application owns everything inside: what an object means, its key scheme, the meaning of its metadata and content type, and which version of its own data a body holds. A cellar upgrade gives back every key, every byte, every content type and every metadata entry exactly as written.

In any version cellar never:

- parses a body;
- changes a key, a body, a content type or a metadata entry on its own;
- knows the application's data version, or offers hooks to migrate it;
- answers a question about objects beyond "what is under this prefix";
- keeps an index, a schema, or a change across several keys that either all happen or none, beyond a copy or a move of one object.

The line is held by every committed store under `test/fixtures/compat/`: after any upgrade, drain and crash, the set of keys is the same, each body has the same bytes, each content type and each metadata map is equal (`test/harness/fixture_law.dart`).

---

## The contract

Eleven guarantees. Every decision in this document serves one of them.
Each names the test, or says that none exists.

1. **One interface, every backend.** `StorageBackend`
   (`lib/src/contract/storage_backend.dart`) is the whole surface a store
   implements: buffered, stream and range reads and writes, metadata,
   listing (`listPage` and `walk`), copy, delete, `capabilities` and
   `dispose`. Every method is implementable by every backend — filesystem,
   IndexedDB, the three decorators, and anything you implement. A thing that can't honor that
   is a capability, a value beside the contract: `StorageBackend.capabilities`
   (`BackendCapabilities`, see [Capabilities](#capabilities)) holds the
   object to call for each one, or null when the backend cannot. Volumes
   and handles (`materialize`) are the shipped examples. Absence is declared,
   never thrown from inside an operation, and the layer the application
   talks to turns a call that needs a missing capability into one error,
   `CapabilityMissingError`. Nobody asks what type a backend
   is. Held by `StorageBackendConformance` in
   `lib/src/testing/storage_backend/storage_backend_conformance.dart`, which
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
   an operation that would create a key refuses a segment that names one of
   cellar's own filesystem files (`InvalidKeyError`), and a write refuses a key
   that would be both an object and a folder of objects (`KeyConflictError`).
   Held by
   `test/batteries/core_battery.dart`, by
   `test/batteries/key_namespace_battery.dart` (the first rule and the
   conflict through the facade, over every stack, the filesystem and the
   browser), and by the "a key is never both an object and a folder of
   objects" group of `key_shape_law.dart`, which every backend runs.
3. **Prefixes are raw string prefixes, S3-style.** `list('photos')` matches
   `photos/a` AND `photos_old/b`; end with `/` to scope to a pseudo-directory.
   Same rule on every backend. Held by the "raw string-prefix contract" group of
   `prefix_law.dart`. Keys that differ only in letter case (`aA`, `aa`) are two
   objects on every backend, held by the "keys that differ only in letter case"
   group of `letter_case_law.dart`; the "names a file system treats specially"
   group of `special_names_law.dart` holds that a device name, the marker of
   another object's metadata and a 300-character segment are ordinary keys.
4. **Stream-first, constant memory.** `writeStream`/`readStream` are the primary
   paths; buffered `write`/`read` are small-file sugar. `readRange` touches only
   the overlapping chunks (encrypted and chunked included). Nothing reads a
   whole object to do part of a job, and nothing has to hold a whole bucket: the
   contract lists with `listPage`, a page at a time, and with `walk`, one pass
   over everything. With `withInfo` each entry carries what `head` answers for
   its object, produced in the same pass as the entry, so `Cellar.list`, which
   is `walk` with information, calls `head` for no object. `listPage` is the way
   to enumerate a large bucket. A page holds at most `limit` entries and a
   cursor for the rest. It promises that an object that exists for the whole
   walk is returned exactly once, however small the limit. Its order is the
   store's own, fixed for each stack and not promised to be key order, no
   minimum page size (a page may hold fewer entries than `limit`, or none, while
   its cursor is not null), and no sizes beyond the stored bytes: an entry's
   size is what the object occupies in the store, an encrypted object's as
   stored, because the plaintext size is in metadata and reading metadata is
   what makes `list` slow. An object written, replaced or deleted while a walk
   runs may be seen or missed, and an entry for one that is replaced may carry
   either version's facts, or none of its metadata. A cursor is opaque and means
   something only to the backend that made it, for the same prefix; any other is
   an `ArgumentError`, as is a limit below 1. Held by the `readRange` group of
   `read_range_law.dart` and the `listPage` group of `list_page_law.dart`, run
   on every backend and stack of both runners.
5. **Typed errors end to end.** The `StorageError` family, an `abstract final` class,
   (`lib/src/contract/errors.dart`) is the only failure vocabulary. Not-found is
   decided by existence, not by exception subtype, so dart:io-compatible
   backends behave identically. Nothing is silently swallowed. A write refused
   for lack of space is a `StorageFullError` (a `WriteError`); on web, any
   failed write is a `WriteError`, never a bare `StateError`. A store that
   cannot be read is a `ReadError`, and a missing key is still a
   `ObjectNotFoundError`, decided by existence. No `FileSystemException` and no
   `StateError` that reports a storage failure reaches a caller of either
   backend: on the filesystem `FailureMapping` (`store/failure_mapping.dart`) is
   the only place a `FileSystemException` becomes a `StorageError`, and every
   public method runs its body in it, most of them through
   `StoreOpening.writing` and `StoreOpening.reading`; the error number for
   "the disk is full" is the operating system's own, answered by
   `FileSystemOs.isStoreFull`. What stays a plain throw is a caller's mistake:
   the dispose guard's `StateError`, an `ArgumentError`, and the error of a
   stream the caller supplied. An error names the key the CALLER used, never a
   record of a decorator's own: a `StorageError` from the store below that names
   a record the layer keeps (a part-store record, a volume registry row or an
   encryption layer temp) is rethrown by that layer as the same type with the
   caller's key. In a type that has a `cause`, an error with no cause of its own
   gets the original failure as its cause (`rekeyed` in
   `lib/src/rules/error_rekeying.dart`). The tenant prefix
   of a `StorageScope` (and of a `Cellar` with a `keyPrefix`) is how it stores
   keys, never something a caller sees: every call of the scope that reaches the
   backend runs in one wrapper (`_forCaller`, and `_forCallerStream` for a
   stream) or, for a walk, in the walk's own error handler, which rethrows any
   `StorageError` whose key lies under the prefix as
   the same error, with its type, cause and stack, naming the key the caller
   wrote (`rekeyed`; a `KeyConflictError` maps both its keys). A call across two
   scopes (`copyToScope`, `copyVolumeToScope`) names a source key by the source
   scope and a destination key by the destination scope. An error whose key is
   not under the prefix passes through as it is, and a scope with no prefix adds
   nothing to the call. The errors the scope raises itself name the caller's key
   already. Held by the "StorageScope errors name the caller's key" group of
   `scope_battery.dart`; `EncryptedBackend` passes keys through and rekeys only
   the plaintext copy of `materialize`, and `PartStoreBackend` rekeys every
   error of the store below to its key or prefix. A materialized copy that fails
   on the filesystem is a write of the key: a full disk is a `StorageFullError`.
   Held by `core_battery.dart`, the "missing key" group of
   `missing_key_law.dart`
      and the "copy" group of `copy_law.dart`,
   `test/platform/native/file_system_errors_battery.dart` (every mutation of
   every write path fails once, and every read path), the "an error names
   the key the caller used" groups of `part_store_battery.dart` and
   `encrypted_battery.dart`, and the "a full store is typed", "a failure
   outside a write transaction is typed" and "a callback that throws
   settles its call" groups of
   `test/platform/web/indexed_db_commit_battery.dart`.
6. **Writes are atomic.** Every filesystem body write (`write`, `writeStream`,
   `copy`) fills a temp of its own beside the key and renames it over the key,
   so a process killed at any point leaves the old body or the new one,
   whole, and never truncates a body in place; on Windows the rename replaces in
   one step. A returned filesystem write is stored to the bucket's durability
   level: the temp's data is flushed before the rename, and the key's folder and
   every folder above it up to the bucket are flushed after it, whoever created
   them (**The folder chain**). A returned delete flushes its folder, so it does
   not come back. A leftover temp is removed by the sweep once its owner is
   gone: the owner's file under `.cellar/owners` is not locked by a live
   instance. Where the system has no file locks, a temp is removed at the next
   opening. A failed stream leaves the previous object fully intact on every
   backend.
    A returned IndexedDB write is stored: each record write, delete,
    copy and metadata change runs in one transaction and returns when
    that transaction has completed, not when one of its requests has
    succeeded (**The IndexedDB write transaction**). Held by
    `test/platform/web/indexed_db_commit_battery.dart`.
    A metadata change keeps the object's `lastModified` on every backend,
    held by the "does not move lastModified" case of
       `metadata_law.dart`.
   Process kills are tested at every mutation, and power cuts over every
   disk state the fake disk allows after each mutation (limits in
   **Durability mechanics**). A flush that fails fails the write and is
   never retried. Metadata lives in sidecars so `head` and the listing never
   parse bodies: `head` and `Cellar.list` read only sidecars.
   **Metadata never lies about its body.** `head` and `Cellar.list` return the
   content type and metadata that were written with the bytes that are
   there now, or, when a crash interrupted a replace, those written with
   the bytes before it. Never a mix of the two, never torn, never those of
   a body that is gone. Held by
   `test/platform/native/file_system_sidecar_battery.dart`, which runs every
   write path over every prior state of the key at every crash point.
   Every string cellar persists (directory, database and store names,
   metadata keys, sidecar filenames) is frozen, so a rename cannot orphan
   stored data. Held by the "failed writeStream" group of
       `write_atomicity_law.dart`,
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
   `StateError` (`DisposeGuard`, `lib/src/contract/dispose_guard.dart`). Held
   by the "dispose" group of `dispose_law.dart` and
   `cellar_battery.dart`. What a caller must do after `dispose` is in
   [the guide](MIGRATION.md#behaviour-that-changes-without-a-compile-error).
8. **The format is cellar's, the cipher is the application's.** The package
   ships no cipher: an application gives a `SealCipher` and a source of
   `WrappingKeys`, and the `EncryptedBackend` decorator seals objects with
   them. What a sealed object is, byte by byte, and what a read refuses is in
   [The seal format](#the-seal-format) and nowhere else. The record says that
   an object is sealed; the body has no mark of its own. A sealed write is one
   commit of the inner backend, and `head` and `list` compute the plaintext
   size from the stored length and the chunk size in the record, with no byte
   read and no key. The cipher is tested when the layer opens, and one that
   fails throws `StateError` before any object is read or written. An object
   of the encryptor format is read through the application's own
   `ObjectEncryptor` and `EncryptionKeyResolver`, given as
   `CellarEncryption.encryptorFormat`; the layer never writes a body in that format.
   A write, a copy (also onto its own key) and a move of such an object seal
   it; a metadata change writes its record alone and leaves it in its format. Held by
   `test/batteries/seal_format_battery.dart`,
   `test/batteries/sealed_objects_battery.dart` and
   `test/batteries/sealed_layer_battery.dart`.
9. **Operations on one key at the same time are safe on one machine for the
   filesystem, across every window and worker of the origin for IndexedDB in a
   secure context, and inside one process for everything else.** On the
   filesystem every instance on the machine that uses the bucket's folder, a
   second isolate or a second process included, is coordinated by lock files
   (**The commit lock**), and every commit writes a sidecar with a rev of its
   own (**Etags and conditions**). A conditional change (`ifAbsent`, `ifMatch`)
   is checked inside that commit, under the same locks (**Etags and
   conditions**). On the web, every change of one object (a write, a delete, a
   metadata change, a move, the cleanup readers owe) is held to the record it
   was decided from, so two instances on one database, in two tabs, never lose
   each other's change: a conditional change is exact, and an unconditional one
   reads again and lands whole. Over IndexedDB in a secure context, every
   operation is atomic against every other window and worker of the origin on
   the same store (**Two tabs on one store**): a read finishes on the object it
   started on, or with `ObjectNotFoundError` when a prefix delete removed it; a
   streamed write that a prefix delete crossed commits after it; the last commit
   wins whole; old generations kept for another tab's reader are removed by a
   later sweep, once that reader has let go. A page with no
   Web Locks coordinates only inside one instance, and says so once. Inside one
   backend instance: each mutation of a key lands whole, and the last one to
   commit wins, with its own bytes, content type and metadata together; a read
   that has started sees one object from start to end, the one it started on,
   even when the key is overwritten or deleted meanwhile; a long fill never
   holds a key, since a stream being written takes no lock while it fills and
   only the commit is serialised (the exception is
   a `move`, which holds both keys from the read of its source
   to the end of its commit on the part-store engine (`part_changes.dart`), and from the re-read of its source to the end of its commit on IndexedDB (`object_transfers.dart`)); and `deletePrefix` while a write
   under it is filling leaves the key with no object or a whole one, never an
   unreadable object: the write commits after the delete, or, on the filesystem,
   can fail with `WriteError`. On the filesystem and over a part store a
   `deletePrefix` holds every key under its prefix (`KeyQueue.runPrefix`), so a
   commit of one lands before the delete starts or after it ends, and a write
   that starts while the delete runs starts after it (on the filesystem a
   streamed write and a `copy` pass through the queue once before they create
   their folder and temp). On IndexedDB one transaction does the whole delete. A
   buffered filesystem write holds its key for its short fill, since
   its bytes are in memory. The encryption layer serialises every change of one
   key but a streamed write, which is one commit of the inner backend. A
   `deletePrefix` through it takes no queue: a streamed write that it crosses
   ends as the inner backend's own streamed write does (over IndexedDB and the
   part-store engine it commits after the delete).
   Encrypted reads see one object too: a sealed object is opened with the keys
   of the one wrapped data key its record holds, so a chunk of another version
   does not open. When one does not, the record is read again: a read that has
   handed out no byte starts over on the new version, four times at most, and
   any other ends with `ReadError`, or with `ObjectNotFoundError` when the
   object is gone. Held by `test/batteries/key_queue_battery.dart` (the per-key
   queue) and `test/batteries/same_key_battery.dart`, run over every
   stack, and, for the instances of one machine,
   `test/platform/native/file_system_two_instances_battery.dart`,
   `file_system_lock_battery.dart` and `stress/file_system_soak_battery.dart`.
   The limits: a filesystem with no file locks (a network share) and a browser
   page with no Web Locks coordinate one instance only. Two instances that
   upgrade 1.0.0 objects in one store are coordinated by the upgrade's own key
   locks, where the backend offers them (see [Two instances while 1.0.0 objects
   are upgraded](#two-instances-while-100-objects-are-upgraded)).
   `patchMetadata` on native is a conditional write that retries: the native
   backend advertises `capabilities.conditions: true`
   (`lib/src/backends/file_system/file_system_backend_io.dart`), and the patch
   reads again up to 16 times when the object changed
   (`lib/src/cellar/storage_scope.dart`, `patchMetadata`), so two patches of one
   key at once never lose one (see **`patchMetadata`** below); and a stream that
   never ends keeps its temp or its chunks until the process ends.
10. **No `kIsWeb` in consumer code.** Every method works on every
    backend; where a platform genuinely can't deliver a behavior (e.g.
    `purgeable` on web), the parameter is accepted and the effect is
    documented. A caller's own folder is a `FileSystemBackend` handed to
    `Cellar.withBackends`, never a constructor of the facade.
11. **A caller's metadata cannot touch cellar's.** A layer keeps its own
    facts in the metadata map of the layer below, so what one layer is
    given as "the caller's metadata" is the application's plus the names of
    every layer above it. Each layer therefore owns its names and no
    others: `encryptedMetadataNames` in
    `lib/src/rules/reserved_metadata.dart`, whose stored spellings are
    frozen. A layer writes its names after what it was given, so nothing
    from above can replace them; it removes them from every `ObjectInfo` it
    returns (the encryption layer's answer leaves as `ObjectInfo.encrypted`);
    and it refuses its own with an `ArgumentError` that names the key and
    the layer, never another layer's. The application's names are checked
    once, at the top: `Cellar` and `StorageScope` call `validateMetadata`,
    which refuses every name that begins `cellar.`
    (`reservedMetadataPrefix`, held for names a later version adds). So
    what a caller reads is what a caller wrote, and reading metadata and
    writing it back always works. Held by the "reserved metadata names" and
    "validateMetadata" groups of `core_battery.dart`, the "Caller metadata
    over every stack", "Reserved metadata names at the facade" and "Each
    layer keeps only its own names in a metadata map" groups of
    `stack_battery.dart`, and two guards in `make test-guards`. One refuses the
    bare `encrypted` and `originalSize` as strings anywhere in `lib/` but in
    that file and in the format specs (`lib/src/format/specs/`). The other
    refuses every name that begins with `cellar.` in the same way, and also lets
    it stand in the frozen readers and in the seal format's test vectors.

---

## Glossary

One name per concept. A name in this table means the same thing in the
code, the tests and every document; a word that names one thing here is
never used for another.

| Name | Meaning |
|---|---|
| backend | A class implementing `StorageBackend` over one storage system: `FileSystemBackend`, `IndexedDbBackend`, a decorator, or one an app writes (`lib/src/contract/storage_backend.dart`). |
| decorator | A backend that wraps another backend and adds one behavior: `EncryptedBackend`, `ForwardingBackend` and `ChunkedBackendUpgrade` (`lib/src/decorators/`). `PartStoreBackend` is the engine over a `PartStore`, not a decorator. |
| facade | `Cellar`: the type apps use. It holds one backend per bucket and adds buckets, key prefixes, lifecycle and change events (`lib/src/cellar/cellar.dart`). |
| bucket | A name with optional rules attached (`BucketConfig`, `lib/src/cellar/bucket_config.dart`). Backends do not know buckets; the facade routes by them. |
| etag | `ObjectInfo.etag`: an opaque string that names one state of an object, the token of a conditional change (`ifMatch`). |
| error | A failure that can happen at run time is a subtype of `StorageError`, an `abstract final` class, and is meant to be caught; a programmer's mistake is a real `Error` outside it (see [Errors](#errors)). |
| keyPrefix | One namespace applied to the whole cellar, stamped on the way in and stripped on the way out. |
| scope | `StorageScope` (`lib/src/cellar/storage_scope.dart`): the view of one backend that applies the key prefix and speaks scope-relative keys. |
| object | Bytes stored under a key, with metadata; described by `ObjectInfo` (`lib/src/contract/object_info.dart`). |
| filesystem | The files and folders the operating system keeps, and one of them where its rules matter: whether it has file locks, whether a rename stays inside it, what a flush asks of it. A network share is a filesystem. One word, never "file system". |
| disk | The hardware under a filesystem: where a flush makes data arrive, the cache it keeps, the room it has. Never "drive", except in a vendor's own words. |
| volume | A space inside a bucket that an engine opens in place and rewrites, never an object. Type `Volume` (`lib/src/contract/volume.dart`); capability `VolumeHost`; the doors are `Cellar.volumes` and `StorageScope.volumes` (`lib/src/cellar/volumes.dart`). |
| incarnation | The identity a volume gets when it is made: a random id in the folder name on native and in the database name on web. A delete removes it, and a later `create` makes a new one. |
| capability | Something a backend may lack, offered as a field of `BackendCapabilities` (`lib/src/contract/backend_capabilities.dart`): the object to call, or null (`volumes`, `mover`, `storedBytes`, `otherWriters`, `verifier`, `materializer`, `persistence`, `leftovers`, `ageStamps`, `clearer`, `keyLocks`, `storeAccess`; `conditions` and `encryption` are bools). Read from `StorageBackend.capabilities`, never found by a type test. A call that needs a missing one throws `CapabilityMissingError`. |
| persistence | Whether the system may delete a bucket's bytes on its own, as the enum `StoragePersistence` (`lib/src/contract/capabilities/storage_persistence.dart`): `persistent` (only the user or the application deletes them), `bestEffort` (the system may delete them to free space) or `unknown` (cellar cannot tell). Asked with `Cellar.persistence`, requested with `Cellar.requestPersistence`. |
| PersistencePermission | The capability behind `persistence` (`lib/src/contract/capabilities/storage_persistence.dart`), offered as `capabilities.persistence`: `state()` reads what holds now and `request()` asks the system for the grant. `IndexedDbBackend` offers one over `navigator.storage`; a refusal is `bestEffort`, never an error. |
| world | One of the two runtime targets: native (`dart.library.io`) or web (`dart.library.js_interop`). |
| durability level | `Durability` (`lib/src/contract/durability.dart`), set per bucket: `relaxed` keeps every object whole through a power cut but may lose the last writes; `strict` also keeps every write that has returned, where the system's flush reaches the media. |
| seam | A place where one concern is isolated behind an interface. `FileSystemOs` (`lib/src/backends/file_system/os/file_system_os.dart`) is the OS seam. |
| roots | `StorageRoots` (`lib/src/cellar/storage_roots.dart`): the caller-supplied `persistent`, `purgeable` and optional `noBackup` folders of a cellar that keeps files: the app's answer to "where" ([How and where](#how-and-where)). |
| lifecycle | `Lifecycle` (`lib/src/cellar/lifecycle/lifecycle.dart`): the eviction rules of one bucket. |
| purgeable | `Lifecycle.purgeable`: the bucket's folder is under `StorageRoots.purgeable` when true and under `StorageRoots.persistent` when false, on every native platform. The platform decides what it does with its cache folder. |
| materialize | Turning a key into a handle a platform tool can use: a `MaterializedFile` on native (`path`, never null, and `uri` as a `file:` URI), a `MaterializedUri` on web (`uri`, a Blob URL), both under the sealed `MaterializedObject` (`lib/src/contract/materialized_object.dart`). A capability, `ObjectMaterializer` (`lib/src/contract/capabilities/object_materializer.dart`) offered as `capabilities.materializer`, never a method of `StorageBackend`. |
| battery | A test suite, a library with no `main` that exposes one function, that no file names as its own entry point: platform-blind ones in `test/batteries/`, the rest under `test/platform/` and `test/stress/`. The conformance and conditions batteries there are adapters: the checks are in `lib/src/testing/`; the same-key battery is an adapter plus the probes of cellar's own layers. |
| runner | A `*_test.dart` entry under `test/runners/` that executes batteries in one world. |
| conformance | The exam every backend passes: `StorageBackendConformance` (`ConditionsConformance` for conditional changes, `SameKeyConformance` for operations on one key at the same time), the checks in `lib/src/testing/`, exported by `package:cellar/testing.dart`. The adapters `runStorageBackendConformance`, `runConditionsBattery` and `runSameKeyBattery` in `test/batteries/` run them as one test per check. |

---

## The file tree

`src/` is in the order of its layers, lowest first. Three entrypoints in `lib/`, no kitchen-sink barrel:

```
lib/
  cellar.dart                ← the Cellar facade (most apps import this)
  backend.dart       ← backend assembly kit (compose your own stack)
  testing.dart               ← the checks for a backend of your own (no test framework)
  src/
    foundation/              ← small pure tools, below everything: clock, crc32, key_queue,
                                rev, random_hex; chunk_buffer/, event_loop/ and monotonic/ are its
                                three switches
    contract/                ← what a backend implements and an app sees: storage_backend,
                                errors, object_info, volume, write_options, key_locks
      capabilities/          ← the optional parts a backend may offer, one file each
    format/                  ← the specs of every stored format, and their checks
    rules/                   ← the checks every backend shares: key_validation,
                                write_conditions, metadata_validation, reserved names
    encryption/              ← what an application brings to encryption: the cipher,
                                the wrapping keys, the encryption mode
    backends/                ← the real backends, nothing else
      file_system/
        file_system_backend.dart       ← conditional switch: import this
        file_system_backend_io.dart    ← the dart:io backend, OS-blind
        file_system_backend_unsupported.dart ← where there is no dart:io
        store/                         ← the parts of the backend, each with one job:
                                         gate, clock, owners, commit, reads, sweep, volumes
        format/                        ← names, sidecar, mark and ladder
        os/                            ← the FileSystemOs seam (see **The platform seam**)
          file_system_os.dart          ← the port: the interface and its value types
          current_file_system_os.dart  ← the one runtime choice, currentFileSystemOs()
          helper_isolate.dart ← the helper isolate of the synchronous native
          calls; a lock's calls stay on the caller's
          store_lock.dart, lock_file.dart, grouped_flush.dart, unsupported_system.dart,
          kept_names_os.dart, spec_checked_os.dart
          platform/linux/, platform/android/, platform/macos/, platform/ios/
                                       ← what one system alone does
          platform/windows/            ← Windows' rules (windows_file_system_os.dart), its
                                       Win32Calls (win32_calls.dart), the real calls through
                                       dart:ffi (win32_ffi_calls.dart: NT calls that return
                                       their status), its numbers and retry
          shared/dart_io/              ← the behaviour dart:io shares: DartIoFileSystemOs, the
                                       places for long calls (call_limit.dart), and
                                       no_backup_exclusion.dart for a system with no backup exclusion
          shared/unix/                 ← the POSIX calls, zlib's crc32, and UnixFileSystemOs
                                       (abstract)
          shared/linux_kernel/         ← the asm-generic numbers and the proc fd of a held file
          shared/darwin/               ← XNU's numbers, the fcntl flushes, errno, and the backup
                                       attribute through core_foundation_calls.dart and xattr_calls.dart
      indexed_db/
        indexed_db_backend.dart        ← conditional switch: import this
        browser/                       ← what is read from the browser: locks, storage
        store/                         ← the parts of the backend: connections, transactions,
                                          reads, writes, changes, listing, transfers, volumes,
                                          and the older layouts
        format/                        ← names, records, schema, ladder, from_1/
        beside them: indexed_db_backend_web.dart, indexed_db_backend_unsupported.dart,
         indexed_db_connections.dart, indexed_db_door.dart, indexed_db_key_locks.dart,
         indexed_db_opening.dart, whole_number.dart
      part_store/                      ← a backend over any store that caps one value
    decorators/              ← wrap any backend
      chunked_upgrade/       ← the retired 1.0.0 chunk layout and its upgrade
      encrypted/             ← the encryption layer: sealed/ is the format, store/ the calls,
                                format/ the state mark and the reader of 1.0.0's leftovers
      forwarding/            ← ForwardingBackend, the base for your own decorator
    cellar/                  ← the product: the facade, scopes, volumes, bucket forms
      default_backend/       ← what the plain Cellar() builds
      lifecycle/             ← eviction rules, their runner and its saved state
    testing/                 ← the checks a backend of your own must pass, a folder per suite
      kit/                   ← collector, expect, matchers, report
      fakes/                 ← MemoryPartStore
test/                         ← batteries, runners, platform suites (see Test architecture)
example/
  main.dart                   ← the runnable tour; its output is pinned by test-example
  README.md
tool/                         ← this package's own tools and tables; the shared gates come
                                from whuppi/ci at the pinned tag, through ci_tool.sh
  ci_tool.sh                  ← fetches that tree once and runs one of its tools
  check_migration.sh          ← the migration guide wall
  versions.env                ← the pins local to this repo
  support.yaml                ← what runs where, and why; `make support` writes the rows from it
  needs.yaml                  ← one call per need; the README's table is made from it
  formats.yaml                ← the stored formats, their versions and the tags that hold them
  compat/                     ← drives the code of a release tag to write the stores the tests open
docs/                         ← this file, UPDATING, CAPABILITY_ROADMAP, MIGRATION, SUPPORT
assets/                       ← the README banner images
```

A file imports only from its own folder and from the layers above it in this
list, except that `cellar/` and `testing/` may use the backends and decorators.
`encryption/` imports only `contract/` and `foundation/`, and no backend imports
it: only the decorators, `cellar/` and `testing/` do.
`test/guards/layout_guard_test.dart` holds it, with the other layout rules: where
a platform may be read, where a system's symbols are looked up, that a file has
at most 600 lines that are not doc lines (the text of the seal format's test
vectors, which a tool writes, is the one exception).

Composition rules (inconsistencies are bugs):

- Each backend folder is self-contained: sibling backends never import each
  other.
- Adding a backend is a sibling folder under `backends/` that implements
  `StorageBackend`. `cellar/` and `contract/` are never touched: that is what
  backend-agnostic means structurally.
- Decorators implement `StorageBackend` and wrap any backend; the facade does
  not know which decorators it has.
- What reads an older layout lives in a `format/from_N/` folder beside the code
  that owns the format, and only the ladder of that format reaches it.

Decisions considered and rejected, kept so they aren't relitigated:
hoisting `cellar/cellar.dart` up one level (it would collide with the
   entrypoint `lib/cellar.dart`); moving the cipher and key interfaces to
`contract/` (they are what an application brings to encryption, not the
storage contract, so they have `encryption/`); splitting `errors.dart` (the `StorageError`
family is `abstract final` and must live in one library); a fixed `Shelf` enum instead of named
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

A platform is named in `lib/src/` in two kinds of place only: the folders
below, and an example in a doc comment (see [The platform
law](#the-platform-law)). There are two runtime worlds: **native**
(`dart.library.io`) and **web** (`dart.library.js_interop`). Three rules wire
them:

| Rule | Detail |
|---|---|
| Plain name = the switch | `x.dart` is the conditional re-export and the ONLY file anything outside the folder imports. `x_io.dart` / `x_web.dart` are the implementations; `x_unsupported.dart` stands in where one world has none. Nothing outside a backend's folder imports a suffixed file. |
| The default target | pub.dev's analyzer attributes to every platform whatever the DEFAULT conditional target imports; a `dart:io` default silently drops web, so the default is the web file or an `_unsupported` one. An `_unsupported` file mirrors the full surface of the real one, so the analyzer resolves real signatures. `make platforms` (pana) guards this. |
| Suffix trio → folders at three | A world's side holds at most two files as suffixed siblings. The day one side reaches three files, it graduates to `native/` / `web/` subfolders with plain filenames inside. `file_system/os/` is the shipped example of a graduated concern. |

**The FileSystemOs seam** is the one place OS identity exists:
`currentFileSystemOs()` is the package's one read of
`Platform.operatingSystem` and names every system the support model claims,
sending any other to `unsupportedSystem()` (`os/unsupported_system.dart`),
which throws `UnsupportedError`. The interface is the port for every file
operation of `FileSystemBackend`, the OS quirk points (locks, flush,
rename-over, tombstone sweep, backup exclusion, links, handles, the
checksum) among them;
a step that needs its own system's call is a method on it. It speaks paths
and small value types, never a `dart:io` type, so an implementation needs no
real file: a test can stand an in-memory disk behind it. `DartIoFileSystemOs`
is the base; Windows/macOS/iOS/Android subclasses override ONLY their own
calls. `FileSystemBackend` itself is OS-blind; tests pass an OS through
`fileSystemBackendWithSeams`, and the public constructor takes none. A new OS quirk is a new method or override, never an inline branch.

Inside, cellar joins paths with `/`, which every system it runs on opens. A
path that leaves cellar goes through `FileSystemOs.systemPath`, which writes
it as the system does (backslashes on Windows, `windowsSeparators`; the path
as it is everywhere else): the `path` of a `MaterializedFile` and of a
`VolumeDirectory`.

**`flush`** makes the data of some files, then the entries of some folders,
reach the disk, to a `Durability` level. Per OS: Linux and Android call `fsync`
on each file and folder, at both levels. macOS and iOS call `fsync` on each, and
on the last path of each device `fcntl(F_BARRIERFSYNC)` at `relaxed` and
`fcntl(F_FULLFSYNC)` at `strict` instead: one such call also covers what the
same device was given by `fsync` before it (`man 2 fcntl`), so a list costs one
device flush. A flush that is asked for while another is with the helper waits
for it, and then all that waited go as one group with one device flush
([below](#one-device-flush-for-all-that-wait)). Windows flushes each file with `NtFlushBuffersFileEx`, the last with
a sync of the device for the whole call, and does nothing for a folder, because
each rename is put on the disk by itself (see
[Limits of the durability promise](#limits-of-the-durability-promise)). The POSIX calls go through `dart:ffi`
(`lib/src/backends/file_system/os/shared/unix/unix_sync.dart`), which blocks the
isolate that makes them for a few milliseconds, so `flush` runs its whole list on
the helper isolate (`os/helper_isolate.dart`), and the caller's isolate never
waits on the disk. A write calls `flush` three times: for the two temps
before their renames, for the key's folder between the sidecar's rename and the
body's, and for the folder chain at the end. Without the first, a rename can
reach the disk before its data and leave a short or empty object under the key.
`writeFile` does not flush; the caller does.

#### One device flush for all that wait

A full flush of the device takes some milliseconds, whoever asks, and covers all
that the device was given before it. So on macOS and iOS the flushes that wait
for the disk together share one (`GroupedFlush` in `os/grouped_flush.dart`,
`AppleFlush` in `os/shared/darwin/apple_flush.dart`). The group is the helper
isolate's, so the buckets and stores of one isolate share it.

- **Nobody waits for company.** A flush that is asked for while none runs goes at
  once, alone, with the calls it always made. Those that come meanwhile are the
  next group.
- **The promise is the same.** Each write returns after the `fsync` of its own
  paths and after a device flush that came later.
- **A device gets the strongest level its group asks of it.** A `relaxed` request
  waits for `F_FULLFSYNC` only beside a `strict` one in its own group.
- **A failure stays with its owner where it can.** A path that is gone fails its
  own request. A device flush that fails fails every request of the group on that
  device, since the kernel may have dropped the data of any of them, and is not
  made again. One answer is no such failure: a filesystem that says it has no
  full flush has flushed nothing and dropped nothing. The `strict` requests fail
  with that answer, as they do alone, and the `relaxed` ones get their barrier.

Measured on a Mac: 200 `strict` writes at once take 0.5 s and took 2.6 s, and 200
`relaxed` ones take 0.11 s and took 0.14 to 0.16 s. Writes one after another
share nothing and cost what they did. Right after such a burst they can look
slower (50 `relaxed` writes in 105 ms, before in 68 ms): many flushes in quick
succession, also ones that no store makes, leave the Mac faster for a while, and
a burst now makes fewer of them; whether macOS or the disk does this is not
known.

Linux and Android flush each path with its own `fsync`, so they have no one call
to share. On Windows a group was measured and won nothing, since each rename
there flushes the device by itself.
`test/platform/native/grouped_flush_battery.dart` holds this.

**Long file calls take one of eight places.** `dart:io` makes its asynchronous
file calls on at most 32 threads, which every store of the process shares with
the application. Forty streams could hold all of them, and a `head` then waited
for a stream's piece to end. So a long call first takes a place in the
`CallLimit` of its isolate (`os/shared/dart_io/call_limit.dart`), first come,
first served, and the other threads answer the short calls. Two numbers decide
it, and only that file reads them (`P10` of the layout guard):
`longCallsAtOnce`, 8, is how many run at a time, and `directLength`, 256 KiB, is
the size over which a read or a write of a whole file or a range is a long call.
Each piece of a stream, the close of a file that was written in pieces, a copy, a
recursive delete and a listing are long calls of any size. The close is one
because it waits for the disk: beside 40 streams, 22 closes at once held most of
the threads for up to 0.2 s. A place is held for one piece and never for a stream: `openRead` is
a loop of reads of 64 KiB, each with its own place, and a listing gives its
place back while its listener pauses, when at most one batch of names is still
under way. What holds a place runs calls of `dart:io` alone and asks for no
second place, so no two calls can wait for each other, also with a single place.
On Windows the reads run on the helper isolate, so they take none.

**The event loop seam** is the one place a turn of the event loop is asked
for: `eventLoopTurn()` (`event_loop.dart`) completes on a later turn, after
every microtask queued before it has run and everything those queued. Native
posts a message to a `RawReceivePort` and the web posts one through a
`MessageChannel`; neither makes a timer, so a hidden page or one whose timers
are throttled does not stretch the turn, and a long loop that yields through
it lets the page draw and take input between slices.

**No call holds the isolate longer for more data.** An `await` of something that
is already there is no turn: it goes on before the event loop takes its next
event. So a loop over the bytes or the names of a large store asks
`LoopShare.due()` (`event_loop/loop_share.dart`) between two pieces of its work,
and awaits a turn when the last one taken this way is older than half a
millisecond: at most one turn in that time, needed or not. `bytes_in_turns.dart`
and `sort_in_turns.dart` in `lib/src/foundation/` hold the loops that several
layers need: the checksum, a copy, a join, a sort. On the filesystem a body with
a checksum is written in slices of 256 KiB, each a copy that is summed and then
written, so the checksum is of the bytes in the file also when the caller
changes its buffer meanwhile; the part store and IndexedDB copy and sum a part
the same way. One call of a `SealCipher` is one piece, and cellar cannot pause
inside it. A file is read in slices of 1 MiB into one list, since one read of
all of it arrives in one step. What still grows with the data is what a platform
hands over in one piece: the value of a record of 1.0.0 in a browser, and in
WebAssembly a new list of Dart's as long as the whole body. A garbage collection
holds the isolate too, and every other isolate of its group, for as long as it
copies what is live. So a loop keeps no more alive than its answer needs: a body
that comes in chunks is put together by `GrowingBytes`, with one chunk alive
beside it, and a listing holds names and no paths. Held by
`test/batteries/asks_battery.dart`, which counts how often each loop asks for a
turn, by numbers written out beside the loops they count;
`test/batteries/blocking_battery.dart`, which in a compiled program compares one
large call with many small ones that do the same work, and allows the large one
twice their longest block and the half millisecond that every block may have; and
`test/batteries/pause_battery.dart`, which changes,
writes, deletes, cancels and disposes while a call pauses. `S4` of the layout
guard refuses an ask whose turn is not awaited.

**The filesystem sums by the system's zlib.** `FileSystemOs.systemCrc32` is
`crc32` of the zlib that Android, iOS, macOS and Linux ship
(`os/shared/unix/unix_zlib.dart`), and `StoreContext.newCrc32()` hands it to
every checksum of the store. It uses the processor's own instructions, which
Dart cannot reach, and it gives the value that the tables of `Crc32` give, so no
stored byte tells which of the two summed it. The port answers null when the
library does not open, has no such name, or fails the standard's check value, and
always on Windows, which documents no such function; then the tables sum. The
bytes go through one block of native memory of 64 KiB, allocated and freed within
one synchronous call. The part store and the web builds have the tables only.

---

## The platform law

**A caller's ask means the same on every platform.** What an application
sets, calls and relies on through `package:cellar/cellar.dart` holds on
every system and in every browser cellar claims, or it is not in that
library. How cellar keeps it is free to differ, and does: that is what the
seam above is for.

The unit of the law is the **promise**, never the **means**. One promise,
"a write that returned survives a power cut", is a full flush on one
system, a plain one on another and a transaction option in a browser. That
is one feature.

### The three legal shapes

| Shape | The rule | Examples |
|---|---|---|
| **One promise, several means** | The README states one sentence. Each platform keeps it its own way. A battery proves that sentence on every runner. | `Durability`; the atomic replace of a write; the store lock; `excludeFromBackup` where the system has a flag or a place for it |
| **A need with a declared answer** | Where platforms truly differ and the caller must know, the API names the need and answers with the truth, on every platform, without throwing. Absence is a value. | `Cellar.persistence()` answers `persistent`, `bestEffort` or `unknown`; `Volumes.forms()` answers what this bucket can host; every field of `BackendCapabilities`; a notice through `onNotice` |
| **A floor, and better where a platform allows** | The floor is the promise and a battery proves it on every runner. A platform may do better only when better removes harm the floor already allows, changes no answer a caller could build on, and the caller can ask for nothing. | a condition checked inside the commit transaction where the store checks conditions itself, and before the write where a wrapper has no such store |

**The test for the third shape:** could a developer who saw the better
behaviour on one platform write code, or pass a test, that fails on the
floor? If yes, it is a feature. It then holds everywhere or it is a
declared answer.

### The illegal shape

**An ask that silently does nothing somewhere.** The caller named a need,
the API took it, and on some platform the need is not met and nobody is
told. A list of platforms in the doc comment does not repair it: the code
that sets the option does not show the list.

The repair is always one of the legal shapes: keep the promise by that
platform's own means, answer the ask truthfully, or take the ask out of
the facade.

### Where a platform's means lives

| Layer | Holds | May name a platform |
|---|---|---|
| The OS seam, `lib/src/backends/file_system/os/` | the calls that differ between native systems | yes: it is the only code that does |
| The event loop seam, `lib/src/foundation/event_loop/` | one turn of the event loop, by a port message on native and a MessageChannel on the web, never a timer | native against web |
| The chunk buffer seam, `lib/src/foundation/chunk_buffer/` | who made a list of bytes, and the quickest copy between two makers. Native has one maker. A page compiled to WebAssembly has two, Dart and the browser: a copy within one maker is a move of memory, one between them is over a hundred times slower, and WebCrypto and IndexedDB read only the browser's with no copy. The loops of `bytes_in_turns.dart` and the overwrite of a plaintext go through it | native against web |
| The elapsed-time seam, `lib/src/foundation/monotonic/` | the reading behind `Clock.monotonic`: a `Stopwatch` on native, and `performance.now()` on the web, since a compiled `Stopwatch` reads the wall clock in a worker | native against web |
| A backend, `lib/src/backends/` | one substrate; it says what it can do in `BackendCapabilities`, by need | its own substrate |
| The switch, `lib/src/cellar/default_backend/` | the one choice between native and web, by conditional import; its functions return backends and nothing else | native against web |
| The facade, `lib/src/cellar/` and the shared layers | needs | no: not in a name, a parameter, an enum value, an error or a branch |
| A doc comment of the facade | the promise | only in a paragraph that begins "For example" |

A system cellar does not claim gets no default. `currentFileSystemOs()`
names every system the support model claims and sends any other to
`unsupportedSystem()` (`os/unsupported_system.dart`), which throws
`UnsupportedError`. It surfaces at `Cellar.open`, before anything is
written. A store that may or may not flush is worse than one that says no.

### Names

A public name says the need. It holds nothing of the means: no platform,
no vendor, no folder, no protocol.

| The need | The name | Not |
|---|---|---|
| the system may delete this bucket to free space | `Lifecycle.purgeable` | a name of the folder it is put in |
| this bucket must not go into the user's backup | `BucketConfig.excludeFromBackup` | a name of one vendor's backup |
| what an engine is handed for a volume | `VolumeForm.directory`, `VolumeForm.indexedDb` | a platform's name on the parameter |
| a time cellar may believe for a deletion | `trustedNow` | a clock: it replaces one reading, for one purpose |
| where a store that keeps files may put them | `StorageRoots.persistent`, `.purgeable`, `.noBackup` | the folder names of one family of systems |

A result type may name the form a consumer is handed (`MaterializedFile`,
`VolumeIndexedDb`): a consumer is written for one form, and picks by it.

### Time is a need too

A deletion by age believes `deletionNow` and no other clock: a
`trustedNow` the application gave, or, without one, a reading of the
device's clock that an earlier look has saved. The age of an object is
counted from `agedFrom`, a time cellar stores with it, never from a date
the filesystem wrote. Liveness of another instance is a held lock, never
an age. So a clock that is wrong, in either direction, at a write or at a
pass, has one stated effect on every platform, and the README states it.

### The walls

Six walls hold the law in this package, and a seventh belongs to ci's
support check. Each built wall is red on a tree that breaks it.

| Wall | Refuses | Where |
|---|---|---|
| Public names | a platform word or a means word in a name the facade library exports. The words are `tool/api_words.tsv`; a name that must carry one is in `tool/api_words_allowed.tsv` with its reason, and a line there that matches nothing fails | `make test-guards` |
| Public docs | "no-op", "is ignored", "native-only", "web-only", "has no effect", "throws on web", in the doc comments of the files `lib/cellar.dart` exports and in the README; and, in the doc comments alone, a platform word outside a paragraph that begins "For example" or "Example:". The patterns are `tool/doc_words.tsv` | `make test-guards` |
| The ask law | an ask with no test, a test with no ask, and an ask that is silent. Each public option has a test named `ask: <Class.name>`, in `test/batteries/ask_law_battery.dart` or in `test/platform/native/ask_law_battery.dart`, and `test/platform/web/ask_law_battery.dart` holds the browser's own; the list of options is computed from the facade library. Each test sets the option to each value on a real cellar and observes: the observation differs, or the cellar said that it does not keep the ask here (a notice, or the API that answers for it), or the test argues, for that runner and with a reason, that the need is met with no act. Equal, silent and unargued fails | every runner, through both runner files |
| No platform in the facade | `Platform.`, `dart:io`, a browser import, a conditional import or a test of a backend's class in `lib/src/cellar/` or a shared layer, outside `default_backend/`; and a function of `default_backend/` that returns anything but backends | `make test-guards` |
| Backends keep to their contracts | a public method of a backend class that is in no contract the class implements, and an exported backend class that is a capability itself. A duty that exists only as a method someone must remember to call is not a contract: a backend removes what dead work left when it opens, by itself, and offers `leftovers` for a long run | `make test-guards` |
| One clock for deletions | a read of `Clock.now()` in a file that deletes, outside `deletionNow`, unless the line says why. And the jump battery: the device's clock set years ahead and years behind, across restarts, on every stack and runner; nothing a right clock keeps is gone beyond the README's stated limit | `make test-guards`; every runner |
| Claimed systems | a system the selector names and the support model does not claim, or the reverse | ci's support check, not built in this package |

The guards are `test/guards/api_names_guard_test.dart` (public names, with
`tool/api_words.tsv` and `tool/api_words_allowed.tsv`),
`doc_words_guard_test.dart` (public docs, with `tool/doc_words.tsv`),
`ask_law_guard_test.dart` (the option list against the `ask:` tests, and
no observe that only reads a field back), `facade_code_guard_test.dart`,
`backend_contract_guard_test.dart` and `clock_guard_test.dart` (with
`test/batteries/jump_battery.dart` on every stack and runner). `make
ask-mutation` proves the ask wall on a copy of the tree: for each ask every
read of it in `lib/` is replaced with its default (or the test's other
value), its `ask:` test is run, and a test that still passes is a survivor;
a release needs none. The capability law below is the same law for
backends, and has its own two walls: the refusal of `throw
UnsupportedError` in `lib/` and `test/batteries/capability_law_battery.dart`.

What the walls do not do: they do not judge whether a "better where a
platform allows" is safe. That is decided by the test for the third shape
above, and written in this section when it is decided.

---

## How and where

Two questions, two owners. Every piece of code that touches storage answers
one of them, and that decides the package it belongs to.

| Question | Who answers | Where the code lives |
|---|---|---|
| **How** are bytes stored on this system: locks, hard links, renames, flushes, backup exclusion, the layout under a root | cellar | `lib/src/`, with every difference between operating systems behind `FileSystemOs` |
| **Where** does this app keep its data: its persistent folder and its purgeable folder | the app | the caller's code, handed to cellar as `StorageRoots` or as a folder of a `FileSystemBackend` passed to `Cellar.withBackends` |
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
(`default_backend/default_backend_io.dart`; the group "where a native
cellar stores is the caller's to say" of
`platform/native/cellar_at_path_battery.dart`).

---

## Durability mechanics

| Mechanism | Where | Guarantee |
|---|---|---|
| Temp + rename | filesystem writes | A crash mid-write leaves the previous object; readers never see a torn file. A move renames the existing body through the same step, and a crash leaves the source, the destination or both whole. |
| Flush | filesystem writes and deletes | A returned write is stored to the bucket's durability level, and a returned delete stays deleted. See the limits below. |
| Transaction complete | IndexedDB writes | A returned write, delete, copy or metadata change is stored: the call returns on the transaction's `complete`, and a transaction that aborts fails the call. The transaction's `durability` option is the bucket's level. |
| Generation tags | IndexedDB parts | A replaced object's stale parts can't mix into a new read: parts are keyed `[key, generation, index]` and the `objects` record naming one generation lands last. See **The IndexedDB record shape**. |
| Tombstones | Windows deletes (`os/windows_…`) | Windows refuses `DeleteFile` on open handles, so `delete()` renames to `.cellar_tombstone.<random hex>` in the same folder (a rename works while every open handle shares delete access, which cellar's own streamed reads do) and removes the tombstone when possible; the sweep that a backend runs at its first operation retries leftovers. `list`/`head` skip tombstone paths, and a write refuses a key with a segment that contains the tombstone marker, so a tombstone cannot collide with an object written by this version. A streamed read that is open stops neither a delete nor an overwrite on any OS, and reads the object it opened to the end. On Windows a handle without delete sharing that a program opened on the key's own file refuses both: the change is tried again for a second and then fails with a `WriteError`. A shared `materialize` is a hard link, so a program that holds that path stops neither; it only keeps `dispose()` from removing the link, which the sweep removes later. POSIX pays nothing — plain `File.delete()`. |
| Sidecar metadata | `.meta.json` (filesystem) / record fields (IndexedDB) | `head`/`list` are body-free and cheap, and on the filesystem the sidecar is two generations long. See **The filesystem sidecar** below. An unparseable sidecar reads as no metadata and is left where it is; the next write replaces it. `onNotice` hears of it once per backend, and a layer above is told that the record is lost (see **A record that does not describe its body** below): a cellar without encryption over a store with the encryption mark refuses to read such an object. An age stamp is not written over such a file, since it would hide the loss. Where metadata IS the body (an IndexedDB record missing required fields) there is no truth to rebuild from → `CorruptedObjectError`. That's the package-wide convention: recover silently when truth exists, throw typed when it doesn't. |
| Backup exclusion | iOS and macOS (raw `com.apple.metadata:com_apple_backup_excludeItem` with the value the system's property layer writes; read back through `kCFURLIsExcludedFromBackupKey`) | `BucketConfig(excludeFromBackup: true)` excludes the bucket root; the attribute inherits to everything under it. Applied through the OS seam as the bucket opens and on its first write; a folder cellar excluded carries a mark of its own, so turning `excludeFromBackup` back off takes off that exclusion and no other (an exclusion that is already on the folder when the bucket is opened with `true` becomes cellar's, and a later `false` takes it off; one that cellar has only met at opens with `false` is never touched), and a failed change is named to `onNotice` and retried at the next open, never failing the write. A failed exclusion leaves the folder backed up, and a failed removal leaves it excluded. The bucket's folder is cellar's: the only other party that could exclude it is the app, and it does that through `excludeFromBackup: true`. Where the seam cannot exclude a folder (Android, Linux, Windows; web for every bucket), `onNotice` says so once: Android's no-backup folder (`StorageRoots.noBackup`), when given, is the exclusion instead, and the bucket is placed there with no flag. `excludeFromBackup` lives on `BucketConfig`, not `Lifecycle` — backup and eviction are independent axes (a permanent bucket can be backup-excluded; a cache can be backed up). Default `false`: user data lands in iCloud without the dev thinking about it. |

### The folder chain

A folder that exists proves nothing about the disk: another call may have
created it and failed, or been killed, before it flushed the folder's name. An
object flushed into such a folder is lost with it at a power cut. So a commit
never trusts a folder it finds.

- Every commit that says "stored" flushes its **chain** last: the key's
  folder and each folder above it, up to and including the bucket. A metadata
  change is a commit too.
- A move, of an object or of a volume, also flushes the destination's chain
  **before** its rename, because the rename removes the source's name: a
  power cut must not lose the only folder the bytes are in. This holds at
  `relaxed` as well, since the object was stored long before.
- The names of the bucket itself, of the folders above it and of the reserved
  folder's own folders are flushed once per instance, at its first commit.
  Above the bucket, a folder the system refuses to flush (no permission, a
  read-only volume, an unsupported call) ends that pass without failing the
  write. Any other failure fails it.
- A folder of the chain that is gone fails the commit.
- When a write has to create the bucket's folder again, because something
  outside cellar removed it, the instance forgets the store it knew and writes
  the format mark, the owner file and these flushes afresh.
- A delete flushes the key's folder only: a folder lost with its name takes
  the deleted object with it. When another call took the folder away meanwhile
  (a write of the key that is the folder's path), the nearest folder above it
  that is there is flushed in its place: were the folder's name to come back
  after a power cut, the deleted object would come back in it. The look for the
  folder comes after the flush, so an undisturbed delete makes no flush more. A
  move treats the folder it moved out of the same way.

Held by `test/platform/native/folder_chain_battery.dart` and
`test/platform/native/folder_chain_repair_battery.dart`.

### Limits of the durability promise

- On web the level is the transaction's `durability` option, which the
  browser may treat as a hint: `relaxed` lets it report a commit before the
  data is on the disk, `strict` asks it to wait. A browser may also evict an
  origin's data whatever the level.

- `relaxed` does not promise that the last writes before a power cut
  are still there. Each is gone whole, never corrupt. Only `strict`
  promises a returned write survives, and only on the operating systems
  where a flush reaches the media.
- Two devices keep no order between them. A move between two buckets, and an
  upgrade between two stores, copies an object and then removes its source. On
  Apple systems at `relaxed` a power cut could keep the removal on one device
  and lose the copy on the other. So the source goes only after the copy's
  store has reached its durable point (`DurablePoint`, internal): the
  filesystem backend asks whether the two buckets are on one device
  (`FileSystemOs.keepsOrder`, by `st_dev`), and flushes the copy's device in
  full when they are not, once for each object. The move of a volume between
  two filesystems does the same once its copy is in place
  (`StoreFlush.orderBefore`). One full flush of the bucket's folder is enough:
  it carries everything flushed on that device before it. On Linux and Android a commit's
  `fsync` has put the copy on the disk already, and on Windows its write-through
  rename has, so nothing is added there. The encryption layer has the point of
  its inner store. `ChunkedBackendUpgrade` has one of its own, which is never on
  the device of another store, and asks its current store before it removes an
  old object. IndexedDB, the part-store engine, `ForwardingBackend` and a
  backend of your own have none: between two of them the order of a copy and its
  source's removal across a power cut is the browser's or the store's own. Held
  by `test/platform/native/file_system_order_battery.dart`.
- What orders a step after the one before it at `relaxed`, by system:

  | System | What orders the next step | On the fake disk |
  |---|---|---|
  | Apple, APFS or HFS | `fsync` of the files and folders, then the barrier | a flush is a barrier |
  | Linux, Android | a real `fsync` of the file and of the folder, so the step is on the media | a flush is durable |
  | Windows, NTFS | no flush of a folder. A rename is written through, so it is on the disk when it returns. The usual delete starts with such a rename, to a tombstone. The fallback, a delete in place where that rename is refused, goes through a handle that is written through; only on a volume that takes no POSIX delete is it a plain delete, which nothing orders before the next step | a rename is durable, a plain delete in place is not |
  | Apple, a volume without the barrier (FAT, exFAT, a network share) | nothing: `relaxed` falls back to a plain `fsync` | no promise, so no test |

- Apple documents `F_BARRIERFSYNC` in `man 2 fcntl`: "The barrier applies to
  I/O that have been flushed with fsync(2) on the same device before. These
  operations are guaranteed to be persisted before any other I/O that would
  follow the barrier". And: "A barrier can be used to order two phases of
  operations on a set of file descriptors and ensure that no file can possibly
  get persisted with the effect of the second phase without the effect of the
  first one. To do so, execute operations of phase one, then fsync(2) each FD
  and issue a single barrier. Finally execute operations of phase two. This is
  currently implemented on HFS and APFS." cellar follows that recipe: it
  flushes the files and the folders of a step and issues one barrier per device
  before the next step. That an `fsync` of a folder carries the folder's name
  changes is not stated by Apple; it follows from the recipe and from APFS
  keeping copies of its superblock that "hold the state of the container at past
  points in time" (Apple File System Reference). No test here can observe a real
  disk.
- Windows has no flush of a folder here, so each rename has to reach the disk by
  itself. A rename over a key goes through `NtSetInformationFile` with POSIX
  semantics, then a normal `NtFlushBuffersFileEx` of the renamed file on the same
  handle; a flush that fails fails the write, at both levels. No page of
  Microsoft says that this flush carries the file's new name to the disk; it is
  what cellar takes NTFS to do. A volume that refuses the POSIX rename, the
  rename to a tombstone and the rename of a folder go through the SDK. In the
  source of Dart 3.14.0, `File.rename` sets
  `DWORD flags = MOVEFILE_WRITE_THROUGH | MOVEFILE_REPLACE_EXISTING;`
  (`runtime/bin/file_win.cc`) and `Directory.rename` sets
  `DWORD flags = MOVEFILE_WRITE_THROUGH;` (`runtime/bin/directory_win.cc`),
  each for `MoveFileExW`. Microsoft documents the flag: "The function does not
  return until the file is actually moved on the disk."
- On a filesystem that has no barrier command (FAT, a network share),
  `relaxed` on Apple platforms is a plain `fsync` there: the call is made
  when `F_BARRIERFSYNC` fails with an error number that says it is not
  supported (`barrierUnsupportedErrnos`). Any other failure fails the flush.
  A plain `fsync` orders nothing in the disk's cache.
- `F_FULLFSYNC` exists on HFS, FAT, UDF and APFS alone (`man 2 fcntl`). Where
  the system refuses it, the full flush of a prefix delete, of the sweep and
  of the durable stamp of cellar's own names ends as a write of the same bucket
  does: at `relaxed` it is a flush at the bucket's level, and at `strict` it
  fails, for the stamp with a `WriteError`.
- `strict` fails rather than promise what the disk cannot do: a failed
  `F_FULLFSYNC` fails the flush, and the message says the disk could not
  make the write durable to the `strict` level and names the path.
- The error number in a flush failure's message is read after the call
  returns, so it may belong to a later call.
- A failed flush fails the write with a `WriteError` (a `StorageFullError`
  when the error number says the disk is full) whose `cause` is the
  `FileSystemException`, like every other native file failure.
- The power-cut tests run on a fake disk (`VolatileFileSystem`) that builds
  every disk state the unflushed work allows. It proves the order of the calls
  cellar makes, not what a real disk or filesystem does with them. On the fake
  disk a folder's flush at `relaxed` orders its name changes before every later
  change on the same device. A rename
  between two folders never removes the old name before the new one is on the
  disk, so a crash leaves the old name, the new name or both; the fake builds
  those three and no state with neither. Windows, iOS and Android run the real
  flush only in CI's full matrix or on a device.
- A body changed or restored from outside cellar, so that it matches
  neither identity in its sidecar, keeps the metadata last written.
- Two replaces of one key with the same size inside one tick of the file
  system's clock cost the second one a change of its body's time, by the
  smallest step the disk keeps, so no two generations ever tie.

### The filesystem sidecar

`<key>.meta.json` is one JSON object. `v` is the record's own version, the
mark that tells cellar's sidecar from a caller's JSON file. `contentType` and
`metadata` at its top are the current object's, in the place a sidecar of 1.0.0
has them. Two fields describe a replace:

- `body` identifies the bytes the top fields were written with: `size`,
  `modified` (the body's modification time as the system's `stat` answers
  it for the flushed temp before it is renamed, cut, never rounded, to
  whole microseconds since the epoch; a reader compares it with its own
  `stat` of the body, exactly) and `crc32`, when the bucket keeps checksums or
  the write had a content type or metadata.
- `previous` holds `contentType`, `metadata`, `body`, `rev` and `agedFrom`
  of the object that was at the key when the replace began (`body` is null
  when the key held none). `replaceMetadata` writes no `previous`.

`rev` at the top is the commit's token, the object's etag, and `agedFrom` is
the object's age stamp in microseconds since the epoch, UTC, absent when it
has none; `replaceMetadata` keeps `agedFrom` and writes a new `rev`, and
`AgeStamper.stamp` writes `agedFrom` in the sidecar keeping `rev` (and, for
an object with no rev, the sidecar's modification time) as they were.

A sidecar from 1.0.0 has the two top fields only and reads as current with
no identity. A body keeps the modification time the system gave it at its
write or its move, except when it would tie the body it replaces by size and
time: the commit then moves the new body's time forward by the smallest step
the disk keeps, at most two seconds, and fails when the disk keeps none.

**The reader** (`head`, `list` and `copy` use it) stats the body, then:

1. no sidecar, or one that is not a JSON object: no content type, no metadata,
   and nothing deleted (this build never leaves the second; a store of 1.0.0 can
   hold one);
2. the body matches `previous`'s size and time and not the current
   identity: the previous content type and metadata;
3. anything else, a body that matches neither included: the current
   content type and metadata. No commit leaves two generations that one body
   matches, and the reader never reads the body's bytes to choose.

**A record that does not describe its body.** Nothing in a store of 1.0.0 joins
a body to its sidecar, so it can hold a body with no sidecar, or with the
sidecar of the object before it. A sidecar of this build has the mark `v` and
names the size and the time of its body. A record describes its body when it
names one of the size the body has. Every other record does not: there is no
sidecar, it does not parse, it has no mark, or it names another size. The
backend then answers an `UnboundObjectInfo`. When the record has a seal entry,
the entry stands, and the read proves it. For every other one the encryption
layer looks at the object's first bytes: a header that the encryptor accepts
means an encrypted object, anything else an unencrypted one, whatever the record
says. One record keeps its word: a marked one that says encrypted, over bytes
with no header, since the bytes may be a cut ciphertext. That is a
`CorruptedObjectError`.

- **The time is not asked, only the size.** The etag's test asks both (see
  [Etags and conditions](#etags-and-conditions)). A restore from a backup keeps
  sizes, and many tools do not keep times: of 700 objects, none kept its time
  through `rsync -a` or a `ustar` archive on macOS. With the time in this test,
  every object of a restored store would cost a header read, and an unencrypted
  object whose bytes begin like a ciphertext would be taken for an encrypted
  one. What it gives up: a marked record over another body of exactly the same
  stored size is believed.
- **The cost.** `head` and a listing with information read the header's bytes of
  each such object, until it is written again. The read calls have those bytes
  already, except `readRange`. The walk of a lifecycle pass reads none; an
  object it asks about or evicts costs one `head`. An object that 2.0.0 wrote
  costs nothing.
- **Nothing is settled at the upgrade.** The names rung has no encryptor, a
  rewritten sidecar would change an etag by cellar's own work, and a 1.0.0 build
  that writes afterwards makes such objects again.
- **`onNotice` hears once per backend** when the bytes prove that such a record
  is an earlier object's: a ciphertext under a record that says plain, or plain
  bytes under one that names a plaintext of another size. Its content type and
  metadata may be that object's.
- **A header and nothing more** is decided by the store's birth. This build
  stores none, so in a store born at 2 it is a cut ciphertext, a
  `CorruptedObjectError`. In a store born at 1, and under a 1.0.0 record, it is
  an empty object when the record says encrypted and names the size 0, or
  neither a size nor a chunk size: a store of 1.0.0 can hold a streamed object
  whose record never got its size. The names may be the bare ones or `cellar.`
  ones, since a metadata change writes them anew over the old bytes. With no
  record, a damaged one or another size it is a cut ciphertext.
- **A size that the stored length does not give is damage.** No 1.0.0 ciphertext
  marks its last chunk, so one that was cut between two chunks decrypts without
  an error. The layer compares three sizes: the one that follows from the stored
  length and the chunk size, the header's when it is above 0, and the record's.
  Two that differ are a `CorruptedObjectError` for every read, `copy` and `move`.
  A record that does not describe its body may be an earlier object's, so its
  size counts only where the bytes end between two chunks and are fewer than it
  names. `head` and a listing read no header where the record names a size; they
  refuse only a stored length with no room for it.

**1.0.0's bare `encrypted` is a claim, on every backend.** A store born at 1 can
hold unencrypted objects whose records still carry the names of encrypted ones.
So there the bare name with no `cellar.encrypted` beside it is never believed
over the bytes, wherever the record lies: a filesystem sidecar, an IndexedDB row
or a chunk manifest, before the upgrade and after it.

- **The sizes decide first, with no read.** The bare `originalSize` is the length
  of the plaintext, and a ciphertext is longer by a header and a MAC at least. An
  object of exactly that size is plain. One with room for both is taken as the
  name says. (A record that does not describe its body asks the bytes there too.)
  A ciphertext cut to exactly that length is told by its header, which names that
  size too: every call that hands out bytes looks, with one header read for
  `readRange`, `copy` and `move`. `head` and a listing do not.
- **The bytes decide the rest:** a claim with no size, or with a larger one than
  the object, costs `head` one read of the header's length.
- **A read finds out anyway:** it has the first bytes, and a claim over bytes with
  no header gives the bytes. `CorruptedObjectError` is for `cellar.encrypted`,
  which 2.0.0 writes with the bytes it describes.
- **A cellar with no encryption** has the sizes and no encryptor: it hands out an
  object of exactly the named size, and refuses every other claim.
- **A change settles the object.** `replaceMetadata` asks the bytes and writes what
  they are, with no bare name. A copy or a move of a filesystem object whose
  record the bytes prove wrong writes the true record on the source first, since
  the destination's record is one of its body. A cut between the two leaves a
  settled source.

**The writer** (`write`, `writeStream`, `copy`) fills a body temp, then commits
a sidecar describing both outcomes (a temp, one flush of both temps, renamed
over, its folder flushed), then renames the body temp over the key (the commit
point) and flushes the folders. When the new body has the same size and
modification time as the one it replaces, the writer first moves the new body's
time a step on, so the reader can always tell them apart. Every commit
writes its sidecar first, with the new `rev`, even when the new object has no
metadata. A commit that fails after that leaves the new sidecar: the old body
matches its `previous` and keeps its own metadata, and one with no body beside it
is ignored and swept. The sidecar of a new key is removed at once when the key
turns out to be a folder. A commit that fails at its last flush has replaced the
object already. A sidecar is never rewritten in place.
`replaceMetadata` commits a sidecar the same way, with a new `rev`, even when
the new metadata is empty, and throws `ObjectNotFoundError` for a key
with no object. `delete` removes the body and flushes, then removes the
sidecar and flushes. A sidecar without a body is ignored; a body without
its sidecar would be an object that lost its metadata, so the body goes
first. `deletePrefix` removes the loose files it finds in two phases, every
body and then every sidecar, with one flush of each folder after each
phase, so the cost is two flushes per folder however many objects it
removes. A folder that the prefix covers whole goes in one rename into
`.cellar/trash`. When all such folders are there, one flush of the trash and of
the folders that held them makes the renames durable, in full at both levels
(`StoreFlush.foldersInFull`), and only then are they deleted: one full flush per
call, however many folders it takes. A power cut leaves each folder with every
object whole, or removes it. The sweep removes what a cut leaves in the trash,
after a full flush of its own, since a delete that was killed may not have
flushed its rename. Two cases take a folder's files one by one, in the two
phases above: a rename the system refuses (Windows, while a file in the folder
is open), and a store that still holds names an earlier build wrote, whose
folder can lie in two folders on the disk.

What keeps a sidecar's removal from reaching the disk before its body's, in
`delete`, for loose files and in those two cases:

| System | Call between the two removals |
|---|---|
| Linux, Android | `fsync` of the folder, at both levels |
| macOS, iOS | `fcntl` on the folder: `F_BARRIERFSYNC` at `relaxed`, `F_FULLFSYNC` at `strict` |
| Windows | no flush of the folder: `deleteFile` first renames the file to a tombstone, which the SDK does with `MOVEFILE_WRITE_THROUGH`. Where that rename is refused (the folder takes no new name: a full disk, a right to delete and not to add), the file is deleted in place with POSIX semantics through a handle opened with `FILE_WRITE_THROUGH`; Microsoft: "A write-through request via FILE_FLAG_WRITE_THROUGH also causes NTFS to flush any metadata changes, such as a time stamp update or a rename operation, that result from processing the request". That a delete is such a change is cellar's reading |
| a volume that stores a coarser time than it answers | nothing, for one case: the sidecar names a body by the time the system answered for it. When the volume stores a coarser one, a remount changes the time of every body, and a power cut during a replace can then leave the old object with the new content type and metadata, since the old body matches neither identity. Every etag of the store also turns to its weak form at the remount. Linux cuts a FAT time in memory at once, so its `stat` answers the same before and after; the other systems, their exFAT drivers and network servers are not measured |
| a volume with no journal or no barrier (FAT, exFAT, a network share) | nothing that holds, a plain delete in place on Windows included: a power cut can leave an object without its metadata, or leave a deleted folder in place |

Held by `test/platform/native/file_system_delete_prefix_battery.dart` and
`test/platform/native/names_rung_battery.dart`. That no act at `relaxed`, and no
copy that then removes its source inside one device, loses a body or its
metadata on a barrier disk is held by
`test/platform/native/file_system_order_battery.dart`, which also pins the loss
that is left on Windows: the plain delete in place, on a volume that takes no
POSIX delete.

**A move goes through the same writer.** The filesystem backend's mover renames the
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
source's are flushed, and the source's sidecar is deleted last, without a flush,
unless a different file holds the source name. At `strict` the removal of a
sidecar that is not as cellar writes one is flushed, since alone it would be
listed as an object. The look costs one `fileExists` call per move, and a
`sameFile` call only when the source name is still there. `sameFile` is
`FileSystemEntity.identical`, which compares the files the two paths resolve to
(two names of one file, not two files with the same bytes, and not a link and
its target). A folder the move creates is flushed before the rename, since the
rename removes the only other name of the body. A failure before the rename
leaves the source body and its sidecar as they were;
the cleanup of a failed call removes only the temps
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
(`lib/src/backends/file_system/os/shared/unix/unix_flock.dart`), on a descriptor of its
own, opened with `O_CLOEXEC` so a process cellar's host starts never keeps a
lock alive. The file is opened with two arguments, and a file that is not
there (the open failed) is created through `dart:io` and opened once more:
`open` is variadic in C, and a variadic call through a fixed `dart:ffi`
signature passes its third argument wrongly on Apple arm64.

On Windows the lock is one byte far past the content, so the file stays readable
and writable through other handles. Up to 2.0.0-dev.0 it was taken by
`RandomAccessFile.lock`. It is now taken by `NtLockFile`
(`lib/src/backends/file_system/os/platform/windows/win32_nt_lock.dart`), on the
same byte of a file opened the same way, so each excludes the other. `dart:io`
gives such a file up only when the memory of its object is collected: the lock
of an isolate that was gone stayed held for as long as its process had nothing
to do. The NT call and not `LockFileEx`, because it answers its status itself.
The code of a refused `LockFileEx` comes from `GetLastError`, a second call, and
beside isolates that collect garbage about one answer in ten thousand was 0: a
lock that is busy would then be a failed write. The call runs on the caller's
isolate and opens only a file that is there. A missing one is made through
`dart:io`, on a thread of its own, because to make a file takes Windows some
milliseconds now and then.

**The lock never blocks the isolate.** `FileSystemOs.lockFile` asks without
waiting (`LOCK_NB`) and, while the lock is held, asks again after a pause that
grows from 50 microseconds to 5 milliseconds. After the wait (30 seconds,
`storeLockWait`) it throws a `FileSystemException`, which the backend reports as
a `WriteBusyError`; the key is as it was and the commit's temps are
removed.

**Sixteen files.** Each bucket's root holds `.cellar/locks/0` to
`.cellar/locks/f`. A key's commit takes the file of its stripe, `keyHash(key) &
15`; a move takes the two stripes of its keys, and `deletePrefix` takes all
sixteen, always in index order. Every operation that changes what a reader can
see takes them: a write, a copy, a streamed write, a delete, a metadata change, a
move and a prefix delete. A body's fill takes none. A change of a volume takes
one more file, `.cellar/locks/10`, for its whole length (see
[Volumes](#volumes)). So does a write of the format mark: the mark is read again
and then written under that lock, so a mark that another instance or a newer
build wrote first is never replaced. An object change takes it for that alone,
in a store whose mark its instance has not seen: a fill takes it before it makes
its temp and lets it go, and a move takes it together with the stripes of its
keys, since a holder of stripes that asked for it later could wait on its own
instance. A move and a metadata change
read the object they change inside the lock, so what they read is what they
change. Locks are taken after the instance's own queue for the key and in this
order only: the key queue, the stripe locks, then the clock's lock. Two holders
therefore never wait on each other. Within one instance, the holders of one
stripe also wait in a queue of their own, so they never poll for a lock their
own instance holds.

**An object and a folder of one name.** A write of `a` and a call for `a/c` hold
the stripes of two keys, so neither waits for the other, and one can meet the
other between two of its steps. Each is told what it would have been told a
moment earlier or later.

- *The write of `a`* finds a folder at its path with no object in it and a file
  it cannot prove dead. It lets its stripe go, takes all sixteen as
  `deletePrefix` does, holding nothing while it waits, and is made once more.
  Then no commit, delete or move is in progress in any instance. An object under
  `a/` is a `KeyConflictError` that names it. One with the name of a metadata
  file is named only then: damaged metadata whose object is leaving looks like
  it. A metadata file with no object
  beside it is what a crash left, and goes. A file that is not cellar's is a
  `WriteError` that names it. One thing holds no stripe: the temp of a write that
  is still filling, whose name does not say which key it is for. That is a
  `WriteBusyError`: another try can succeed once that write has ended.
  The name of the metadata file of `a` can be a folder too, of objects under
  `a.meta.json/` in a store of 1.0.0; it is cleared by the same steps.
- *The call for `a/c`* finds that the folder it made is gone before anything was
  in it. When `a` is an object now, that is a `KeyConflictError` that names it;
  else the call makes the folder again and repeats the step, at most sixteen
  times. A stream that has begun is not taken a second time.
  What the system answers for a new name in a folder that is being removed
  differs. "Not found" (`ENOENT`; 2 and 3 on Windows) says it by itself. Two
  other answers have other meanings too, so they count only once the folder is
  seen to be missing, and are told to the caller at once when it is there:
  `EINVAL` on macOS and iOS, and access denied (5) on Windows.

  | System | Answer | Observed in a run | Documented |
  |---|---|---|---|
  | macOS | `ENOENT` | macOS 27.3, APFS | [open(2)](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/man/man2/open.2): "A component of the path name that must exist does not exist" |
  | macOS | `EINVAL` | macOS 27.3, APFS | nowhere: `open(2)`, `mkdir(2)` and `rename(2)` give it other causes or none |
  | iOS | both | iOS 27.2 on the simulator, whose file calls the Mac's kernel serves; not on a device | as macOS |
  | Linux | `ENOENT` | 6.8 in a container, overlay | [open(2)](https://man7.org/linux/man-pages/man2/open.2.html): "A directory component in path does not exist" |
  | Android | `ENOENT` | API 35 on the emulator (kernel 6.6), ext4; not on f2fs, not on a device | as Linux |
  | Windows | 3 | Windows 11, NTFS | no page for this case |
  | Windows | 2 | no, taken with 3 as the other "not found" | [DeleteFile](https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-deletefilew): a file that does not exist |
  | Windows | 5 | Windows 11, NTFS | [CreateFile](https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-createfilew), of a file that is pending deletion |

  "Not found" also counts with the folder there: another call can have made it
  again, and Linux marks a folder dead before it drops its name
  ([vfs_rmdir](https://github.com/torvalds/linux/blob/v6.6/fs/namei.c#L4181-L4219)),
  so a look in between still sees it.

  Windows has a third state between there and gone. A folder deleted without
  POSIX semantics keeps its name until the last handle of another program is
  closed ([RemoveDirectory](https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-removedirectoryw):
  "the directory is not removed until the last handle to the directory is
  closed"). Win32 answers 5 for it, as for a folder that denies access; the status
  of an NT open tells the two apart. Cellar takes it for gone and waits for the
  name, a second for each time it makes the folder or renames onto the name. A
  folder that Dart deletes on NTFS of Windows 11 is gone at once.
  Held by `test/platform/native/windows_pending_folder_battery.dart`.
- With no file locks a metadata file or a temp of another instance cannot be
  told from a leftover, nor can a temp whose owner's file is gone, so the write of `a` stays a plain `WriteError`, which
  says so: it is not known that a writer is at work.

Held by `test/platform/native/file_system_folder_conflict_battery.dart`,
`file_system_folder_race_battery.dart` and
`file_system_vanished_file_battery.dart`, and at random by
`test/stress/file_system_collision_battery.dart`.

**A write that meets another instance's prefix delete.** Within one instance a
buffered write holds its key's queue from its first step, so a prefix delete
waits for it. Between two instances only the stripe is shared, and a write takes
it after its body is in a temp. A `deletePrefix` of the other instance whose
prefix covers the key's folder and that runs while the body fills removes the
temp with the folder, on POSIX; the write then fails with `WriteError` and stores nothing. A streamed write
can fail so within one instance too. On Windows the open temp refuses the delete,
and the write commits after it.

**Key locks.** `capabilities.keyLocks` takes a hold on one key in one of two
spaces, `change` and `pins` (`lib/src/contract/key_locks.dart`). A hold is a lock
file of the reserved folder, `.cellar/locks/c0` to `cf` for the change space
and `p0` to `pf` for the pins, one of sixteen by `keyHash(key) & 15`, taken
through `FileSystemOs.lockFile(shared:)`: shared holds run together, an
exclusive one is alone. Two takes of one file in one instance also exclude
each other, by polling, so no queue of the instance serialises them. A take
that waits measures the same wait as a commit (`lockWait`); a take that does
not wait answers null when the file is held. Only the `LockBusy` of the wait
is busy: any other failure of a take is a `WriteError`. The commit's own
stripes `0` to `f` and `10` are not touched by key holds.

**A commit's lock never outlives the commit, except the owner lock.** It is taken
for the commit and released when the commit ends, on every way out. The owner
lock of an instance is held while the instance is open (see **Owners (native)**
under [The key rule](#the-key-rule)). iOS ends a suspended app that holds a
file lock on a file in a container that processes share, so a lock held for
longer than a commit would end the app. The file of a stripe, of the clock or of
a key lock is never deleted, not by `deletePrefix('')` nor by a sweep: a lock
file deleted while another instance holds it open would silently stop excluding
anyone. An owner file is deleted, by its owner at `dispose` and by a sweep that
finds the owner gone, and a sweep deletes it only while it holds the file's lock
(`FileSystemOs.deleteFreeLock`; Windows refuses to delete a file whose lock is
held, so there the sweep lets go first, and an owner that takes the lock in
between keeps its file). An owner makes its file and locks it in two
steps, so a sweep can still delete the file between them: once an owner holds
the lock it looks for the file's name, and makes the file again when the name is
gone. Android may delete the files of a cache folder one at a time, the oldest
first, and a bucket there has its lock files among them: two instances on such a
bucket are then not coordinated, and nothing reports it.

**A lock ends with its holder, and never before it.** An isolate can be killed
in the middle of a commit (a hot restart does it), and nothing in Dart runs in
it after that. On POSIX the lock's descriptor therefore belongs to a C stream
(`fdopen`), and a `NativeFinalizer` calls `fclose` on that stream when the
isolate ends. On Windows it calls `CloseHandle` on the lock's handle. The
finalizer is attached before the lock is asked for, and
detached after the lock is given up: a kill can land between any two calls, and
in the other order about one kill in ten, aimed at those calls, left a lock that
nothing closes.
A kill in the middle of the open can still leave the file open, with a lock that
nobody holds, and Windows then deletes neither that file nor its folder until
the process ends.

A finalizer can also run too early, when the program can no longer reach the
lock, so each holder keeps the lock where the program reads it again. The object
with the finalizer is the lock itself, or the open file that a lock of the commit
counter holds, never a token beside it. `StoreLock` is
`Finalizable`, so a local variable keeps its lock to the end of its block. A
commit reads its list of locks to release them. Two locks promise more than the
objects that lead to them, and stay in a top-level set until somebody releases
them (`keptUntilReleased`). An app may take a key lock and drop the `KeyLock`,
to keep the key for as long as it runs. It may also drop a store and use the
path of a handle, and a sweep removes that file once the owner's lock is free. A
store that is dropped without a `dispose` therefore keeps its owner's lock until
its isolate ends. The set holds the system's lock and not an object that leads
to it, because the compiler removes a field that the program never reads. Guard S5 checks the shape, and a compiled program that
collects garbage checks the result
(`test/platform/native/held_locks_battery.dart`).

**Known limit: a defect of the Dart VM before 3.15.** `NativeFinalizer.attach`
counts a new entry before it stores it. When a kill lands between the two, the
VM reads the empty entry while the isolate shuts down, and the process crashes
([dart-lang/sdk#64897](https://github.com/dart-lang/sdk/issues/64897), fixed in
the 3.15 beta, not in 3.14.5). A program that ends kills its other isolates in
the same way, and so does a hot restart by the source of Flutter's tool; we ran
the first and not the second. Under JIT, a loop that does nothing but attach and
detach crashed about once in 2,000 kills on Windows, 4,500 on macOS and 20,000 on
Linux, and once in 470,000 on an Android emulator. A store that writes all the
time did not crash in 190,000 kills on macOS.
Compiled programs did not crash in two million kills of the loop, but the author
of the issue reports the crash from production, when an app quits. cellar keeps the
finalizer: without it, 4,939 of 6,000 kills of that store left a lock behind.

So a test under JIT kills an isolate at rest alone, through
`test/harness/resting_isolate.dart`, and the kills at random moments are in a
compiled program, `test/harness/killed_locks.dart`.
`test/guards/isolate_kill_guard_test.dart` refuses a kill anywhere else.

**Where locks are not supported** (a network filesystem answers `EOPNOTSUPP` or
`ENOSYS`, or `ENOLCK` to every call), `lockFile` answers a handle that holds
nothing, `FileSystemOs.lockSupported` turns false, and the backend works as a
single instance does: the queue and the clock still run in the process. The first
commit tells the `onNotice` callback of the constructor once. This is decided
before the system has answered the instance's first lock, granted or held, and
never after. `ENOLCK` is also what a kernel answers that has no memory for a lock
record, which passes: a first lock that gets it is asked for again for up to one
second, also by a caller that does not wait, and only when every answer is
`ENOLCK` are there no locks. After the first answered lock an `ENOLCK` fails the
one call that got it, a write with `WriteError`, and a sweep that gets it leaves
the leftover it asked about. No write is refused because a filesystem has no
locks, but instances there are not coordinated with each other. An instance that
opens the store removes every write temp it finds, since it cannot tell a live
one, so a write of another instance that is under way can fail with a
`WriteError`. It stores nothing, and no stored object is touched. `Cellar(name:)` passes its own `onNotice` to every backend it
builds, and adds the bucket's name to each notice; a backend given to `Cellar.withBackends` keeps the one it was built
with. A network filesystem may also give locks of another
kind than `flock`'s. Linux emulates it over CIFS with byte-range locks on the
whole file, and there "any IO on a locked file will always fail with EACCES when
done from a separate file descriptor" (flock(2)): the commit counter is locked
and then read through a descriptor of its own, so a commit is expected to fail
on such a mount. Cellar is not tested on a network filesystem.
The browser has no lock files: `IndexedDbBackend` coordinates the tabs and
workers of one origin through Web Locks (**Two tabs on one store**), and a page
without them coordinates one instance only.

Held by `test/platform/native/file_system_two_instances_battery.dart` (two
backends on one fake disk, one held in the middle of its commit),
`file_system_lock_battery.dart` (the port, across isolates, a killed isolate and
a killed process), `held_locks_battery.dart` (no lock is let go early),
`windows_lock_battery.dart` (the lock of Windows against `dart:io`'s)
and `stress/file_system_soak_battery.dart` (two isolates, then two processes, on a real
folder).

### The commit counter

`.cellar/clock` is the bucket's commit counter. It is 16 bytes: the first eight
hold the store's epoch, which a build raises when it
changes what the format mark lets other builds do, and the second eight the number
of commits, each least significant byte first. A commit writes the epoch back as
it read it. Nothing in it is a time. A commit holds its stripes, takes
the counter's lock, reads the count, writes count plus one in place (one write at
offset 0, `FileSystemOs.overwriteFile`, never truncating the file), and releases the
lock, without a flush. A counter file that is missing or short counts zero.
Another instance asks through `commitToken()`, which answers the count less the
commits that instance made itself (see [Other writers](#other-writers)); an
answer that differs from its last one means another instance has written.

**Its lock file stays open, and no other does.** The counter is locked through a
`LockFile` (`FileSystemOs.openLockFile`), which a store opens at its first count
and closes in `dispose`; between two counts it holds no lock. A lock's calls run
on the caller's isolate, and they wait for nothing as long as nobody writes the
file. The counter is the one lock file whose content is written, at every
commit. Beside many large writes, macOS let the `open` and the `close` of it wait
for the disk, for up to 0.4 s, and an app drops frames meanwhile; the lock and
the unlock of an open file took 0.02 ms at the longest, and so did every call on
the stripes, whose content nobody writes, within a millisecond.

An open file is not its name. Another instance can find the counter gone and make
it again, and a lock on the old file then excludes nobody. So the order is lock,
look, trust (`StandingLockFile`, `os/lock_file.dart`): once the lock is granted
the store asks whether the open file is the one at the path. If it is another,
the lock is given up and the file is opened anew, at most sixteen times; the
counter is read only after a look has passed. Per system:

- Linux and Android: the text of the link `/proc/<pid>/fd/<n>`, which the kernel
  writes: the file's path now, with ` (deleted)` behind it once it has no name.
- macOS and iOS: the link count of `fstat`, zero for a deleted file, and the path
  of `fcntl(F_GETPATH)`. The path alone would not do: of a deleted file it is
  still the old one, which the new file has by now.
- Then `dart:io` compares that path with the counter's
  (`FileSystemEntity.identical`), on a thread of its own, since a look at a file
  can wait for the disk.
- Where a step has no answer, the store opens the file for each lock, as every
  other lock does. So does Windows, where the measurement showed nothing to win.

`test/platform/native/lock_file_battery.dart` holds it.

The clock file is read once for each permission and once for each tick. A
permission is asked by a commit under its stripes, by a fill before it makes
its temp, by a sweep at its start, by a read that is about to answer "not
found" or "corrupted", and by a listing at the end of each page. A tick is
made by a change that counts as a commit.

Counted, one each: a write, an overwrite, a copy, a delete of an object that
exists, a metadata change, a move, a `deletePrefix`, a clear of the bucket and
each change of a volume. Not counted: a read, `head`, a listing, a delete of a
missing key, and a write that fails before its commit.

**One clock seam.** Every wall-clock and elapsed-time read in `lib/src` goes
through `lib/src/foundation/clock.dart` (`Clock.now`, `Clock.monotonic`); the
native operating system seam reads it through `now()` and `monotonic()`, and the
web backend takes a `Clock` when it is built.
`test/guards/clock_guard_test.dart` refuses `DateTime.now` and `Stopwatch(`
anywhere else but in the elapsed-time seam behind it. The wall clock gives the
dates that are stored: `writtenAt` and `putAt` on the web, and `writtenAt` and
the time in a generation's token in a part store. The lifecycle reads it for the
time it believes and for the order of a size pass. A sweep reads no clock: it is
given `deletionNow`, and its age rules are under **Owners (native)** in [The key
rule](#the-key-rule). A temp's name is its owner's random id and a counter, and
a tombstone's is random (`randomHex16`), so no clock reading can repeat one.
Nothing reads the device's clock to decide what an object is. A body is given
the device's time at its write and keeps it, except where a commit moves it off
a tie with the body it replaces (see [The filesystem
sidecar](#the-filesystem-sidecar)); a sidecar's time is part of no identity but
the weak etag. Identity is the `rev` in the sidecar (see [Etags and
conditions](#etags-and-conditions)).

Held by `test/platform/native/file_system_clock_battery.dart` (the counter, its
shape and the count of each call), `file_system_two_instances_battery.dart` (the
count with no file locks) and, for two processes, `stress/file_system_soak_battery.dart`.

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
0.1 to 0.7 ms more at the median: the lock files and the clock's read and write.

### Etags and conditions

Read-then-write logic needs "write only if nobody changed it since I looked".
`ObjectInfo.etag` is an opaque string that names one state of an object, and
`ifAbsent` and `ifMatch` on a write, `ifMatch` on a delete and on a metadata
change make the change conditional on it. A condition that does not hold throws
`PreconditionFailedError` (`key`, `expected`, `actual`) and changes nothing: no
body, no sidecar, no commit counted, no change in a stored-bytes report, nothing
announced, and the write's temps are removed. A condition is checked before
anything else, so `ifMatch` on a key that holds no object is
`PreconditionFailedError` with `actual: null` on `delete` and `replaceMetadata`
too, never `ObjectNotFoundError`.

**The etag.** Every commit of a body or of metadata writes the sidecar with a new `rev`, an opaque token of 128 random bits written as `r` and 32 lowercase hex digits. The filesystem and IndexedDB make it with `newRev()` in `lib/src/foundation/rev.dart`; the part store writes `r` and 24 digits, 93 random bits. An object's etag is its `rev` when its sidecar describes the body as it is on the disk, that is the sidecar recorded the same size and time. Otherwise the etag is the weak form: the body's time, the sidecar's time (0 for none) and the size, each in base 36, joined by `-`. The weak form is the quick check's hole: a body replaced from outside with the same size and time keeps it. An object written by 1.0.0 has it until its next write. An etag is compared for equality only.

**Times.** A body is given the device's time at the write. A move keeps the body's time, and a commit moves a time only off a tie (see [The filesystem sidecar](#the-filesystem-sidecar)). `lastModified` is that device time, a label; `agedFrom` is cellar's own age stamp, written at a write or a pass and kept in the sidecar, and every age rule counts from it ([The facade](#the-facade)); no order of times decides what an object is: a body's time is only compared for equality with the one its sidecar names.

**Every object has a sidecar.** A write with no metadata writes a sidecar too, holding its `rev`. A clear of metadata writes a sidecar with a new `rev` and never removes one. A failed write may leave the sidecar it committed, which names the old object as its `previous`.

**Reads.** `list` reads each object's sidecar once, since its metadata and etag come from it. A sidecar whose `rev` describes the body is read with no `statFile` of its own: a page of 10 with information makes `statFile` 10, `readFilePrefix` 10 and one `readFile` of the commit counter. `listPage` with no information reads no sidecar. It stats each body it returns, and its folder read holds the sidecars as well, so the folder read is twice the names. On 100 objects one such page makes `folderExists` 1, `listFolder` 1, `statFile` 100 and one `readFile` of the commit counter. Measured on one Mac with an earlier listing, which also took each sidecar's `statFile`, and 3,000 objects, each with the sidecar the design writes beside it: a walk with no information at a page of 1,000 took a median of 49 ms and at 256 took 121 ms; a walk with information at 1,000 took 142 ms, and `Cellar.list` took 155 ms. A resumed page re-lists the folder its cursor is in, which is why the page size matters. The sidecar read per object is the floor of a walk with information, about 120 ms of the 142.

**A clear and a move write a new rev.** A clear of metadata gives the object a new
rev, so the etag it had before the set does not come back, and neither does the
etag the set gave it. A move writes the destination's sidecar with a new rev, so a
key that a move lands on never has an etag another state of that key had. The
body keeps its time through a move.

**The etag contract.** Within one key, two different states never share a rev:
a rev is random and drawn for each commit. The weak time form is the one
etag that can repeat: a body replaced from outside with the same size and time
keeps it, and that is the quick check's hole. An etag may also change without a
write: a restore onto another disk, or a disk that rounds times later. Nothing is
promised across keys. The commit counter is not part of any etag, so a lost or
set-back counter file changes no etag and gives no key a repeat.

**Where the check runs.** Inside the stripe lock of the key, before the clock is
touched: in the commit of a write, and in the locked body of `delete` and
`replaceMetadata`. Every instance on the machine takes that lock, so the check is
exact against every isolate and process that uses the folder. A write also
checks once before it fills, outside the lock, so a caller does not stream a
gigabyte to learn that its condition already fails; that check decides
nothing, and the one under the lock is the one that counts. A bucket whose
folder is missing holds no object: `ifAbsent` writes, `ifMatch` fails with
`actual: null`. `copy` and `move` take no condition.

**In IndexedDB and the part-store engine.** The raw IndexedDB store gives
every record a field `rev`: the letter `r` and 32 lowercase hex digits (128
bits) from the same `newRev()` the filesystem backend uses, new on every put
and every metadata change. It is the record's etag, so two instances need no
shared counter and two puts never give one etag. A record written by 1.0.0 has
no `rev`: its etag is `t` and its `writtenAt` in milliseconds (the raw store
answers that time form for an object with no `rev`), and the next put gives it
an `r` etag, so a store written before etags stays readable and takes an
`ifMatch` of what `head` showed. A `PartStoreBackend` record carries its own
`rev` field (a part-store mark or record above this build's version is
`IncompatibleStoreError`). The raw store checks a condition inside the
transaction of the change: a `get` of the key, then the put, the delete or
the metadata change from its answer. An unconditional write reads the row too,
and replaces what it finds. A volume is no object, so `head` of its key answers
null and `delete` with `ifMatch` on a key that is only a volume fails with
`actual: null`. A `listPage` entry carries no etag; with `withInfo` its `info`
carries the object's etag, as `head` answers it.

Changes of one key are serialised by the instance's key queue, and IndexedDB
transactions over overlapping stores run one at a time across every connection
and tab of the origin. A write puts the parts of a fresh generation under that
generation's exclusive Web Lock, then commits the record naming it in one
transaction; the commit reads the record and checks the caller's condition in
that same transaction, so no other change of the key lands between the check
and the write. A streamed write checks the caller's condition once before the
fill (a `head`, which decides nothing), so it fails early, and the commit
checks it again. `replaceMetadata` reads and writes the record in one
transaction; `copy` writes a new generation and commits its record, and `move`
commits the source's and destination's records in one transaction.

**Two tabs on one store.** What a tab keeps in its own memory knows nothing of
another tab, so the layer asks Web Locks, shared by every window and worker of
the origin (`lib/src/backends/indexed_db/browser/web_locks_coordination.dart`):

- `cellar k <db> change|pins <key>`, the key lock of `keyLocks`, one per key and
  space, both names encoded with Dart's `Uri.encodeComponent`. A take that waits
  gives up after 30 seconds (`keyLockWait`) with a `WriteBusyError`; a take that
  does not wait asks with `ifAvailable`.
- `cellar-gen:<db>:<lease>`, the generation lock. A writer holds its fresh
  generation exclusive from before its first part until its record commit or
  discard; a reader or a materialized handle holds the generation shared while
  it reads its parts; and the sweep takes a generation exclusive with
  `ifAvailable` to delete parts no record names. A generation any reader or
  writer holds is left alone, and its parts go when a later sweep finds it free.
  A commit does not trust the lock alone. The commit of a write, a copy or a
  move counts the parts of its new generation in its own transaction. When
  there are fewer than the record says, it fails with `WriteError` and changes
  nothing (`partsKept`). Held by `test/platform/web/indexed_db_commit_proof_battery.dart`.
- `cellar h <db> <instance>`, the handle lock. A backend object holds it
  exclusively from before its first materialized file is made until its last
  handle is released, so a sweep that is granted it knows the instance is gone.
  `<instance>` is 16 hex digits drawn once per backend object.
- `cellar c <db> <database>`, the copy lock. A volume copy holds it
  exclusively from before its tombstone is put until after its commit; a sweep
  asks for it without waiting, and a free lock means the copy died.
- `cellar held <db>`, the blocked-open lock. A tab whose open of the database was blocked by an older tab holds it until its request ends; a request queued behind it asks for it to learn that an older tab holds the database (`heldLockName`, `indexed_db_opening.dart`).

The exclusive cleanup request is only ever tried, never queued: a waiting
exclusive request would hold back every shared request made after it, so a
reader starting after a blocked cleanup would wait behind a reader that never
ends. A cleanup that cannot get its lock goes on without removing anything.
The same name from the same window conflicts as it does from another tab, so
one tab's layers see each other the same way. Names encode their parts with
`Uri.encodeComponent`, so the spaces split a name one way. A hold is the
promise a lock request's callback returns, and only the release function
settles it: the browser releases it by itself when the page unloads or the
worker ends, and the layer releases it in a `finally` on every path.

**Generations are random**: a fresh generation is 16 lower-case hex digits from
`Random.secure`. A write fills the parts of a fresh generation, one part per
transaction, under that generation's exclusive lock, and its last transaction
puts the record naming it. A copy and a move fill the parts of the destination
under their own generation; a move then writes the destination record and
deletes the source record in one transaction. The record's `generation` and
`lease` name the generation. No reader can see a mix of two generations, because
the record is what names one and it lands last.

**Nothing idle keeps a program alive.** A program that ends its work without a
`dispose` ends: the lifecycle runner arms a timer only when a bucket has rules,
and the helper isolate of the native calls holds the process only while a call
waits for its answer, and stops when the isolate that started it is gone. A
bucket with no rules is swept at its opening and, an hour or more later, beside
its next use. Held by "a program that never disposes its Cellar ends"
(`test/platform/native/native_io_battery.dart`).

**The sweep** (`capabilities.leftovers`, a `LeftoverSweeper`) removes what no
commit will: the parts of a generation no record names (a tab that died
mid-write), tombstones of deleted or copied volume databases, and handles
folders of instances whose handle lock is free. It reads the records and the
parts' keys, and deletes a generation's parts only under that generation's
exclusive lock taken with `ifAvailable`; a generation a reader, a handle or a
writer holds stays and a later sweep removes it. On a volume tombstone it
removes the database or folder the tombstone names and then the tombstone; a
copy's tombstone waits while its copy lock is held. A bucket's opening sweep
starts without holding the open.

**Without Web Locks** (a page that is not a secure context, or an old browser)
`IndexedDbBackend` coordinates one instance and nothing else, and tells
`onNotice` once that two tabs on that store are not coordinated. The generation
sweep walks and deletes nothing. A change of this page that un-names a
generation removes its parts in the same transaction, or, when the page still
reads it, at the release of the last read. A part that no record ever named may
be another tab's unfinished write, and stays. A
copy's tombstone is left alone until it is a day old, and a second tab's
writer or reader is not seen.

A second tab can therefore delete the parts that a read here still needs.
Safari keeps a stored Blob as a file and finds it by name, a delete removes the
file, and the next Blob that is stored can take the name: the reader's Blob
then gives the bytes of another object, with no error. So on such a page the
bytes wanted from a part are read first, all of them, and then its row is
looked for. Only when the row is still there are they handed out, or stored by
a `copy` (`ObjectVersion.part`); a stream gives whole parts there. A row's key
holds the generation, which is never used twice. A `readStream`, `read`,
`readRange`, `copy` or `verify` that finds the row gone ends with `ReadError`.
That is one small database read for each part. With Web Locks there is none,
since the shared generation lock keeps the rows. Held by
`test/platform/web/indexed_db_repointed_blobs_battery.dart`.

`materialize` has no such guard there. Its `blob:` URL is read by the browser,
later and as often as the page likes, so cellar cannot look after each read. On
a page with no Web Locks a handle of an object that is not encrypted is good
until another tab replaces or deletes the object. After that a read of it may
fail and, in Safari, may give the bytes of another object. A handle of an
encrypted object is a Blob of its own in memory and is not affected.

**The limit.** A generation held by another tab's reader or handle stays until
that tab lets go and a later sweep runs. A tab that is discarded without
unloading keeps its locks until the browser drops it.

**A backend without conditions** (`capabilities.conditions` false: a backend of
your own, the in-memory test backing built without them, and a
`PartStoreBackend` over a store without them) returns null etags and throws
`CapabilityMissingError` for `conditions` for a call that carries a condition,
before it changes anything. It never performs the call without the condition. The
encryption layer and `ForwardingBackend` pass conditions and etags through
untouched and answer their inner backend's `conditions`; a streamed encrypted
write is one commit of the inner backend, so the condition is on it and the
etag read afterwards is the one the write made. Keep one instance at a time on
such a store: when another one replaces an object right between the last look and
the change, a move deletes a write it did not see, and a metadata change in a
bucket with encryption writes the record of the first object over the second,
whose content nobody can open then. A replacement at any earlier moment is seen
(`isSameVersion`, held by `test/batteries/etagless_judgment_battery.dart`).

**`patchMetadata`** is a read and a conditional write where the backend has
conditions: it reads the object, builds the merged metadata and writes it with
`ifMatch` of the etag it read; when that fails it reads again, at most 16
times, then throws a `WriteBusyError` that says the object kept changing. Two
patches of different names started together both land. With `ifMatch` it makes
one attempt. Where the backend has no conditions it is the read and the write it
was, and two patches at once can lose one.

**The cost,** measured on 2026-12-05 on one Mac, against the version before (the
commit lock and the clock), on a real temp folder with the machine busy (load
average 4 to 8). `list('')` of a bucket of 20,000 objects of 1 KiB, half with
metadata: ten rounds, each the median of three listings, parent and new
alternating; the lowest round was 610 ms before and 617 ms now (+1%), the median
of the ten rounds 658 ms before and 673 ms now (+2%). That listing took each
sidecar's `statFile` in place of a check that it exists; the listing now reads a
sidecar with no `statFile` when its `rev` describes the body. `head` of one
object, 5,000 times: median 20 to 24 µs before, 21 to 30 µs now. Writes of 1
KiB, 5,000 times: the unconditional write took a median of 831 and 933 µs before
and 1,012 µs now in the quieter run, a difference about as large as the one
between the two runs of the version before, and a `head` followed by a write
with `ifMatch` took a median of 1,187 µs and a 95th percentile of 2,369 µs,
against 894 µs and 1,380 µs for a `head` and a plain write before. A run made
while the load doubled gave medians of 21 µs, 2,470 µs and 1,247 µs and is no
measure of either version.

Held by the conditions laws in `lib/src/testing/conditions/` (every stack: the
cases on one that checks conditions, the refusal on one that does not),
`platform/native/file_system_conditions_battery.dart` (two instances with one
held in its commit, a failed condition against the clock and the reports, a
thousand rounds with a frozen clock, a model of etags over 2,000 steps,
`patchMetadata`), the conditional groups of `file_system_kill_battery.dart` and
the counter tests of `stress/file_system_soak_battery.dart` (two processes and
two isolates adding one to one object 500 times each).

### The key rule

Two rules say which keys a write accepts. Both give the same answer on every
platform, because an app built in a browser must not fail on a phone.

**Names cellar keeps.** On the filesystem an object `x` has its metadata file
`x.meta.json` beside it, a write fills `.cellar_write.<hex>` in the same folder
and renames it over `x`, and a Windows delete renames `x` to
`.cellar_tombstone.<hex>`; in a store of 1.0.0 the last two have the name of `x`
in front. A key `x.meta.json` would be overwritten by the metadata file of `x`,
and a key that is a write temp's name would be renamed away. Every call that
would create a key throws `InvalidKeyError` naming the segment when any segment
ends in `.meta.json` or contains `.cellar_write.` or `.cellar_tombstone.`: a
write, the destination of a copy or a move, the prefix operations and
`volumes.create`. `StorageScope.checkCreatable` makes the check for the facade,
and each backend makes it again (`validateNewBackendKey` in
`lib/src/rules/key_validation.dart`, reached through `StorePaths.newFile` on the
filesystem), which lets a key that starts with a dot pass, since the layers
above a backend read and write the bucket's own records there. The three
strings are declared in `lib/src/rules/reserved_key_names.dart`; the "frozen
strings" test pins their text. Held by
`test/batteries/key_namespace_battery.dart`.

**Objects 1.0.0 stored under such names.** A store of 1.0.0 can hold an object
under one of these keys. It is read, listed, deleted, and copied or moved away
like any other, on every backend. On the filesystem `OwnFiles` tells it from
cellar's own file:

- a write temp has the marker and then 13, 16 or 32 hex digits at the end of its
  name. A tombstone is the marker and 16 digits and nothing else, or a name, the
  marker and 13 digits (`isTempName`). Any other name with a marker is an
  object's. A write temp of 1.0.0 carries the key in its name. The sweep removes
  such a temp, since its object is whole or absent; on Windows only when an
  object is at the key, since the temp can be the only copy there
  (`olderWriteDeletedFirst`). A temp that stays is told of
  at each open;
- `x.meta.json` is the metadata of `x` while an object `x` is beside it, and every
  call refuses that key with `InvalidKeyError`. With no `x`, it is an object,
  unless its content is what cellar writes in such a file and it has no metadata
  file of its own. Then it cannot be told from the metadata file that a cut
  delete leaves in a store of 1.0.0: every call refuses the key, and the open
  sweep removes the file. The sweep tells `onNotice` how many files of 1.0.0's
  shape it removed. It takes more than one look to tell, and a listing or a read
  holds no lock, so a file that goes between two looks is a third answer: it is
  nobody's, a listing leaves it out, and its key is missing (`OwnFiles.whose`).
  Damaged metadata of `x` is not what cellar writes, so once `x` is gone the
  file is taken for an object: for good when a crash cut the delete or the move
  of `x` before it took the file, or a power cut came just after a move at
  `relaxed`, and by a listing or a read that comes between those two steps. A
  `strict` call that has returned leaves no such file: a delete flushes the
  folder after it took the file, and a move does when
  the file is not what cellar writes;
- a write of `x` while the object `x.meta.json`, or an object below a folder of
  that name, stands throws `KeyConflictError`: the metadata of `x` needs the name.

A last segment with a dot before `.meta.json`, or one whose encoded name has 246 to
255 characters, gets another name from the names rung than its own key gives, and
is not found. Held by
`test/platform/native/old_states_battery.dart`, whose stores real 1.0.0 wrote.

A family of names belongs to cellar's layers: a backend key whose last segment
begins with `.cellar-` (`isStateKey`), under any prefix. This build writes two:
`.cellar-state`, the record a bucket's runner keeps (see the lifecycle
section), and `.cellar-state-encrypted`, the encryption layer's mark. No
segment may start with a dot, so every call refuses such a key with
`InvalidKeyError`. The scope and the encryption layer hide the whole family,
also a record this build does not know. Held by
`test/batteries/state_scope_battery.dart` and, for each call below,
`test/batteries/own_records_battery.dart`.

| Call | What it does with such a record |
|---|---|
| a listing, a walk, `storedBytes`, a stored-bytes report | leaves it out |
| a lifecycle pass, `shrinkTo` | never counts it and never evicts it |
| `copyPrefix`, `movePrefix`, `moveBucket` | leaves it at its source, byte for byte, and moves the objects |
| `deletePrefix` | removes it with the objects when the prefix covers its key |
| `clearBucket`, `clearOnOpen` | removes it; the encryption layer writes its own mark again |
| a call with such a key, a volume call included | `InvalidKeyError` |
| the drain of a 1.0.0 layout | moves it as it moves an object, and it stays hidden |

Only the last segment is asked, and it always comes from a key the grammar
checked, so no `keyPrefix` can make an object look like a record. On the
filesystem a record at the root of a bucket whose key is a safe file name
(`.cellar-` and small letters, digits and single hyphens) is a file of that
name; any other is escaped as a key is.

One more name belongs to cellar on the filesystem: the folder `.cellar` at the
root of a bucket, which holds the lock files and the clock (**The commit
lock**), the volumes, their staging, the trash, and the handles of
`materialize`. No key can lie in it, for the same reason, and no walk, listing,
count, sweep or empty-folder removal reaches it; `deletePrefix('')` leaves it
and its files in place. Held by
`test/platform/native/file_system_reserved_folder_battery.dart`.

**A sweep touches only names of the format.** A file manager's `.DS_Store`, or a
file of an application, can lie in `.cellar`. Each sweep of a folder there lists
it through `LeftoverSweep._ownEntries`, which asks the file-system spec about
every name and passes over one that no rule lists: it is not deleted, not
renamed, and nobody is told, since nobody has to act on it. A tombstone is asked
the same way, by its whole name, and a file inside an engine's folder never is
one. A sweep that skips the question fails: the checked port
(`SpecCheckedFileSystemOs`), in every build, refuses to delete an unlisted name in
`.cellar`. Only a clear of the whole bucket takes strangers away. Held by
`test/platform/native/file_system_own_folders_battery.dart`, which reads the
folders from the spec and plants strangers in each.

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
  an object. When the rename onto the key fails and the key's path is a folder,
  the conflict is an object below it; a folder with no object below it (empty
  folders left by deleted objects) is removed and the rename goes once more,
  unless a file that is not an object keeps it from being removed, in which case
  the write fails as a `WriteError` whose cause names that file. Only two kinds
  of file that are not objects are cleared, and only on this failure path: a
  write temp, and a metadata file with no object beside it. A write temp is dead
  when its owner's file lock is free (see the owners paragraph below); where the
  system has no file locks the opening step removes it, and nothing else does. A
  metadata file is dead when the stripe lock of its key is free and it still has
  no object beside it: every commit and every delete of the key holds that lock
  while it moves the two. An age decides for one leftover alone, one that
  names an owner whose owner file is missing (see the owners paragraph below). Cellar removes a file only when
  it can tell the file is its own, since a store of 1.0.0 can hold a caller's
  object under a key that looks like one of cellar's files. A write temp is one
  when its name has the shape of one (**Objects 1.0.0 stored under such names**,
  above). A metadata file is one when its whole content is a sidecar as cellar
  writes one (`Sidecar.isWrittenByCellar`, stricter than the reader
  `Sidecar.parse`), so it is read only when it has no object beside it. Anything
  else, with the same marker or ending, is kept and stops the write with an
  error that names it. The limit: a caller's 1.0.0 object under such a key whose
  content is, byte for byte, the shape of cellar's own metadata file cannot be
  told apart, and is treated as cellar's. A file whose lock is held belongs to
  an operation in flight: the write waits for it and is made again (**An object
  and a folder of one name** under [The commit lock](#the-commit-lock)). A crash
  between the two deletes of a `delete`, or between a move's
  rename and its last delete, can leave such a metadata file, and a dead process
  leaves its temp; without this, the key would stay blocked for ever. The sweep
  removes such a metadata file and such a write temp by the same rule, and never
  touches a metadata file whose object is there. A write that fails this way
  removes its temp and the metadata file it had just added. Held by
  `platform/native/file_system_leftover_battery.dart` and
  `platform/native/file_system_foreign_files_battery.dart`.
- **Owners (native).** Each backend object has an owner: 16 lower-case hex
  digits drawn once. Its file, `.cellar/owners/<id>`, is created and locked at
  the object's first operation that leaves a write temp, a staging folder or a
  handle folder, and the lock is held for life; `dispose` removes the file and
  gives the lock up. Each such leftover carries its owner's id in its name. A
  sweep removes another owner's leftover only when that owner's lock is free,
  and never its own while the object lives. A leftover whose owner file is
  missing goes once it has not changed for 24 hours, and only in a sweep that
  was given a time. Where the system has no file locks an owner cannot be told
  gone and no age is read: the opening step removes the leftovers of every
  other instance, and a later sweep none. Held by
  `platform/native/file_system_liveness_battery.dart` and
  `platform/native/file_system_handle_battery.dart`.
- `IndexedDbBackend` checks a condition and the key rule inside the commit
  transaction: it reads the key's record first, refuses a key whose ancestor
  is an object or that has an object under it, and puts or deletes from that
  answer, so nothing lands between the check and the change. A streamed write
  also checks the key rule once before its first part, so it fails early, and
  the commit's check is the one that counts.
- The IndexedDB registry checks in the transaction that registers a database
  file. `PartStoreBackend` uses its store's conditional write and delete when
  `conditions` is true; a store without conditions is refused by the scope
  before it writes. `InMemoryBackend` and the other test backends check
  themselves.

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
the same calls to the disk as before. `PartStoreBackend` relies on its store's
conditional write and delete for a condition; a streamed write checks the key
rule once before its first part.

The limits: two writers at once can still create such a pair, since the two keys
are different keys and take different locks, and the operating system then
refuses the second on the filesystem,
as a `WriteError`. Looking for an object under a key steps a key cursor over
the keys under `<key>/` until it meets an object record: with nothing under the
key it takes no step, and with an object under it the steps are the keys that
sort before that object's record, one at a time.
That is the cost of refusing a write, and a write that is not refused pays it
only when something lies under its key.

### The filesystem listing

`walk` is the one walk, with or without `withInfo`, which lists a folder at a
time and never recursively. Within a folder it sorts the entry names by code
unit, a folder by its name with `/` added, and enters a folder where its name
falls. That makes this backend's order the key order by code unit. A stack's
order is still only the store's own: `walk` and `listPage` promise nothing more,
and `after` is a key, which resumes after that key's place whether or not the
key still exists. A key may not be both a file and a folder (see [The key
rule](#the-key-rule)), so the walk never meets one name twice. It skips
sidecars, write temps and tombstones.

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
- **With information.** The metadata of 32 objects is read at a time, as the
  walk goes (each read holds at most one open file, so 32
  stays far below the descriptor limit of every platform) instead of one
  after another.

Held by `platform/native/file_system_list_page_battery.dart`, which counts the
calls the backend makes through the `FileSystemOs` port.

### The IndexedDB write transaction

A request's `success` event does not mean its transaction will commit: the
transaction can still fail after it, and the IndexedDB standard says to listen
for the transaction's `complete` event instead. So every write of the raw
IndexedDB backend (`write`, `delete`, `deletePrefix`, `copy`, `replaceMetadata`
and the volume registry's writes) goes through one helper, `write` in
`idb_transactions.dart`, which commits through `commit` in `idb_requests.dart`,
and no write reaches the request-level read helper, `readRequest`. The records a
volume copy writes into the destination database use the same transaction code,
with the destination key in their errors. A change of a volume's place is a
counted commit; a write that only puts or removes a tombstone is not.

- **One transaction per commit.** The helper opens one read-write transaction
  over the stores the commit needs and completes its future on the transaction's
  `complete`. `replaceMetadata` reads and writes inside that transaction, so no
  other write can land between the two. A write and a `copy` first put the parts
  of a new generation in transactions of their own, and then commit the record
  in one. `deletePrefix` deletes the key range with one request.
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
  failure is forgotten when a write commits. A connection whose `close` event
  came is opened again by the next call; a connection that the browser closed
  without that event is not. Held by the "an InvalidStateError after an earlier
  failed write" group of `test/platform/web/indexed_db_commit_battery.dart`.
- **A callback cannot strand its call.** A throw inside the handler of a
  request or a transaction escapes into the page, and the future of the
  call that waits on it never completes. So a handler that settles a call and
  can throw is built by one helper, `guarded` (`idb_requests.dart`), or catches
  its own throw. `guarded` completes the call's future with the error:
  a `StorageError` or `StateError` as it is, anything else as a
  `ReadError` or `WriteError` by the path the call is on; a handler of an
  upgrade also aborts its transaction, so a half-built schema never
  commits. The 1.0.0 reader's own walks go through one helper, `eachRecord`,
  whose step error is the walk's error. The connection's `onversionchange` and
  `onclose` and an open's `onblocked` have no future to settle. Held by the "a
  callback that throws settles its call" group of
  `test/platform/web/indexed_db_commit_battery.dart`.
- **The level.** The transaction is opened with the bucket's `Durability`
  as its `durability` option (see **Durability mechanics**).

What the battery does not prove: a real quota abort in a real commit. Its
cases make the browser abort a transaction after its last request succeeded
or throw from `put`, which proves the waiting and the mapping.
`navigator.storage.estimate()` is not used: its number is only a hint. A
browser may also evict an origin's data whatever the level.

### The part-store kit

A store that caps the size of one value keeps objects of any size by
implementing `PartStore` (`lib/src/backends/part_store/part_store.dart`): a
record space and a part space, `maxValueBytes` naming the largest value one
put may carry, and `capabilities`, a `PartStoreCapabilities`: `conditions`
says whether the record space checks `ifMatch` and
`ifAbsent` in its own write and delete, and `holds` is a `PartHolds`, or null,
when instances on the store must see each other's readers and fillers. A
record is read, conditionally written and conditionally deleted by its key
(`PartRecord`, `listRecords` by key page); a part is put and read by generation
and index, whole or a range of it, and the parts of a generation are deleted
together (`putPart`, `readPart`, `deleteParts`, `listGenerations` by page). `PartStoreBackend` (`lib/src/backends/part_store/part_store_backend.dart`)
turns one into a whole `StorageBackend`.

Each object is one record in the record space and the parts of one generation in
the part space. A generation's token is 32 lower-case hex digits: the first 12
are the time of the write in milliseconds, and the rest are random. The record
is a JSON map of named fields (F1): `v` (the record's format version,
`partStoreFormatVersion`), `rev`, `generation`, `partCount`, `partSize`, `size`,
`contentType`, `metadata`, `writtenAt`, `agedFrom`, `crc32` when the engine
keeps a checksum, and `shared` once a move has marked it. A field a later build
adds is kept through a rewrite (F3). The store's format mark is the reserved
record `.cellar/format`, a map named by
`lib/src/format/specs/part_store/format_1_0.dart`; a differently keyed
or unreadable mark is `CorruptedRecordError`, a mark above this build's
version refuses the store with `IncompatibleStoreError` and changes nothing;
`deletePrefix('')` leaves the mark, and so does `clear()`
(`capabilities.clearer`), which removes every other record and every part that no
write is filling and no read holds.

- **A write** puts the parts of a fresh generation, then commits the record
  naming it in one conditional write. Before any part is put,
  `PartRecords.checkProjectedRecord` refuses metadata whose
  largest record, with `partRecordHeadroom` (256 bytes) for the fields of a
  later version, would not fit `maxValueBytes` (`WriteError` naming the key),
  so a store never fills with parts of an object that could not commit. A
  store can fail a record write that took effect (a lost answer, or its own
  retry that met its first attempt), so a failed write reads the record again.
  When the record names the write's generation, the write has landed. When the
  key is unchanged, the parts it put are removed. When neither can be told, they
  are left to the sweep. A failed move, metadata change and delete are read
  again the same way. Held by `test/batteries/part_store_faults_battery.dart`.
- **A replace, a metadata change and a delete** change only the record; the
  parts of the generation it named are removed afterwards, or by the sweep. A
  `move` marks the source's record `shared`, since two records are about to name
  its parts, writes the destination's record, deletes the source's and copies no
  part; a `copy` reads the parts and writes them under a new generation
  with a new record. A record whose `v` is above this build's version is
  refused with `IncompatibleStoreError` naming its key.
- **Holds.** A reader holds its generation shared until it has read its
  parts; a writer holds the generation it fills exclusively; the sweep takes a
  generation exclusively only when it is free (`PartHolds`, which answers a
  `PartHold` with its `release`). A store can offer no holds, and one instance's
  own queue then still serialises its calls. `IndexedDbBackend` is no part store
  and keeps the same rule with Web Locks of its own (see [Etags and
  conditions](#etags-and-conditions)). A delete, a prefix delete or a clear
  under a fill removes the record and leaves the fill its parts; the fill then
  commits as a write after the delete does, and with `ifMatch` it fails with
  `PreconditionFailedError`.
- **The proof before a commit.** Over a store without holds, one instance's clear
  or sweep can take the parts another is filling. So there a write of more than
  one part reads one byte of its first part just before it writes the record, and
  fails with `WriteError` when that part is gone: a removal takes every part of a
  generation. The time from that read to the record write stays open, since a
  part store has no transaction over the two. Held by
  `test/batteries/part_store_faults_battery.dart`.
- **The sweep** (`capabilities.leftovers`) walks `listGenerations` in pages,
  skips a generation that a record names or that a reader or a writer holds,
  holds the rest exclusively, reads the records again, and deletes the parts of
  each one that still has no record in one call. Over a store without holds it
  removes only a generation whose token is more than 24 hours old, and none when
  it was given no time, since another instance may still be filling it. A clear
  ends with the same pass, and there no age is asked.
- **Checksums.** With `checksum: true` each record keeps the CRC-32 of its
  bytes (`crc32`, eight lower-case hex digits); `verify` walks the parts and
  compares it; `verifyReads` checks every whole and streamed read. A record
  without `crc32` reads unchecked (`VerifyOutcome.noChecksum`).
- **Age stamps** are the record's `agedFrom`: `stamp` rewrites the record with
  it, keeping `rev`, `writtenAt` and every other field, when the store's
  conditions are on (`capabilities.ageStamps` is null otherwise).

The 1.0.0 chunk layout lives in the retired chunk owner
`lib/src/decorators/chunked_upgrade/`: the public decorator
`ChunkedBackendUpgrade` (`chunked_backend_upgrade.dart`) is the engine, the
ladder is `chunked_ladder.dart`, the seam is `chunked_old_objects.dart`, and
the frozen reader is `from_1/chunked_from_1_reader.dart`. A hand-built 1.0.0
stack over any backing has `K__manifest` and `K__g<G>__c<i>` records; the
reader reads them through `oldStore`, the engine writes each object through
`current`, the current write path, and the old records are removed by exact
key. Held by `test/batteries/part_store_battery.dart` (every law of the
engine, the capped fake that refuses a value above N bytes, and F3/F4) and
`test/platform/native/chunk_upgrade_battery.dart` (the 1.0.0 fixtures, the
reader, a fault at every write, a fresh store runs no reader).

In a 1.0.0 manifest a caller's metadata can stand in place of the layer's own
names, so an old object is judged by its chunks. It is damaged when a counted
chunk is missing, when one before the last is not as long as the first, or when
the last is empty or longer than the first, unless the chunks add up to the
stated size. Every read refuses such an object, and the drain leaves it where it
is and counts it among those that could not be moved. A stated size that
disagrees with whole chunks is taken for the caller's: whole reads and ranges go
by the bytes the chunks hold, `head` and listings give the stated size until the
move, and the moved object has its true one. So bytes lost from the last chunk
are not seen. A chunk after the counted ones, where
the counted ones do not add up to the stated size, says that the count is the
caller's: a whole read goes by the count and a range by the size, and the object
is neither moved nor reaped. A range asks for the lengths of
the first and the last chunk, and of the ones between only where the size
disagrees. Held by `test/batteries/chunk_short_body_battery.dart` and
`test/platform/native/old_states_battery.dart`.

A move writes the copy, reads it back against the old object's bytes, and only
then removes the old object. A crash in between leaves both. The next move of
the key tells the copy by the old object's etag in its `cellar.carriedEtag`,
and checks it before the old object goes: a copy that does not match is
deleted, and the object moves again. A metadata change of such a copy checks it
first. Over a store without conditions, a copy beside a streamed write that is
still open cannot be deleted, so there a change of one that does not match fails
with `WriteError` and changes nothing. A current object without that etag is a user's write: it is not read, and
the old object goes. Held by `test/batteries/chunk_unchecked_copy_battery.dart`
and `test/platform/native/chunked_crash_battery.dart`.

Removing an old object is three steps, in the decorator's engine (`chunked_removal.dart`):
the manifest object's metadata becomes `cellar.removed` with the value `1` and
an empty body (the removal record; `ifMatch` on the manifest's etag where the
store has conditions); every chunk under the key is deleted, unless a stream
pins the key; the record is deleted, `ifMatch` on its own etag. A record is
read as removed only with that one name and value and an empty body. A crash
after step 1 leaves the record, which the next open finishes. A stream holds a
pin from before its current head is read, so a move cannot take its chunks.
A streamed write moves a visible old object first, then streams with no door
held: the store checks its `ifAbsent` or `ifMatch` at its own commit. Where the
move cannot land (a full store, a damaged copy), the stream replaces the old
object at its commit. An `ifMatch` is checked before the stream starts, and the
commit fails when anything landed at the key since.

### Two instances while 1.0.0 objects are upgraded

This section is about `ChunkedBackendUpgrade`, which moves a hand-built 1.0.0
chunk stack over any backend. IndexedDB moves its own old objects; see [Old
objects in IndexedDB](#old-objects-in-indexeddb).

Two instances (isolates, processes or tabs) may share a store with old chunk
objects while they are upgraded, when the store's backend offers `keyLocks` and
both stores check conditions. The filesystem and the browser do. Without
them the layer is safe for one instance only, and a drain that finds old
objects says so once through `onNotice`.

The layer holds two kinds of lock, both through the old store's `keyLocks`:

- **The change lock** of a key that has old records, exclusive. Every change
  of such a key holds it, and so does every move of the drain. A holder is
  alone with its key: no other instance changes the key between a move's copy
  and the check of that copy.
- **The pin** of a key, shared. Each open stream of an old object holds one
  from its open to its end; a buffered read holds it while it reads. A
  removal takes the pin exclusively around the deletion of the key's chunks,
  so a pinned object keeps its chunks.

The order is this instance's door for the key first, then the change lock.
Everything the holder read before the lock is read again inside it. A
stream's bytes flow with no door and no change lock held, since the caller
paces them: the stream holds its pin alone.

Waiting: a change waits for another instance's change lock for the store's
lock wait, 30 seconds. After that it fails with `WriteError`, changes nothing,
and may be tried again. A stream waits for a pin the same way. Where a pin
cannot be taken at all (a lock file that cannot be made), the read goes on
without it. Nothing else waits. The drain's move and the removal try without
waiting: a key that another instance holds is skipped, and the next run of the
drain tries it again. A removal that a pin holds back is owed, and the last
pin of the key to end finishes it. A process killed while it holds a lock or a
pin loses it with the process; the next open finishes what the pin held back.

A read takes the current object if there is one. Otherwise it takes the pin,
reads the current object again, then reads the manifest and the chunks under
the pin. A removal record is not a manifest, so a read never serves a removed
object. A buffered read whose pin could not be taken reads again, once, when
another instance changed the object meanwhile.

Without locks, one instance is safe as before, and two instances are not
coordinated: a change in one can interleave with a move or a removal in the
other. The layer says so while old objects remain.

**Writing in the old layout.** When the current store cannot take a key, its
write goes to the 1.0.0 layout. Its chunks have the size of the object it
replaces (the length of that object's chunk 0, when it has more than one
chunk), else 64 KiB, so a 1.0.0 build reads it by range.

Stated limits: on a filesystem a key's change lock is one of sixteen stripe
locks, so a long move can make another instance's change of a key in its
stripe fail with `WriteError` after the wait, and a `deletePrefix` that meets
it stops half way. A paused stream keeps the bytes of a removed object on the
disk until the stream ends.

Held by `test/platform/native/chunk_process_native.dart` (real processes on a
real folder, one killed with SIGKILL at each point of a move and while it holds
a stream), `test/batteries/chunk_pin_battery.dart` (the pins and the retry of a
read, in one isolate) and `test/platform/native/chunk_two_instance_native.dart`.

### Old objects in IndexedDB

A 1.0.0 object in IndexedDB is a manifest row in the `files` store, under its
key, and chunk rows under `<key>__g<generation>__c<index>`. The engine
(`format/old_objects_engine.dart`) serves and drains those objects through the
reader of their layout (`format/from_1/`). A write, a delete, or a copy or move onto the key never
waits for a read: it writes the removal record over the manifest, and each read
that holds the old object finishes on it.

**The removal record.** A write, a delete, or a copy or move onto a key that
holds an old object does three things in its own transaction. A manifest
with chunks becomes the removal record: `cellar.removed` `1`, the old generation
and chunk count, and an empty body, whose exact shape is in
`lib/src/format/specs/indexed_db/format_2_0.dart`. A manifest with no chunks is
deleted. The chunk rows that neither the manifest nor the record names are
deleted, and the named chunks stay. From the commit on, the key holds no old
object.

**Who deletes the named chunks, and when.** The chunks a removal record names,
and the record, are deleted under the object's exclusive lease. The lease is
taken without waiting, and only when it is free (`reapRemoved`). Four callers
try it: the change, after its commit; a read, when it closes its lease; a move
that did not commit; and the drain of the next open, before it moves anything
(`reapRemovedUnder`). A prefix delete writes a removal record over each old
manifest under the prefix, deletes the chunk rows that no manifest names, and
then makes the same try. A try that finds the lease held leaves the record, and
the next try finishes the job.

**Rows that no manifest names.** A chunk row under a key that has a manifest or
a removal record, and that the record does not name, is deleted by the next
change of the key, by the delete of the key, or by the drain's move of the
object. A chunk row under a key with no manifest at all is left alone until the
key is written or deleted: a write or a delete of the key deletes every such
row. The drain does not look for them, and a listing never shows a chunk-shaped
row that no manifest names. Such a row is read, replaced and deleted by its key
and by a prefix delete, and a move does not carry it.

**Reads.** A read of an old object takes the shared lease of the object's
generation when it opens, and gives the lease up when it closes (`OldRead`).
Between the two it reads the object part by part from its chunk rows, so the
bytes it returns are those of the object it opened, even when the key changes
meanwhile. A read whose record has gone when it takes the lease fails with
`ObjectNotFoundError`, and the caller looks the key up again.

**Who waits.** A change never waits for a reader, except a metadata change and a
move of an old source, which wait up to 30 seconds. A read of an old object
waits while another instance moves that object, and a read that arrives while
such a change waits is served after it. The wait of a read has no limit: it
ends when the other instance has moved the object, has failed to, or is gone.

**The count rule.** A `get` that answers nothing for a row is believed only
when a `count` of the same key, in the same transaction, answers 0. A count of
1 asks for the row once more. If that answers nothing as well, the transaction
fails with `ReadError` and changes nothing (`rowIn` in
`format/from_1/indexed_db_from_1_rows.dart`). A part of a current object that
answers no value is counted in the same way: a count of 1 is a `ReadError`, and
a count of 0 is a missing part. A value that is neither bytes nor a Blob is a
`CorruptedObjectError`. Held by
`test/platform/web/indexed_db_no_value_battery.dart`.

**The drain.** At the first operation that needs old objects, the engine drains
each reader's objects, 64 at a time. A move that finds an object's lease held by
another holder passes that object by, counts it apart as held, and leaves it to
that holder or to the next open. Any other object that is still old after its try
is counted as not moved: a record that
changed under the move, a move that failed, and the object that met a full
store with every object after it. The drain ends with one notice,
`this store held objects in an older layout; N were moved; M could not be moved`,
and the number held, when there are any.
Separately, it says once for each record in a shape it cannot read, and leaves
that record as it is.

**Moves and keys.** The engine's move (`moveNow`) runs in the drain, and for a
user's call that needs the object current: a metadata change, or a move whose
source is old (`makeCurrent`). Those calls wait for the readers of the object for
the store's lock wait, and then throw `WriteError`. The move takes
the old object's lease exclusively and keeps it from the copy to the commit. It takes no key queue. Its commit removes the old record and its rows in
one transaction, since no reader holds the lease. The store's own copy and move
hold no key while they copy parts into a new generation under their own writer
lease. They take the store's key queue for the keys they touch at the commit
only: a move reads its source again there and retries when the source's etag
changed, and a copy of an old object reads it under `openRead`'s shared lease
until its commit. The decorator (`ChunkedBackendUpgrade`) holds its keys
differently; see [Two instances while 1.0.0 objects are upgraded](#two-instances-while-100-objects-are-upgraded).

Held by `test/platform/web/indexed_db_migrations_battery.dart`.

### The IndexedDB record shape

Each bucket is its own database (`{name}__{bucket}`), at schema version 2, which
opens database version 2000 (`indexedDbSchemaVersion` in
`lib/src/backends/indexed_db/format/indexed_db_schema.dart`), with four
object stores: `objects`, one record per object and the truth of the current
layout; `parts`, its body in parts of 4 MiB (`bodyPartSize`) keyed
`[key, generation, index]`; `reserved`, every cellar row that is not an object
or a part, keyed by kind; and `files`, the 1.0.0 layout's store, which the
1.0.0 reader serves until it has drained and which a database 2.0.0 created
leaves empty. The current store names are spelled once in
`lib/src/backends/indexed_db/format/indexed_db_names.dart`, and the objects
row codec is `lib/src/backends/indexed_db/format/indexed_db_record.dart`.

An `objects` record is a JS object map of named fields (F1): `size`, `rev` (the
record's etag, new on every change; `t` + `writtenAt` when absent),
`contentType`, `metadata`, `writtenAt` (ms-epoch UTC), `agedFrom` (microseconds
since the epoch UTC, null when it has none), `generation`, `lease`,
`partCount`, and `crc32`. A row can also name its `partSize`, the size of every
part but the last; this build reads it and never writes it. A property a later
build adds is kept through an in-place change (F3) and dropped by a write over
the key. The `reserved` store holds the kinds `volumes/<key>` (a record with
`name` and, for a directory volume, `form`), `volumes/.tombstone/<name>` (with
`name`, `kind`, `putAt` and, for a directory volume, `form`), `commits` (the
commit counter), `kept/<generation>` (parts that no sweep may remove: this build
obeys the row and never writes one), and `format` (the format
mark: this build writes `v`, `born` and `minor`, and reads and obeys `writer`
and `reader`, see F7). A later version adds a kind with no database version
change; a `reserved` row of a kind this build does not know, and an object store
it does not know, are never read or removed, except by a clear.

A part of at most 48 KiB (`inlinePartLimit` in
`lib/src/backends/indexed_db/store/part_body.dart`) is stored as its bytes, a
larger one as a Blob, and a reader takes both. The format allows bytes for a last
part of up to 1 MiB (`inlinePartCeiling`), so a later build may move the limit;
this build stores a full part as a Blob, since a read gets every part of the
object at once. A browser keeps every Blob as a file of its own, and for a small
object that file is what costs: a write of 1 KiB takes about five times as long
with one. Chrome before 120 also reads the size of every such file of the origin
after each transaction, a read included, so with thousands of small objects
every call got slower (measured in Chromium 92: a read of one row went from 0.2
ms to 12.8 ms beside 4,000 small Blobs). The limit is under the 64 KiB from
which Chrome moves the bytes of a row into a file by itself.

A write fills the parts of a fresh random generation, one part per
transaction, under an exclusive Web Lock `cellar-gen:<db>:<lease>`, and its
last transaction puts the record naming it. A metadata change, a stamp and a
delete change records only, and a copy and a move put parts of a new generation
as a write does; the parts of a generation no record names are swept under that
generation's exclusive lock with `ifAvailable`. A connection closes itself on
`versionchange`; operations reopen lazily, so a `blocked` open is not an error.
Opening checks the `format` row's version: a higher one refuses with
`IncompatibleStoreError`.

Five rules govern how that schema moves and how tabs share it:

- **Schema changes are steps, not guards.** `upgradeIndexedDbSchema` goes
  through an ordered list (`indexedDbSchemaRungVersions`) and creates each store
  the database lacks: step 1 `files`, step 2 `objects`, `parts` and `reserved`.
  A new step is appended and `indexedDbSchemaVersion` bumped; an earlier
  released step is never edited.
- **The database version is `schema * 1000`, and the versions above it are
  repairs.** Schema 2 opens at version 2000 (`databaseVersionOf`), and
  `schemaOf` reads a version back to its schema: 1.0.0's version 1 and the
  unreleased version 2 both belong to schema 1. Each schema lists its stores
  once (`indexedDbSchemaStores`, `files` included), and an upgrade creates only
  the stores the database lacks, so a fresh database and a repair take one
  path. A browser may leave an upgrade committed with nothing in it, so an open
  at the schema's version that finds a store missing closes and opens at the
  next version; a versionless open answers a VersionError; at a version ending
  in 999 the repair stops with a typed error rather than cross into the next
  schema. A database of a higher schema supersedes the name. The stores of a
  schema are pinned in `tool/formats.yaml`, and the schema guard holds them to
  the code.
- **A connection closes itself when another needs to upgrade.** Every
  connection this package holds sets `onversionchange` to close, so a newer
  build in another tab upgrades instead of waiting for this tab to die.
  Chrome 156 to 158 need one more step. A connection that is closed but still
  runs a transaction, or a second open connection of the page, holds the
  upgrade of an older tab, and a later `indexedDB.open` of the name then never
  gets an answer in any tab. So the page keeps every connection it opens per
  name (`indexed_db_connections.dart`), counts each transaction on them, and
  closes all of a name's connections at the first `versionchange`. An open of
  the name waits until no closed connection runs a transaction, then one turn
  of the event loop; with nothing closed it waits for nothing. Chrome 150 and
  159 do not need the wait.
  Safari needs the other half: it never sends the `abort` event of a
  transaction the page aborted when the connection is closed before the event
  is due, so the write that waits for it, and every later open of the name,
  would wait for ever. So a transaction is aborted through `abortTransaction`
  of the same file, and a connection is closed once its aborts were reported.
  Held by the "a callback that throws settles its call" group of
  `indexed_db_commit_battery.dart`, and
  `test/guards/indexed_db_transactions_guard_test.dart` for the two doors.
- **A deleted volume's database is removed by tombstone, never waited
  for.** `IDBFactory.deleteDatabase` stays pending while any connection to
  the database is open, and an engine may hold one for as long as the tab
  lives. So a delete removes the record and puts a tombstone, in one
  transaction, and asks for the deletion without waiting; a tab that closes
  first leaves it, and the sweep at a later open asks again. A copy puts its
  tombstone first and removes it in the transaction that puts the
  destination's record, holding the copy lock `cellar c <db> <database>` until
  then (see [Volumes](#volumes)).
- **A format change an open older tab must not work on raises the schema.**
  A tab reads the `format` row only when it opens, so a format major that the
  older tab would misread opens at a higher `indexedDbSchemaVersion`, and the
  raise is what closes the older tab and tells its app. Each such major's row
  in `tool/formats.yaml` names its `schema`; `indexed_db_schema_guard_test.dart`
  checks that the schemas rise with the majors and end at the constant.
- **A build that raises `writer` or `reader` does it inside an upgrade to the
  next database version, in the same schema.** An open tab reads the mark only
  when it opens, so the upgrade is what makes it read the mark again, and a
  refused upgrade must never be the way a tab learns of it: a browser may stop
  answering when an upgrade is aborted while another open waits. A higher schema
  would be wrong here, since it refuses the older tab's reads too. A build that
  `writer` refuses still reads the store, reports `readOnlyByNewerBuild`, and
  gets an `IncompatibleStoreError` with `readable` true for each change; one
  that `reader` refuses gets it with `readable` false for every call. Held by
  "a mark raised in an upgrade while a repair and another open wait" in
  `indexed_db_mark_writer_battery.dart`: `tool/formats.yaml` has a row per
  major, and none for a gate, so no guard can read this from the table.

---

## Moving records forward

**A store that any released version of cellar wrote opens in every later
version.** No reader is retired on a schedule. Cellar has no operator to read
an upgrade note: its stores sit on the devices of people who never heard of
it, inside applications whose developers will not read `MIGRATION.md`. So the
promise is SQLite's: a store written by any released version opens in every
later one, and old data is moved forward by cellar itself, in the background,
with no step for the developer.

### The words and the folders

An **owner** is code that owns stored bytes and a format number:
`file_system`, `indexed_db`, `encryption`, `part_store`, `cellar_state` (the
record a bucket's lifecycle runner keeps), and the retired chunk layer
`chunked`. Formats are numbered per owner, apart from the package
version. A **reader** is frozen code that reads one old layout of one owner
and never writes the current one. A **step** runs once at open and only
creates or sweeps. The **engine** is current code that serves and drains
through readers, written once per owner. A **codec** is one file that parses
and writes one record form, with every shape that form ever had.

The current format of an owner lives in `format/`: its number, mark codec and
refusal site are in `<owner>_format.dart`; its opening steps are in
`<owner>_schema.dart` or in its ladder; its ladder is
`<owner>_ladder.dart`; and an old format's frozen code is under
`<owner>/format/from_N/`. File names repeat the owner and the format, so a tab
or a stack trace names the format it belongs to. Each owner's current layout
names live in its `format/` folder or its codec files. IndexedDB has both:
`format/indexed_db_names.dart` spells every current store name once, and
`format/indexed_db_record.dart` holds every shape of an `objects` row.

The IndexedDB owner also has the old-object seam and engine:
`format/old_objects.dart` is the add-only contract a reader implements,
`format/old_objects_engine.dart` serves and moves through it, and
`format/indexed_db_ladder.dart` lists the registered readers and is the only
doorway from the main path to them. How the engine reaps, reads and moves is in
[Old objects in IndexedDB](#old-objects-in-indexeddb). The chunk owner is the retired decorator
`decorators/chunked_upgrade/`; its public `ChunkedBackendUpgrade` is the
engine, `chunked_old_objects.dart` is its seam, `chunked_ladder.dart` is its
ladder, and `from_1/chunked_from_1_reader.dart` is its reader. The encryption
sweep has the same shape in `decorators/encrypted/format/`.

A reader imports only `dart:*`, `package:web`, its seam, core errors and its
own folder, as its row in `tool/formats.yaml` allows. It never imports the
current layout (wall 4 and wall 5), and the current code holds none of its
words (wall 2) or its current store and field names in a second place (wall 3).
It never writes an old space again, except to remove from it (F5).

### One table

`tool/formats.yaml` is the one format table; every format guard reads it, and
no guard keeps its own list. Each owner row names the mark field that carries
`born`, the constant holding its current format number, its one refusal site
and its ladder. Each format row names the owner, the format number, where the
version mark lives, the F9 reason, its reader
folder, its fixture folders, the imports its reader may use and the words that
remain current in code. A format with no reader has a null reader.

**`born`** is the format number a store was created at, carried by every
format mark beside `v` (the owner rows of `tool/formats.yaml` name the field).
It is written once, when the mark is first written, and is never rewritten; a
mark that lacks it reads as 1. The ladder skips the readers below it. A value
that is missing or too low costs extra probes, never a wrong read. A value is
never written higher than the truth, since that would hide old objects. F3
holds: a mark rewritten keeps `born` and its unknown fields.

### Readers, steps, codecs and the corpus

The cost of the promise is affordable because of one rule: a reader reads a
**frozen** old layout, and the engine writes through the **current** write
path. Every reader therefore goes straight from its old layout to the newest
one, whatever the newest one is; there is no chain of rewrites to keep in
step. A reader touches three things, and all three stand still: its old
layout, frozen and held as a fixture; the raw store under it; and the current
write path through the backend contract and the seam. The IndexedDB engine
enforces that a reader asks only for the stores in its own `spaces` (wall 12).

Record shapes that no reader drains live in a codec, not in a migration
branch: the file-system sidecar (`lib/src/backends/file_system/format/sidecar.dart`),
the IndexedDB `objects` row (`lib/src/backends/indexed_db/format/indexed_db_record.dart`)
and the encryption geometry (`lib/src/decorators/encrypted/encrypted_geometry.dart`).
Each has a corpus under `test/fixtures/records/<form>/`: one real record and
the value it must parse to, plus the F3 unknown-field survival check. The
corpus only grows (wall 13).

The fixtures are under `test/fixtures/compat/<tag>/<stack>/`, one folder for each
stack a release tag's own code wrote, and the tag's code writes them, with the one
exception of F10.

`test/fixtures/cut_1_0_0/` lies outside that folder. It holds stores that real
1.0.0 left cut, moved or half written, and one, `later`, that today's code made and
1.0.0 then wrote an encrypted object into. They show how what 1.0.0 leaves is read
and stand for no release, so no guard freezes them: `later` may be made again when
today's code writes another record. The object that 1.0.0 wrote there stays as
1.0.0's.

`IncompatibleStoreError` is only for a store **newer** than this build. There
are two triggers: a format number above the one this code knows (a format mark,
the IndexedDB database version or a reserved format row, or a record whose `v`
is above it), and a mark whose `reader` or `writer` names a minor above this
build's. For the number and for `reader`, nothing in the store is read or
changed. For `writer`, the store is read and only changes are refused, and
`readable` is true. `capabilities.clearer.clear()` (`clearBucket`) is refused in
all three.

### What an older build sees: the reserved-space standard

A build released under the standard that meets a store a newer build wrote
either **works** or **refuses cleanly**: `open` throws `IncompatibleStoreError`
and not one byte changes. Under both, and for every build ever released, the
**floor** holds: nothing in the store is damaged, and the newer build finds
everything when it returns. A 1.0.0 build is older than the standard: it gets
the floor, and going back to it is not supported.

S1. **One reserved space per backend.** File system: the `.cellar` folder at
the bucket root. Browser: the `reserved` IndexedDB store for every cellar row
that is not an object or a part, keyed by kind: `volumes/<key>`,
`volumes/.tombstone/<name>`, `commits`, `format`, `kept/<generation>`; a later
version adds a kind with no database version change. A backend of your own: one,
its own. S2. **Every build skips it whole in every operation that enumerates:**
listing, walking, counting stored bytes, the lifecycle, a prefix delete (the
empty prefix included), a prefix copy or move, the sweeps of objects' leftovers.
It does not look inside to decide. S3. **Every new cellar-owned thing goes
inside it.** Outside it, the only names cellar owns are three that every build
skips (`.meta.json` at the end, `.cellar_write.` and `.cellar_tombstone.` inside
a key), one family of hidden records beside the objects, and the part-store
kit's `.cellar/format` and `.cellar/kept/<generation>` inside the record space
it owns. The family is every backend key whose last segment begins with
`.cellar-`. It is for a layer above a backend, which cannot reach the backend's
reserved space. This build writes two members, `.cellar-state` and
`.cellar-state-encrypted`; a later version may add a third,
and this build hides it. A new member is one flat name in small letters, digits
and hyphens (`.cellar-journal-1`, never `.cellar-journal/1`), since only the
last segment is asked. That set is closed: the S3 guard in
`test/guards/format_rules_guard_test.dart` refuses a name outside it, and a new
member until its table says why.
S4. **A build changes inside the reserved space only what it knows by name.**
Anything else there stays byte for byte. The one exception is an explicit
whole-bucket clear (`clearBucket`, and `clearOnOpen` of a cellar with no
`keyPrefix`), which removes every object and what the reserved space holds,
strangers included, except what `StoreClearer` lists as staying. S5. **No caller
key can enter it.** The key grammar refuses a segment that
begins with a dot (`.cellar`, `.cellar-state`, every reserved kind).
S6. **Refusal has two triggers, the format number and the mark's `writer` or
`reader`.** The number rises only in the release that first **writes** a layout
an older build cannot read, one release after the release that first reads it
(read before write, F11). F7 has the rule of the two fields.

### Downgrades

An older cellar 2 that meets a store a newer cellar 2 has used either opens it
or refuses it with one error, and from one release to the one before it always
opens because a new layout is read before it is written. Nothing is lost either
way. The **2.x downgrade law** (`test/downgrade_100`'s shape, pinned to the
previous release from 2.0.1 on) runs at every release for each fixture on each
backend: the newer build writes objects, a volume, a lifecycle pass and a
sweep; the previous build opens and either refuses with `IncompatibleStoreError`
and the store's hash is unchanged, or lists exactly the objects, reads them,
writes, replaces, deletes, runs a lifecycle pass and a sweep; the newer build
reopens and finds every object it did not have replaced or deleted, the
volume's files.

**The 1.0.0 law** (`tool/downgrade_driver.dart`, `test/downgrade_100`) runs the
released 1.0.0, pinned from pub.dev, on a store that this build wrote, and checks
what is left:

- On the filesystem nothing under `.cellar/` is changed, the files of volumes
  included, and a tight size limit evicts only the app's own objects.
- In a browser the store is unchanged.
- This build opens the store again with every object that 1.0.0 did not delete,
  and with the volume and its state. The walk of the next open finds an object
  that 1.0.0 wrote meanwhile, renames it, and lets it replace an older object of
  the same key.

Going back to 1.0.0 is not supported. What 1.0.0 gets wrong on such a store is in
the migration guide, [Going back to 1.0.0](MIGRATION.md#going-back-to-100).

### Truths, hints and leftovers

Cellar stores things in three classes:

- **Truth**: losing it or misreading it loses the user's data or its
  identity. Only a truth can ever need a converter.
- **Hint**: cellar can do without it or rebuild it. A hint of another version
  is dropped, never migrated: the bucket state record (size estimate, read
  marks, the age rule's saved time) is a hint, and a record of another version
  or garbage is dropped and the bucket counted again (G8).
- **Leftover**: it matters only while one operation or one run lasts; after a
  crash it is swept, and a leftover of another version is discarded, never
  read (temps, tombstones, staging, handles, unfinished write sessions).

**The list of truths is four**: the body, the record (content type, metadata
and identity), the encryption framing, and the place a volume holds. Adding a
fifth is the maintainer's decision. Native bodies are plain files and volumes
are plain folders, so the things that can need a converter are the web body
layout, the two record forms (which change by adding fields) and the
encryption framing (whose header is in the record). A reader is needed only when
a **layout** changes; the rules below make every other change an absent field.

### The format rules

These are the format rules F1 to F12: F11 is read-before-write and F12 is the
law for every converter.

| # | Rule | Held by |
|---|---|---|
| F1 | Every record is a map of named fields; a binary form begins with a mark and a version byte. The body of a sealed object is the one exception: it is chunks from its first byte, and its header, with the mark and the version byte, is in the seal entry of its record, where the wrapped data key proves it. | `frozen: what lands on disk` (sidecar, part-store record, format marks), the IndexedDB objects row field-name pin, the format-rules guard |
| F2 | Add only: a new field is optional and has a stated meaning when absent; a field's meaning and type never change; a name is never reused. | the F3 laws, the pinned stored names, the fixture lock |
| F3 | Code that changes a record in place keeps the fields it does not know; a write over a key starts with none, a copy of an object starts with none, and a move carries the source's own (a format mark keeps `born` and its unknown fields). A field inside a sidecar's `body` goes with that identity: it is kept while the body's size and time are unchanged, and it goes with the old identity when they change. A `previous` entry keeps its fields while it is there, and `replaceMetadata`, a stamp and a move drop or replace the entry whole. A volume row keeps its fields through a copy too, since a volume is copied whole: a field of the row must be true of any byte copy of the volume. Tombstones are only written and deleted; no build reads a field of one. | laws on every record form: the sidecar, the IndexedDB `objects` and `volumes` rows, the part-store record; the bucket state record is a hint and is dropped on mismatch (G8) |
| F4 | Everything needed to read a record is in the record: sizes, counts, the name of an algorithm. | the part-store record carries its part size; the sidecar carries the body's size, time and checksum; the seal entry of an encrypted object carries its cipher, its chunk size, its salt and the id of its wrapping key |
| F5 | A new layout gets a new space; an old space is never written again, except to remove from it: the removal record (`cellar.removed`, written over a key's own old manifest), and a write of a key of an old reserved shape or of one that cannot move, which stay in the old layout. | after a fixture's drain, new writes leave no old-layout name (the `F5:` laws in the chunk and IndexedDB migration batteries) |
| F6 | Cellar's own names live in a reserved space: the `cellar.` prefix for metadata, the `.cellar` reserved folder for files, the `reserved` IndexedDB store for rows that are not objects or parts. | the format-rules guard: reserved metadata names begin `cellar.` (or are the frozen 1.0.0 pair `encrypted`, `originalSize`) and are spelled only in `reserved_metadata.dart`; `reservedFolderName` is `.cellar`; the S3 guard keeps the names outside a reserved space closed |
| F7 | A store carries a version number, its minor and `writer`, the lowest minor that may write, in one map. A build never lowers a mark's `minor`, a clear included; `writer` and `reader` may go down. On IndexedDB they go up only inside an upgrade to the next database version (see [the browser store's rules](#the-indexeddb-record-shape)). | each mark is a JSON map: this build writes `v`, `born` and `minor`, and reads, obeys and carries `writer` and `reader`, which it never writes (`lib/src/format/mark_law.dart`), each stack's mark named by its spec file under `lib/src/format/specs/`: the filesystem format mark, the IndexedDB reserved `format` row, the encryption state mark, the part-store mark; the IndexedDB database version; a newer mark refuses with `IncompatibleStoreError` |
| F8 | Derived data is dropped, never migrated. A hint of a newer version is left alone and not used. | the G8 state-record law; a hint or leftover of another version is discarded |
| F9 | A new layout needs a written reason why F1 to F4 cannot carry the change, in the same change as its reader and fixture; the list of truths is four. | `tool/formats.yaml`: every format row states its reason, every `from_N/` folder is a row's reader, and a new one fails wall 1 until added with its reason |
| F10 | A format that a release tag's code writes has committed stores written by that code, one folder per stack; the set only grows. One exception: the stores of a format that is new in a release are written by the frozen code just before the release's first tag, in that tag's folder and with the git tree of `lib/` that wrote them in its manifest, because a format must be protected by committed stores before its first tag exists, and no tag's own code can write them earlier. A guard refuses the tag when its `lib/` is another tree. The code of each later tag writes that tag's folder. | `test/guards/format_rules_guard_test.dart`, `test/guards/compat_fixtures_guard_test.dart`, `test/guards/compat_manifest_guard_test.dart` |
| F11 | Read before write: the release before a layout's writer reads it fully and never creates or converts one. In a store of the new layout it reads, writes and deletes. | the downgrade law (`make test-downgrade`), S6 |
| F12 | A converter deletes or hides a record only when it can prove the record is the old format's: the old format's own index names it, or the converter keeps the old format's key shapes reserved in that store, so that no current writer can make one. It deletes only under the guard the old writer held while it wrote, rechecked in the same atomic step as the delete, or, where the old store has no such guard, only by the old format's own reclaim rule. A record it cannot prove is the old format's is left where it is and shown as what it is. A leftover is a cost; lost or hidden data is a failure. | `test/batteries/chunk_rung_battery.dart`, wall 14 in `test/platform/native/chunk_upgrade_battery.dart` and `test/platform/web/indexed_db_migrations_battery.dart` |

### The rev, the counter and a later minor

- **The rev.** A change of the body, the content type or the metadata takes a new rev, on every backend; a stamp keeps it. Held by `test/batteries/rev_law_battery.dart`. So no derived field depends on `agedFrom`, and a `cellar.` metadata name is bound to the body or to nothing, never to the record: a decorator cannot see the inner rev before the commit.
- **The counter.** The commit counter moves on every change of a truth and never goes down. A clear raises it and keeps it. A stamp, a part and a leftover count nothing. The sites that count none are listed in `test/guards/counts_guard_test.dart`.
- **A later major of the encryption layer.** A later major that changes how a record says an object is encrypted also raises the major of the store's own format mark, so a build that cannot read the encryption mark cannot open the store.
- **A later minor.** A file a live instance holds lives under `locks/` or the owners folder. Only a `volumes/` row names a resource outside the database. A new value in a known field is a format number. A fact needed to read stored bytes is a `cellar.` metadata name or a new format, never a carried record field.

### The walls

The format walls, by number, each with the file that holds it:

| # | Wall | Held by |
|---|---|---|
| 1 | The table is whole: every `from_N/` folder and fixture folder is a row, every row exists, and each owner's constant equals its newest row written by the package version. | `test/guards/format_rules_guard_test.dart` |
| 2 | Words derived: every string constant in a `from_N/*_names.dart` appears as a literal nowhere in `lib/` outside `from_N/`, unless the row lists it `still_current`. The old store name `'files'` is one of those constants. | `test/guards/format_walls_guard_test.dart`, reading `still_current` from `tool/formats.yaml` |
| 3 | Current names once: IndexedDB store names and objects-row field names are literals only in `format/`. | `test/guards/format_walls_guard_test.dart`, over `format/indexed_db_names.dart` and `format/indexed_db_record.dart` |
| 4 | Reader imports: a file under `from_N/` imports only its row's `allowed_imports` or its own folder. | `test/guards/format_walls_guard_test.dart` |
| 5 | Doorway: only the owner's `<owner>_ladder.dart` imports its `from_N/` files. | `test/guards/imports_guard_test.dart`, reading each owner's `ladder` from `tool/formats.yaml` |
| 7 | Append-only: the append-only rule is held by the guard of the committed stores, which keeps each file under `test/fixtures/compat/` byte for byte and never deleted, against the merge base with `origin/dev` (no second mechanism). | `test/guards/compat_fixtures_guard_test.dart` |
| 9 | Seam add-only: the member list of `format/old_objects.dart` matches a locked snapshot; a member may be added, never changed or removed. | `test/guards/old_objects_seam_guard_test.dart` and `tool/old_objects_seam.txt` |
| 10 | Seam layout-free: the seam holds no literal or identifier from `format/indexed_db_names.dart` and no engine-only word. | `test/guards/old_objects_seam_guard_test.dart` |
| 11 | Steps create only: a `*_schema.dart` file holds no `put`, `delete`, `clear`, cursor or `deleteObjectStore`. | `test/guards/format_walls_guard_test.dart`, over `format/indexed_db_schema.dart` |
| 12 | Reader stays in its spaces: a reader that asks `OldTx` for a store outside its `spaces` gets an error. | `format/old_tx_views.dart` (`ScopedOldTx`) and `test/platform/web/indexed_db_migrations_battery.dart` |
| 13 | Record corpus: every file in `test/fixtures/records/` parses to its expected value and survives a rewrite with unknown fields kept; the corpus only grows. | `test/guards/record_corpus_guard_test.dart`, over the codecs `sidecar.dart`, `format/indexed_db_record.dart` and `encrypted_geometry.dart` |
| 14 | F12 per fixture: for each store fixture, caller objects whose keys look like old records are byte for byte after the drain. | `test/batteries/chunk_rung_battery.dart`, `test/platform/native/chunk_upgrade_battery.dart`, `test/platform/web/indexed_db_migrations_battery.dart` |
| 15 | Three layouts at once: a store holding objects in every registered reader's space plus the current one opens, drains and passes the store contract. A second reader joins by being listed in `indexedDbReaders` and its seeder map. | `test/platform/web/indexed_db_migrations_battery.dart`, reading `indexedDbReaders` from `format/indexed_db_ladder.dart` |
| 17 | One refusal site per owner: `IncompatibleStoreError` is raised only for a format number or for a mark's `writer` or `reader`, at each owner's listed site. | `test/guards/format_rules_guard_test.dart`, reading `tool/formats.yaml` |

There is no wall 6: the fixtures prove each reader, not a hash lock; a change
that breaks a reader fails the old-data tests, and any other change is harmless.

The older gates and laws remain beside them:

- **G1, old format words** (`test/guards/old_format_guard_test.dart`): no
  version word (`1.0.0`, `version one`, `legacy`, `v1`, ...), no old public name
  (`ChunkedBackend*`, but for `ChunkedBackendUpgrade`) and no old-layout
  identifier (`__manifest`, `__g...__c`) in `lib/` outside every `from_N/`
  folder, the codecs and `lib/src/format/`. Its allowed set is
  `tool/old_format_allowed.tsv`, each line with its reason.
- **G2/G5, imports one way** (`test/guards/imports_guard_test.dart`): a reader
  may import the main path; the main path reaches a reader only through its
  owner's ladder. Wall 5 is this gate, read from `tool/formats.yaml`.
- **G3, the line**: every fixture of every released format opens in the
  current build, every object reads byte for byte and the drain ends with the
  old space empty; after any upgrade, drain and crash the keys, bytes,
  content types and metadata are equal (`test/harness/fixture_law.dart`,
  `test/fixtures/compat/v1.0.0/chunked`, whose seed 1 `tool/downgrade_driver.dart`
  drains and reads, `test/fixtures/compat/v1.0.0/webPlain` and `webRaw`).
- **G4, the ladder is whole**; **G5, a fault at every write leaves every
  object whole**; **G7, a fresh store runs no reader**: in
  `test/platform/native/file_system_migrations_battery.dart`,
  `test/platform/native/chunk_upgrade_battery.dart` and
  `test/platform/web/indexed_db_migrations_battery.dart`.
- **G6's replacement, the committed stores**
  (`test/guards/compat_fixtures_guard_test.dart`): the fixture set only grows;
  each committed store under `test/fixtures/compat/` is kept byte for byte, and
  a new one is added in the change that writes it (wall 7).
- **G8**: the bucket state record of another version is dropped, never
  parsed (`test/batteries/state_record_battery.dart`).
- **S1-S6, the reserved space**:
  `test/platform/web/indexed_db_reserved_space_battery.dart` (one reserved
  store keyed by kind, unknown kinds ignored, format row),
  `test/platform/native/file_system_reserved_folder_battery.dart`,
  `test/platform/web/indexed_db_stranger_battery.dart` and
  `test/platform/native/file_system_stranger_battery.dart` (the stranger test:
  unknown files and rows survive every enumerating operation and `clearBucket`
  deletes them). `test/guards/format_rules_guard_test.dart`
  pins `IncompatibleStoreError` to its listed sites (wall 17).
- **The downgrade laws**: `make test-downgrade` runs
  `tool/downgrade_law.sh`, which runs `tool/downgrade_driver.dart` (native
  1.0.0 law) and the package's Chrome test
  (`test/downgrade_100/test/web_test.dart`).

The format folders, each owner's rows with their reasons in
`tool/formats.yaml`: `lib/src/backends/file_system/format/` (format mark,
ladder, file names and the step that renames them, sidecar codec);
`lib/src/backends/indexed_db/format/` (format mark and refusal, schema steps,
ladder, seam, engine, and `from_1/` with the 1.0.0 reader and names);
`lib/src/decorators/encrypted/format/` (state mark,
ladder, and `from_1/` with the leftovers reader);
`lib/src/backends/part_store/format/`; and
`lib/src/decorators/chunked_upgrade/` (the public decorator engine, seam,
ladder, and `from_1/` with the 1.0.0 chunk reader).

The format marks are: `<bucket>/.cellar/format`, a JSON map in which
this build writes `v`, `born` and `minor` and reads and obeys `writer` and
`reader` (an absent mark reads as version 1; F7 has the rule), and which a build
writes only while it holds `.cellar/locks/10`, after it read the mark under that
lock; the IndexedDB `reserved` store's
`format` row, the same map; the encryption state mark `.cellar-state-encrypted`
in the inner backend, the same map (named by
`lib/src/format/specs/encryption/format_2_0.dart`); the part-store mark at the
reserved record `.cellar/format`, a JSON map named by
`lib/src/format/specs/part_store/format_1_0.dart`; and the IndexedDB database
version (`indexedDbSchemaVersion`).

### The seal format

#### 1. Words

| Word | Meaning |
|---|---|
| sealed object | a **body** in the inner backend and one metadata entry of that object, the **seal entry**. An object is sealed exactly when its record has the name `cellar.enc.seal` |
| encryptor format | the bytes an application's `ObjectEncryptor` wrote, the form of every encrypted object in a store of 1.0.0. cellar reads it and never writes it |
| cipher | one AEAD with a 256-bit key and a 16-byte tag, a `SealCipher`. The stored byte that holds its number has the name `suite`, in the header and in the grant |
| data key `D` | exactly 32 random bytes drawn by cellar for one write of one object |
| wrapping key `W` | 32 uniformly random bytes that the application supplies, by id: never a password or a hash of one, and used for nothing but cellar's grants |
| grant | a wrapped data key: `D` sealed for one place under a key derived from `W`. It grants nothing in the sense of a permission. The word is this page's alone; public names and docs say "wrapped data key" |
| place | a bucket name and a storage key, each as the exact UTF-8 bytes of the string the encryption layer was given, with no normalisation; the storage key includes any scope prefix |
| run | the chunks of one object sealed under one chunk key; a write that is never resumed has one run |
| end mark | a last sealed piece with no plaintext, which proves that nothing was cut off the end |
| `L`, `N`, `C`, `n` | the body's stored length; the plaintext length; the chunk size; the number of data chunks |

`‖` joins bytes. `beK(x)` is `x` in `K` bits, big-endian. `HMAC(k, m)` is HMAC-SHA-256 and `SHA-256` is SHA-256, both from `package:crypto`. Text constants are ASCII with no terminator. `b64(x)` is base64url without padding; a text whose unused last bits are not zero is refused, so that one value has one text. Each random byte is `Random.secure().nextInt(256)`; the error of a missing secure source is not caught, and there is no fallback. No length or counter is computed with a shift, `&` or `|`: compiled to JavaScript those work on 32 bits. That covers `be88`, `be64`, `be40` and the frame.

#### 2. Constants

| Name | Value |
|---|---|
| mark | `63 6C 72 53` |
| version | 1 |
| header length | 56 |
| tag length | 16 |
| data key, wrapping key, chunk key, grant key, commitment, seal id, grant salt | 32 bytes each |
| header salt; run salt | 16 bytes each |
| chunk exponent `e` | 12 to 24; `C = 2^e`; the default is 16 |
| least body | 16 bytes |
| largest plaintext; largest `L` a reader considers | 281,474,976,710,656 bytes (2^48); 2^49 |
| most runs after the first | 32 |
| labels | `cellar seal 1 commit`, `cellar seal 1 chunk`, `cellar seal 1 run`, `cellar seal 1 wrap`, `cellar seal 1 grant`, `cellar seal 1 id` |
| seal entry name; family prefix; hint prefix | `cellar.enc.seal`; `cellar.enc.`; `cellar.enc.hint.` |
| wrapping key id | `^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$` |
| hints carried | at most 8 names and 1,024 bytes of names and values together |

#### 3. Ciphers

| Number | AEAD | Nonce length |
|---|---|---|
| 1 | AES-256-GCM | 12 |
| 2 | ChaCha20-Poly1305 (RFC 8439) | 12 |
| 3 | XChaCha20-Poly1305 (draft-irtf-cfrg-xchacha-03) | 24 |
| 128 to 255 | an application's own | 12 or 24 |
| 0, 4 to 127 | not assigned; refused | |

A cipher returns the ciphertext followed by the 16-byte tag. `importKey` copies the bytes it is given.

#### 4. The header

56 bytes, kept in the seal entry and nowhere else. `head8` is bytes 0 to 7.

| Offset | Size | Field | Value |
|---|---|---|---|
| 0 | 4 | mark | the constant |
| 4 | 1 | version | 1 |
| 5 | 1 | suite | the body's cipher |
| 6 | 1 | chunk exponent | `e` |
| 7 | 1 | flags | 0; a reader refuses any set bit |
| 8 | 16 | salt | random, new at every write |
| 24 | 32 | commitment | section 5 |

#### 5. The key schedule

```
prk        = HMAC(salt, D)                                                  HKDF's first step (RFC 5869)
commitment = HMAC(prk, "cellar seal 1 commit" ‖ head8 ‖ 0x01)
chunkKey_0 = HMAC(prk, "cellar seal 1 chunk"  ‖ head8 ‖ 0x01)
chunkKey_r = HMAC(prk, "cellar seal 1 run"    ‖ head8 ‖ be16(r) ‖ runSalt_r ‖ 0x01)      r >= 1

grantKey   = HMAC(W,   "cellar seal 1 wrap"   ‖ suite byte ‖ grantSalt ‖ 0x01)           HKDF's second step, W as its key

sealId     = SHA-256("cellar seal 1 id" ‖ commitment ‖ runs)        runs: the table's bytes, or nothing
```

The first three derived values are HKDF-SHA-256 with both steps and one block of output. The labels differ at byte 14 or 15, so no two inputs are equal whatever their lengths. `r` is a run's position in the table, from 1. The scheme is key-committing: two data keys with one commitment for one header would need a collision in SHA-256. The seal id is computed, never stored, and never compared before the grant has opened and the commitment has matched. No two writes, and no two run tables, give the same seal id; no later cipher or version may weaken that.

#### 6. The body

```
body = chunk_0 ‖ … ‖ chunk_(n-1) ‖ endMark                      n = ceil(N / C)

P_i = plaintext bytes [i*C, min((i+1)*C, N))        1 to C bytes; all but the last hold C

nonce(counter, last) = Z ‖ be88(counter) ‖ (last ? 0x01 : 0x00)       Z: (nonce length - 12) zero bytes

chunk_i = seal(key(i),  nonce(i, false), P_i,   associated data: empty)     |P_i| + 16 bytes
endMark = seal(lastKey, nonce(n, true),  empty, associated data: empty)     16 bytes
```

`key(i)` is the chunk key of the last run whose start is at most `i`. `lastKey` is the chunk key of the last run in the table, or `chunkKey_0` with no table. Run 0 starts at chunk 0; a later run `r` starts at chunk `s_r`, with `0 < s_1 < s_2 < …` and no start above `n` in a complete object. The last run may hold no data chunk.

`L = N + 16 * (n + 1)`. An empty object is 16 bytes: the end mark at counter 0.

**The rules a writer keeps.** A reader accepts any well-formed table; these say which tables a writer may make.

1. A chunk key seals each counter at most once, and only in the process that derived it. It seals at most one end mark, and nothing after it. A short last chunk also ends its run. A write that goes on after an end mark or a short last chunk was sealed starts a new run.
2. The bytes of one sealing may be stored again; a plaintext is never sealed again under the same key. The sealed body is a stream that can be listened to once. A write that is tried again from its source draws a new `D` and a new header salt, and reuses no value of the failed write.
3. A write that continues after a restart always draws a new run salt, 16 random bytes, also when no chunk was sealed since the last resume; a salt is never taken from a table that was read. It opens the last full chunk it keeps, under that chunk's run key; if the chunk does not open, it drops it and tries the one before. Its run starts after the last full chunk that opened. Every entry of the table whose start is at or after that chunk is removed; then the new entry is added. The grant is sealed again with the new table and stored durably before a chunk of the new run is sealed.
4. A write whose table would pass 32 entries, or that has no full chunk stored, starts again with a new `D`.

cellar 2.0.0 writes run 0 only, and reads any table.

#### 7. The frame

```
if L < 16 or L > 2^49: refuse
body = L - 16;  unit = C + 16
n = (body + unit - 1) ~/ unit                never a floating-point division
if n > 0:  last = body - (n - 1) * unit;  if last < 17: refuse
N = body - 16 * n
if N > 2^48: refuse
chunk i occupies body bytes [i * unit, i * unit + (i < n - 1 ? unit : last))
the end mark occupies [L - 16, L)
```

One `L` gives one `N` or a refusal. The frame is a claim of the store: `n` is proven by the end mark, and `N` by the last chunk and the end mark together.

#### 8. The seal entry, the grant and the run table

```
cellar.enc.seal = "1." ‖ b64(header) ‖ "." ‖ b64(grant) [ ‖ "." ‖ b64(runs) ]
```

It matches `^1\.[A-Za-z0-9_-]{75}\.[A-Za-z0-9_-]{114,166}(\.[A-Za-z0-9_-]{31,899})?$`, and is at most 259 bytes with its name when there is no run table.

**The grant**, `k` being the id's length:

| Offset | Size | Field | Value |
|---|---|---|---|
| 0 | 1 | grant layout | 1 |
| 1 | 1 | flags | bit 0 set: the place is bound. Bit 1 set exactly when a run table follows. A reader refuses any other bit |
| 2 | 1 | suite | the cipher that seals this grant |
| 3 | 1 | id length | `k`, 1 to 40 |
| 4 | `k` | id | the wrapping key's id |
| 4 + k | 32 | grant salt | random, new at every sealing of a grant |
| 36 + k | 48 | sealed data key | below |

The grant is `84 + k` bytes.

**The run table**, present exactly when bit 1 is set:

```
runs = be16(count) ‖ count × ( be40(s_r) ‖ runSalt_r )        count: 1 to 32; no two salts equal
```

**The sealing:**

```
clear  = grant bytes [0, 4 + k)
aad    = "cellar seal 1 grant" ‖ clear ‖ header
         ‖ be16(len(bucket)) ‖ bucket ‖ be32(len(key)) ‖ key
         [ ‖ runs ]
sealed = grantCipher.seal(grantKey, nonce: all zero, D, associated data: aad)
```

- A grant key seals one message, so its nonce is used once. No count of grants is kept or needed.
- The sealed field is 48 bytes, so an opened grant is exactly 32 bytes.
- The grant's cipher may differ from the body's. The cipher's number is in the grant key's derivation, so one wrapping key gives unrelated grant keys under two ciphers.
- A bucket name above 65,535 bytes or a key above 2^32 - 1 bytes is refused, never cut. A string that is not well-formed UTF-16 is refused.

**The id is a security decision.** The id in a grant is written by whoever wrote the record, and it selects the key that opens the grant. `withId(id, place)` therefore answers a key only if that key is allowed to seal objects at that place, and null otherwise. A key source that answers by id alone lets every holder of one of its keys write objects that read as valid at every place it serves. An id is untrusted text, and an application never uses it as a path.

**Hints.** A name that begins `cellar.enc.hint.` is carried with the body by a move, a carried copy (a copy onto the object's own key too) and a metadata change, up to the bound of section 2: a prefix of the hints in order of name by code unit, which the first that does not fit ends; it is never believed and never a reason to refuse. A hint name does not make an object sealed. A new write starts with none. 2.0.0 writes none.

#### 9. What vouches for what

| Thing | Vouched for by |
|---|---|
| the header, the wrapping key's id, the place, the run table, `D` | the grant's AEAD, under a key only a holder of `W` can derive |
| that `D` is the one the header was made for | the commitment, recomputed each time a grant opens |
| chunk `i`: bytes, length and position | its tag, under a key made from `D`, the header and its run, with `i` in the nonce |
| that the object has `n` chunks and ends there | the end mark |
| `N` | the last chunk and the end mark together |
| content type, the caller's metadata, the key name as stored, `L`, times, hints | nothing; no read trusts them |

#### 10. Writing

1. In a bucket whose mode requires encryption, a write that asks for plain is an `ArgumentError`.
2. Ask `wrappingKeys.current(place)`. Null: `EncryptionKeyMissingError`; nothing is stored.
3. Draw `D` and the header's salt; build bytes 0 to 23; derive `prk`, the
   commitment and `chunkKey_0`; finish the header.
4. Draw the grant salt; derive the grant key; seal `D`; build the seal entry, with no run table.
5. `importKey(chunkKey_0)`. One inner write: the caller's content type, metadata and conditions, plus the seal entry; as bytes a chunk for every `C` bytes received, the sealed remainder when not empty, the end mark. Above 2^48 bytes of plaintext the stream fails with `WriteError`; a failed stream stores nothing.
6. Dispose the cipher keys. Clear, as far as Dart allows, `D`, `prk`, the derived bytes and the plaintext buffers that cellar allocated, and only after every call that was given those bytes has completed. A buffer that belongs to the caller is never written to. A write that fails or is cancelled clears them too. `D` and the keys are never put in a string, a log line or an error's message.

No chunk is held back to learn whether it is the last.

**A copy, a move and a change of the wrapping key.** A copy or a move keeps the body as it is stored, and seals the same `D` in a new grant, when the wrapping key of the destination is the one that opened the source's grant. A copy of an object onto its own place does so too, also when the wrapping key has changed since. A copy or a move to another place with another wrapping key writes the content again by the steps above, with a new `D`: a holder of the source's wrapping key can know the old `D`, and must not know the one of the destination's object.

#### 11. Reading, and every refusal

The checks run in this order. Inside a row the parts are judged in the order written.

| # | Check | Refusal |
|---|---|---|
| 0 | A name that begins `cellar.enc.` and is neither `cellar.enc.seal` nor a hint (the name `cellar.enc.hint`, with no final dot, is not a hint). This holds for every record, sealed or not | `UnsupportedEncryptionError`, `laterFormat` |
| 1 | The bucket's mode is `required`, and the record has no `cellar.enc.seal` name and is not an encryptor-format object. Hint names do not count | `UnencryptedObjectError` |
| 2 | The entry's first field is a whole number above 1 | `UnsupportedEncryptionError`, `laterFormat` |
| 3 | The entry does not match its pattern, or a field's base64url text is not canonical | `CorruptedObjectError` |
| 4 | The header: the mark differs (`InvalidHeaderError`); then the version is not 1 or a flag bit is set (`laterFormat`; `found` is the version when the version is the reason); then the cipher is 0 or 4 to 127 (`cipherNotGiven`, `found` the number); then `e` is outside 12 to 24 (`InvalidHeaderError`) | as stated |
| 5 | The grant: its layout is not 1, or a flag bit other than 0 and 1 is set, or bit 0 is clear (`laterFormat`); then its cipher, as in check 4; then its length is not `84 + k`, or its id is outside the rule (`CorruptedObjectError`) | as stated |
| 6 | The run table: bit 1 without a table or a table without bit 1; a length that is not `2 + 21 * count`; a count of 0 or above 32; a start of 0; starts that do not rise; two equal salts | `CorruptedObjectError` |
| 7 | The header's cipher, or else the grant's, is one the cellar was not given (`cipherNotGiven`, `found` the number); then the frame refuses `L`, or a run's start is above the frame's `n` (`CorruptedObjectError`) | as stated |
| 8 | `wrappingKeys.withId(id, place)` answers null | `EncryptionKeyMissingError` |
| 9 | The grant does not open | `EncryptionKeyRejectedError` |
| 10 | The commitment computed from `D` differs from header bytes 24 to 55 | `EncryptionKeyRejectedError` |
| 11 | Chunk `i` does not open | below; else `ChunkVerificationError(key, i)` |
| 12 | The last 16 bytes do not open as the end mark at counter `n` | below; else `CorruptedObjectError` |

Checks 0 to 7 need no key. No length that the store claims sizes a buffer: check 4 bounds a chunk to 16 MiB, and a range read asks for at most 16 MiB at a time and grows its answer as they open. In a mode other than `required`, a record with no seal entry that passed check 0 is an unencrypted object, whatever hints it has.

**When 11 or 12 fails**, the record is read again. If the object is gone, the read ends with `ObjectNotFoundError`, also when a byte has been handed out. If its seal entry or `L` changed and no plaintext byte of this read has been handed out, the read starts over, four times at most. If a byte has been handed out, the read never starts over: it ends with `ReadError` (the object changed while it was read) when the entry or `L` changed, else with the row's error.

**A cipher's failure.** `SealAuthenticationError` from `open` is the only thing that means "does not open". Any other exception from a cipher reaches the caller as it is: never as success, never as a damaged object.

- **A whole read** runs 0 to 12 and takes exactly `L` bytes: a body that ends sooner or goes on after the end mark, and an inner range that answers fewer bytes than asked, are `CorruptedObjectError`. A buffered read returns nothing before 12 passes.
- **A streamed read** releases each chunk after its own check and ends with an error when 11 or 12 fails; it never ends cleanly on such a body. It may therefore hand out a true prefix of the object, cut at a chunk edge, before it ends with an error. A consumer that acts on bytes before the stream ends (runs them, unpacks them, applies them record by record, leaves a file behind) acts on a cut object; use a buffered read for anything that must be whole.
- **A range read** runs 0 to 10, then 11 for the chunks that cover the range. It runs 12 only when the range touches chunk `n - 1` or reaches or passes `N`, and then reads the last chunk and the end mark in one inner read and opens both.
- **A proven length** is the frame's `N` after chunk `n - 1` and the end mark have both opened (the end mark alone when `n` is 0).
- **An opened object** (the chunk keys, and `N` once proven) may be kept, by place, etag, `L` and the seal entry's text. Before each use `withId` is asked again.
- **`head` and a listing** run 0 to 7 and answer the frame's `N` as the size. They ask for no key. The size is a claim of the store until a read has proven it.

#### 12. What a streaming reader may rely on

1. A chunk that opened at index `i` is bytes `[i*C, i*C + len)` of the version whose grant was opened.
2. No read returns bytes of another version: another version has another data key or another run table, and a read uses the keys of the one grant it opened.
3. The length is proven only by the last chunk and the end mark; a read that is clamped by the claimed length checks both.
4. Every data chunk is in its final form when it is sealed. A body that is still being written can be read up to its last full chunk, by a reader that knows it is not complete.
5. A chunk key never seals a counter twice, also across a restart of the writer.
6. The chunk size is per object.

#### 13. Why the body is sound

**The goal** is the one the STREAM paper names nOAE (Hoang, Reyhanitabar, Rogaway, Vizár, "Online Authenticated-Encryption and its Nonce-Reuse Misuse-Resistance"): a reader releases a segment only if it is the writer's segment at that position, and accepts an end only where the writer made one. The paper's construction "can be used to turn an nAE scheme ... into a nonce-based OAE scheme", and its Theorem 2 bounds an attacker's advantage against `STREAM[Π, ⟨·⟩]` by the advantage against the nAE scheme `Π` plus `q / 2^τ`, for `q` segments and a tag of `τ` bits, for any encoding `⟨N, i, d⟩` of a nonce, a segment number and a last-segment bit.

**The mapping, line by line.**

| STREAM | This format |
|---|---|
| the nAE scheme `Π` | the cipher |
| the key | one chunk key |
| the message's nonce `N` | fixed: every chunk key seals one message |
| the segmented message | `P_0, …, P_(n-1), ε`: the chunks, then one empty segment. The paper's segmented strings may hold empty components |
| the encoding `⟨N, i, d⟩` | `Z ‖ be88(i) ‖ d`, which is one-to-one in `(i, d)` |
| a non-last segment `i` | `chunk_i`, sealed at `(i, 0)` |
| the last segment | the end mark, sealed at `(n, 1)` |
| the associated data | empty |

So the body of an object written in one run is STREAM's output for that segmented message. Using a last segment that is always empty is what lets a writer seal each chunk when it is full, and gives each plaintext one encoding.

**What the theorem does not cover, and the reason each holds.**

1. **Many keys, one message each.** The theorem is stated for one key and many messages with distinct nonces. Here each object has its own key and one message. The chunk keys are outputs of HKDF under distinct data keys, so each is an independent instance, and the advantages add. This is the usual step; no source was found that writes it down for STREAM.
2. **The frame.** The reader cuts the body into candidate segments by `L`, which nobody vouches for. In the nAE game the only strings that open under a nonce are the ones sealed under it. A wrong cut gives candidates that are not those strings, so a wrong `L` can make a read fail and cannot make it accept other bytes. A range read that opens chunk `i` alone accepts exactly the writer's segment `i`.
3. **The byte length.** STREAM proves the number of segments. The last chunk's tag covers its own length, so the last chunk and the end mark together prove `N`.
4. **Several runs.** A resumed object is sealed under more than one key, each for a stated span of positions. Each key still seals each `(i, d)` at most once (section 6, rule 1), and the table that says which key covers which position is under the grant's tag. The argument is the same, key by key; it is not the published theorem.
5. **The grant and the key schedule** are outside STREAM: section 14.

#### 14. Why the derivations are sound

- **The grant key** is HMAC-SHA-256 under `W` over a label, the cipher's number and a 32-byte salt. That is HKDF's expand step with `W` as its key, which RFC 5869 allows for a key that is already strong: "one can skip the extract part and use IKM directly to key HMAC in the expand step" (section 3.3). `W` is 32 uniform bytes, so nothing is lost. The salt comes from the store, so on a read an attacker may choose it; it is part of the message of a pseudorandom function under a secret key, which is the ordinary case: a chosen salt gives a key unrelated to every other.
- **One message per grant key.** Two grants share a key only if two 32-byte random salts are equal under one wrapping key. The fixed nonce is therefore used once per key, as age does when it wraps its file key under a derived key with a nonce of twelve zero bytes.
- **The object's schedule** is HKDF with both steps, the header's salt as its salt and `D` as its input. RFC 5869 asks that a salt is not "chosen or manipulated by an attacker" (section 3.4). Here the salt is read from the store, but `D` is never used with it before the grant has opened, and the grant's associated data holds the whole header. So the only salts that meet a real `D` are those a holder of the wrapping key sealed with it. `D` is 32 uniform bytes besides.
- **The commitment** is checked each time a grant opens, and a read uses only keys that came from a grant that opened, so one stored object opens to at most one plaintext for every reader that accepts it: the nonces are fixed by position, the associated data is empty, and `D` is fixed by the commitment.

#### 15. What a sealed store does not protect

**Visible** to anyone who can read the store: bucket names and key names; the exact size of every object; content types and the caller's metadata; how many objects there are and when each changed; which wrapping key id sealed which object; the cipher and the chunk size; that two objects are copies; that a move, a key change or a resumed write happened. In a bucket with `maxAge`, `enforceOnWrite` or `EvictionOrder.unreadFirst` that is not cleared at each open, the bucket's state record shows about how many bytes and objects the bucket holds, and when cellar last worked on it. In an `unreadFirst` bucket it also holds marks of which objects were probably read lately; an `oldestFirst` bucket keeps no such marks.

**Possible** for anyone who can change the store: delete an object; put back an older copy with its record, also of an object that was deleted or moved away; change a content type or metadata; change the times, the age stamps and the bucket's state record, and so decide what the lifecycle deletes and keeps; make reads fail; make `head` and the listings show a wrong size, which a read that reaches the end of the object finds; exchange an object with the one that has the same bucket name and storage key in another store opened with the same wrapping key; in a bucket whose mode is not `required`, replace an object with an unencrypted one; and, while the cellar is given an `encryptorFormat`, put an encryptor-format object at any key, where the read returns whatever the application's encryptor accepts. The promise of a `required` bucket holds for a cellar that was given no `encryptorFormat`.

**A body carries no mark of its own.** Without its record it cannot be recognised as sealed, and nobody can open it. In a bucket whose mode is not `required`, a sealed object whose seal entry was lost reads, without an error, as an unencrypted object whose content is the encrypted bytes. Copy and back up the record together with the body.

cellar keeps nothing outside the store, so it cannot tell an older, once-valid copy of an object from the current one; to detect that, the application must remember something where the attacker cannot write. The seal id is the value to remember: `ObjectInfo.seal.id`, trusted only for an object that was then read. The id comes from a `head` and the bytes from a read, and those are two looks at the store. So the comparison finds an older copy only while nobody changes the store between the two: a person who does can show the old object to the read and the current one to the `head`. The id names content against a person without the wrapping key. Every write gives an object a new seal id. A copy, a move and a change of the wrapping key keep it, but for a copy or a move that writes the content again (section 10). `head` only repeats what the record says.

**A store opened without encryption.** After a cellar with encryption has used a bucket, a mark in the store says so, and a cellar without encryption throws `EncryptionKeyMissingError` for the encrypted objects of that bucket. A bucket whose mode is `none`, in a cellar that has encryption, does so with or without the mark. In a store that never had the mark, for example one into which somebody copied the files of an encrypted object, and in a store whose mark somebody deleted, a cellar without encryption reads the encrypted bytes.

**Possible** for anyone who holds a wrapping key: read and write every object at every place that key is answered for, with no proof of who wrote, and write other content with the same seal id. A wrapping key is bytes in the application's memory for as long as the application answers it; a keystore can protect it at rest. The chunk keys of the objects read last, at most 32 for each bucket, stay in memory too. When the application answers null for a wrapping key, every kept chunk key that came through it goes, so after a lock they stay until the next read that asks for that wrapping key. The end of the cellar's `dispose` drops them all. So an id must go on naming the same key bytes while a cellar is open: `WrappingKeys.withId` has the rule.

**A change of the wrapping key is routine hygiene, not a way out of a leak.** A copy of an object onto itself seals the same data key under the new wrapping key. A person who held the old wrapping key and an old record knows that data key: they can still read the content and, with access to the store, replace it with other content that every read accepts. After a leak, write each object again (read it and write it), which gives it a new data key, and then let the application answer null for the old wrapping key: while it answers that key, its holder can make objects that a read accepts.

**Never encrypted.** A volume is stored as its engine writes it, also in a bucket whose mode is `required`. A decrypted file from `materialize` stays until its `dispose()` or, after a crash, until the bucket is next opened with its encryption; it is in the bucket's own folder when the encryption layer was given no `plaintextStore`. cellar's own records, every key whose last segment begins with `.cellar-`, are stored unencrypted in every mode. `Cellar` refuses such a key, and a direct caller of `EncryptedBackend` who writes one gets it stored unencrypted with no error.

**One key, one message.** The format has no defence if one chunk key ever seals two messages: the two then use the same nonces, and a person who sees both can learn about the plaintexts and forge chunks under that key. Section 6 rules it out, and three things hold it: every write draws a new `D`, the sealed stream can be listened to once, and a write that continues after a restart draws a new run salt.

**A rule for a later grant layout:** a wrap that does not prove its maker held a secret must be refused in a `required` bucket.

#### 16. Limits

- `N` is at most 2^48. Under cipher 1 the distinguishing advantage against one object is at most `(N/16)^2 / 2^129`: 2^-77 at 1 GiB and 2^-41 at 2^48 bytes; it reaches 2^-32 at about 2^52.5 bytes, and an application that wants 2^-50 keeps objects below about 12 TB (draft-irtf-cfrg-aead-limits-13, section 6.2).
- An object of 2^48 bytes is 2^36 sealings under one key at 4 KiB chunks, and 2^32 at 64 KiB. NIST SP 800-38D, section 8.3, allows more than 2^32 calls of AES-GCM under one key only when every nonce has 96 bits and is counted, never drawn at random. So the nonce of a chunk stays a counter.
- At 64 KiB chunks, a forgery with a chance of 2^-32 needs more than 2^64 failed opens under cipher 1 and about 2^59 under ciphers 2 and 3 (the same draft's integrity bounds). At 16 MiB chunks it is about 2^51 under ciphers 2 and 3; cipher 1 stays at the draft's own ceiling of 2^64.
- These are the draft's bounds for one key. Each object has a key of its own, and over many objects the advantages add (section 13, item 1).
- At most 33 runs in one object.
- No professional cryptographer has reviewed this format.

#### 17. The self-test

When a cellar with encryption opens, for every cipher given to it; a failure
throws `StateError` naming the cipher, or the hash when step 4 fails, before any
object is read or written.

1. **Behaviour, every cipher.** Seal 33 bytes with 5 bytes of associated data: 49 bytes come back, and the first 33 differ from the plaintext; they open to the input; sealing twice gives the same bytes. The result does not open, with `SealAuthenticationError`, after one bit is flipped in each byte of the nonce in turn, in each of the 16 tag bytes, in a ciphertext byte, or in the associated data; nor under a key that differs in any one byte, each of the 32 in turn. Inputs of 0 and 15 bytes to `open` are refused with `SealAuthenticationError`. An empty plaintext with empty associated data seals to 16 bytes, opens, and does not open with one bit flipped or under another nonce. This step cannot see where a cipher puts its tag: for ciphers 1 to 3 the known answers hold the order "ciphertext, then tag", and for an application's own cipher a sealed chunk is the cipher's output, exactly 16 bytes longer than its plaintext and opened by the same cipher, whose inner layout is the cipher's own.
2. **The lists.** A `seal` and an `open` change none of the lists they are given, and an answer stays as it is when its input is overwritten after the call, and when the next call answers. The same bytes as a view into a larger buffer give the same answers, and a list given again with other bytes in it gives the answer of those bytes. **The key is copied.** Import a key, overwrite the caller's list with zeros, seal: the result equals the one made before the overwrite. **Keys stand alone.** Import the same bytes twice, dispose one key: the other seals as before. What the self-test leaves to `SealCipherConformance`, since no object is at risk from it: an `ArgumentError` for a key or a nonce of another length, and a second `dispose` of one key. It also leaves two things that would cost time at every open: a chunk of more than 4,096 bytes, and many calls at once.
3. **Known answers, ciphers 1 to 3.** Cipher 1: test cases 13 (an empty message) and 16 of McGrew and Viega, "The Galois/Counter Mode of Operation"; cipher 2: RFC 8439, section 2.8.2; cipher 3: draft-irtf-cfrg-xchacha-03, appendix A.3.1; and for each, one full 4 KiB chunk of the vector file by its SHA-256.
4. **The hash, once for each cipher.** RFC 4231, test case 2; and RFC 5869, test case 1 (the first 32 bytes of its output), for the object's schedule.

The bytes of these vectors are copied from the documents and checked by the vector script.

#### 18. Test vectors

Three files, written by `tool/seal_vectors.py` and checked by the Dart code under test; the two share no code. The script uses Python's `hmac` and `hashlib`, the `cryptography` package for ciphers 1 and 2, and PyNaCl's `crypto_aead_xchacha20poly1305_ietf_encrypt` for cipher 3. It also writes the same three texts as Dart strings, for a browser and a phone, where a test cannot open a file: the text of `seal_1.json` in `lib/src/testing/seal_cipher/seal_vectors.dart`, and the other two in `test/vectors/seal_1.dart`. The first is in the package because `SealCipherConformance` replays it for a cipher numbered 1 to 3: the bodies, the end marks and the sealed data keys. The JSON files are for a program in another language, and `test/guards/seal_vectors_guard_test.dart` holds each string equal to its file.

**`test/vectors/seal_1.json`.**

| Input | Value |
|---|---|
| `D`; header salt; `e` | `00 01 … 1F`; `A0 A1 … AF`; 12 |
| plaintext | byte `j` is `j mod 251` |
| `N` | 0, 1, 4095, 4096, 4097, 8192, and 1,052,673 (257 chunks and one byte) |
| at `e` = 16 | `N` of 65,535, 65,536 and 65,537 |
| wrapping key; id; grant salt | `40 41 … 5F`; `k1`; `C0 C1 … DF` |
| place | bucket `photos`, key `user/u1/a.jpg` |
| a second object | the same with header salt `50 51 … 5F`, `N = 1` |
| runs case A | `N = 8193`; run 1 at chunk 1 with salt `B0 … BF`; run 2 at chunk 2 with salt `E0 … EF` |
| runs case B | `N = 8192`; run 1 at chunk 2, which is `n`, with salt `B0 … BF` |
| runs case C | a table alone, with one start of 4,294,967,301 |
| the longest entry | an entry alone: a 40-character id, the grant in cipher 3 over a header of cipher 1, a table of 32 runs |
| hint cases | nine names; names and values of exactly 1,024 bytes, and one byte more; one that does not fit before one that does; a first that does not fit; two-byte characters |
| nonce cases | counters 255; 256; 4,294,967,295; 4,294,967,296; 4,294,967,301; 1,099,511,627,777; each with `last` false and true, for lengths 12 and 24 |
| grant cases | the header of `N = 4097` and the same `D` in three grants of cipher 1: at the first place; at bucket `photos`, key `user/u2/b.jpg`, under the wrapping key `60 61 … 7F` with the id `k2` and the grant salt `20 21 … 3F`; and at a place that is not ASCII, bucket `café🔒`, key `user/€/a.jpg`. The seal id is the same in all three |
| end mark case | under the fixed `chunkKey_0`, at counter 4,294,967,301 |
| frame cases | at `e` = 12: `L` of 0, 15, 16, 17, 32, 33, 4,128. At `e` of 12, 16 and 24: the `L` of `N = 2^48`, and that plus 1. `L` of 2^49 + 1 |

For each of ciphers 1, 2 and 3 and each object case, in hex: the header; `prk`; the commitment; each chunk key; for each of the first three and the last chunks its nonce, its first 16 bytes, its tag and its SHA-256; the end mark; `L`; the SHA-256 of the whole body; the run table; the grant key; the grant's associated data; the grant; the seal entry's text; the seal id.

**`test/vectors/seal_1_refusals.json`**: from the `N = 4097` case of cipher 1 (`L` = 4,145), one stated change each. Each row gives the outcome of a whole read and of a range read of byte 0.

- The body: cut to nothing; cut to 4,112 (the first chunk edge); cut to 4,128; chunk 1 removed with the true end mark kept (also 4,128 bytes); one byte removed from the last chunk; one byte added with `L` raised; one byte added with `L` unchanged; chunks 0 and 1 swapped; one bit of chunk 1 changed; one bit of the end mark changed; the end mark of the `N = 4096` case.
- The header in the entry: `e` set to 13; the version set to 2; the version set to 2 and `e` to 99 (which must be `laterFormat`); a flag set; cipher 9; one bit of the salt changed; one bit of the commitment changed.
- The grant: the grant of the second object; flags `0x05`; layout 2 with a wrong length (which must be `laterFormat`); the id changed by one letter; one bit of the grant salt, of the sealed key and of its tag changed; the place changed to bucket `photo`; the place changed to a bucket with a lone surrogate (`illFormedPlace`: the codec and the layer throw an `ArgumentError`); a header with one bit of the commitment changed and a grant sealed over that header, which opens (`commitment`: check 10 refuses it).
- Runs, from case A: a table added without bit 1; bit 1 without a table; a count of 0; a start of 0; equal starts; falling starts; 33 runs; a start above `n`; two equal salts; one salt bit changed; the end mark sealed under `chunkKey_0`; chunk 2 sealed under run 1's key.
- Names: `cellar.enc.later` added; `cellar.enc.hint` added; `cellar.enc.hint.x` added (which must pass); base64url text with a non-zero unused bit.
- For the layer's battery: a plain body whose record has only `cellar.enc.hint.x`, in a `required` bucket (`UnencryptedObjectError`) and in a `byDefault` bucket (reads as plain); a plain body whose record has `cellar.enc.later`, in both (`laterFormat`); a streamed read whose object is replaced after its second chunk (an error, never a mix).

**`test/vectors/seal_1_resumes.json`**: the writer's rule 3 as rows of (old table, new start, new salt, resulting table): `[(5, A)]`, 5, `B` gives `[(5, B)]`; `[(10, A)]`, 8, `B` gives `[(8, B)]`; `[(3, A), (10, B)]`, 10, `C` gives `[(3, A), (10, C)]`; the same at 3 gives `[(3, C)]`; a new start of 0 is "a new write"; a 33rd entry is "a new write". 2.0.0 has no writer of tables: the rule's code is in the test that reads this file, and the later writer must pass the same rows.

---

## Errors

A failure that can happen at run time is a subtype of `StorageError`, an `abstract final` class that implements `Exception`, and is meant to be caught. A programmer's mistake is an `ArgumentError`, a `StateError` or another real `Error`, thrown before anything is changed and outside `StorageError`. The names stay `…Error` for both.

The family (`lib/src/contract/errors.dart`): `ObjectNotFoundError`, `EncryptionKeyMissingError`, `CorruptedObjectError`, `CorruptedRecordError`, `ChunkVerificationError`, `InvalidHeaderError`, `EncryptionKeyRejectedError`, `UnsupportedEncryptionError`, `UnencryptedObjectError`, `InvalidKeyError`, `KeyTooLongError` (a kind of `InvalidKeyError`, for a call that would create a key over `maxKeyLength` characters, counted with a scope's prefix; checked once, in `StorageScope.checkCreatable`), `KeyConflictError`, `WriteError` and its two kinds `StorageFullError` and `WriteBusyError`, `ReadError`, `StoreOpenError`, `StoreHeldError`, `IncompatibleStoreError`, `PreconditionFailedError`, `VolumeInUseError` and `LifecycleStopTimeoutError`. Every one that names an object carries the key the caller used; `StoreOpenError` carries the system's or the browser's own name and message (a store that cannot open for lack of room is a `StorageFullError`), and `IncompatibleStoreError` carries `found`, `opensOldest` and `opensNewest`, `readable`, and `requiredMinor` and `buildMinor` when a mark's `writer` or `reader` refused.

`CapabilityMissingError`, `ArgumentError` and `StateError` are mistakes of the calling code and are not caught: `on StorageError` does not catch them, and a caller who may meet a missing capability reads `capabilities` first. Because `CapabilityMissingError` is outside the family, a layer that turns a record's key back into the caller's key handles it beside `StorageError` (`rekeyedCapability`), so it names the key the caller used too.

---

### A damaged object

An object whose record cannot be read harms nothing but itself, on every
backend and layer. The promises are the "a damaged object" checks of
`StorageBackendConformance` (`lib/src/testing/storage_backend/damaged_object_law.dart`),
and nowhere else: the conformance runs of cellar's own backends pass the
harness's `damageObject`, but for the phone runner, and
`test/batteries/damaged_record_battery.dart` runs the same
checks for each kind of damage and adds only what they cannot see.

- **A change that needs nothing of the old record never reads it as a whole.**
  Each store has a tolerant reader beside its strict one: `StandingPartRecord`,
  `StandingObjectRow`, `StandingOldObject` for the 1.0.0 rows of IndexedDB, and
  `UpgradeView.standing`. A write, a delete, a copy or a move onto the key takes
  the tolerant one; a read, a metadata change and a condition on the etag take
  `whole`, which throws the read's error.
- **Which errors count** is `isUnreadableInfo` in
  `lib/src/contract/list_page.dart`. A record that a newer build wrote is one of
  them for a listing only: a change refuses it with `IncompatibleStoreError`.
- **The old parts.** IndexedDB frees them by the generation the row still names,
  and sweeps every unnamed generation when it names none (a page with no Web
  Locks has no sweep, so there such parts stay, through a clear too, until a
  page that has them opens the store). The part store
  leaves them to its sweep, since the damage may have taken the mark that
  another record shares them. A record that stands and names no generation stops
  that sweep: any part could be its own.
- **On the filesystem** a metadata file with garbage in it is no damage in a
  bucket with no encryption: the object reads as one without metadata. Where the
  object may be encrypted it is damage, since nothing else can say so. In a
  bucket with encryption, `head`, a read, a copy and a move then throw
  `CorruptedRecordError`, but for an object whose first bytes are a header that
  the given `encryptorFormat` accepts: that one is decrypted. In a bucket that a
  cellar with encryption opened and this cellar does not encrypt, a read, a copy,
  a move and a metadata change throw it (`LockedBackend`). A metadata file that
  the system does not let be read is damage in every bucket. A write over a
  damaged one keeps no `previous` entry, so a crash between its two renames
  leaves the old body without metadata.

## Capabilities

What a backend can do beyond the contract is a value, `BackendCapabilities`
(`lib/src/contract/backend_capabilities.dart`), read from
`StorageBackend.capabilities`. Each field is the object to call, or null:
`volumes` (a `VolumeHost`), `mover` (an `ObjectMover`, which moves an object to
another key as one step of its store and keeps the time it was written: a rename
where the store has one, a copy of the records committed in one step where it
has none) and `storedBytes` (a `StoredBytesReporter`, which says what a backend
did to the stored bytes of its objects, see [Stored-bytes
reports](#stored-bytes-reports)) and `conditions` (a bool: the backend checks
`ifAbsent` and `ifMatch` inside the commit and keeps an `ObjectInfo.etag`, see
[Etags and conditions](#etags-and-conditions)) and `otherWriters` (an
`OtherWriters`, what a backend knows of other instances that change its store,
see [Other writers](#other-writers); the filesystem backend and the raw
IndexedDB store offer their own, the encryption layer its inner backend's
object unchanged, and the in-memory backend and `ForwardingBackend` offer null)
and `verifier` (an `ObjectVerifier`, which checks one object's stored bytes
against the checksum kept with it, see [Checksums](#checksums); the filesystem
backend, `IndexedDbBackend` and `PartStoreBackend` offer their own, the
encryption layer its inner backend's, and the in-memory backend and
`ForwardingBackend` null) and `materializer` (an `ObjectMaterializer`, which
hands out a platform-local handle of an object, see [Materialize](#the-facade);
the filesystem backend and `IndexedDbBackend` offer their own, the encryption
layer its own when its inner backend offers one, and the in-memory backend and
`ForwardingBackend` null) and `persistence` (a `PersistencePermission`, which
reads and requests whether the system may delete the bytes without asking, see
[Persistence](#persistence); `IndexedDbBackend` and `FileSystemBackend` offer
their own, the encryption layer its inner backend's unchanged, and the in-memory
backend and `ForwardingBackend` null), and `leftovers` (a `LeftoverSweeper`, the
sweep a long run offers, offered by the filesystem backend, the raw IndexedDB
store and `PartStoreBackend`, passed through by `ForwardingBackend`, and offered
by the encryption layer over its inner backend's and its plaintext store's) and
`ageStamps` (an `AgeStamper`, which writes an object's
age stamp ([The facade](#the-facade)), offered by the filesystem backend, the
raw IndexedDB store and the part-store engine and passed through by the
encryption layer) and `clearer` (a `StoreClearer`,
`clear()`, which removes every object, every volume and what else the reserved
space holds, strangers included; its doc comment lists what stays: offered by
the filesystem backend, `IndexedDbBackend` and `PartStoreBackend`, and by the
encryption layer, whose clearer clears the inner store and writes the layer's own
mark again). The value is fixed for the life of the backend and built once, in its
constructor.

A capability is an object of its own, never the backend: a class that is an
`AgeStamper` says yes to `backend is AgeStamper` on the instance whose
`ageStamps` is null. So no exported backend implements a capability interface,
and its `capabilities` value is the one place that says what it can do.

`storeAccess` (a `StoreAccessReporter`, `lib/src/contract/store_access.dart`)
says whether this build can use its store now: `free`, `heldByOlderBuild`,
`supersededByNewerBuild` or `readOnlyByNewerBuild`, and reports each change. A
backend on a store that no other build opens reports `free` and never changes.

**The capability law.** This is shape 2 of [The platform law](#the-platform-law),
for backends. A method of `StorageBackend` works on every backend. Anything a
backend may lack is a capability, a field of `BackendCapabilities`, present or
absent. Absence is declared, never thrown from inside an operation, and the
layer the application talks to (`StorageScope`, `Cellar`) turns a call that
needs a missing capability into one error, `CapabilityMissingError`
(`lib/src/contract/errors.dart`), whose `capability` names the field (`conditions`,
`encryption`, `volumes`, `storedBytes`, `verifier` or `materializer`), `backend` names the
stack and `needed` says what asked for it. A backend itself refuses in two
places. One is a volume in a form its host cannot make. The other is a parameter
that asks for a capability it declared absent: a write,
a delete or a metadata change that carries `ifAbsent` or `ifMatch` on a
backend whose `conditions` is false throws the same error, before it changes
anything, through `refuseWriteConditions` and `refuseMatchCondition`
(`lib/src/rules/write_conditions.dart`), and so does a write that carries
`encrypt: true` on a backend whose `encryption` is false, through
`refuseEncryptionAsked` (`lib/src/rules/encryption_asked.dart`). Two walls hold it: `make test-guards`
refuses a `throw UnsupportedError` or `throw UnimplementedError` in `lib/`
outside a `*_unsupported.dart`, and `test/batteries/capability_law_battery.dart`
states, by hand for every stack the runners build, which of the ten abilities a
scope asks for the stack declares (`offers`), serves one small real use of each
it declares through a `StorageScope`, and checks that each one it does not
declare is refused with `CapabilityMissingError` and changes nothing; one of the
ten that silently appears or disappears fails there.

`conditions` is true for `FileSystemBackend`, `IndexedDbBackend` (its
records have etags) and `PartStoreBackend` when its store's `conditions` is
true, and the in-memory test backing, which can be built without it;
`EncryptedBackend` answers its inner backend's and `BackendCapabilities.none()`
has false.

| Backend | `volumes` | `mover` | `storedBytes` | `conditions` | `encryption` | `otherWriters` | `verifier` | `materializer` | `persistence` | `leftovers` | `ageStamps` | `clearer` | `keyLocks` | `storeAccess` |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| `FileSystemBackend` (native) | a host of its own | its own: a rename | its own reports | true | false | its own | its own | its own | its own: `persistent`, or `bestEffort` when `purgeable` and the system cleans that folder file by file | its own | its own | its own | its own: a lock file per key space and stripe | null |
| `FileSystemBackend` (web stub) | null | null | null | false | false | null | null | null | null | null | null | null | null | null |
| `IndexedDbBackend` | a host of its own | its own: records of a new generation, written time kept | its own reports | true | false | its own | its own | its own | its own: a `BrowserPersistence` over `navigator.storage` | its own | its own | its own | its own: a Web Lock per key and space; null where the page has no lock manager | its own |
| `PartStoreBackend` | null | its own: the destination's record, no part copied | its own reports | the store's `conditions` | false | null | its own | null | null | its own | its own when `conditions`, else null | its own | null | null |
| `EncryptedBackend(inner)` | the inner backend's | its own when the inner backend offers one, else null | the inner backend's; null when the inner offers none | the inner backend's | true | the inner backend's | the inner backend's | its own when the inner backend offers one, else null | the inner backend's | the inner backend's and the plaintext store's together | the inner backend's | its own when the inner offers one, else null; clears the inner store and writes its own mark again | the inner backend's | the inner backend's |
| `ForwardingBackend` and its subclasses | null, until a subclass overrides `capabilities` | null, likewise | null, likewise | the inner backend's | the inner backend's | null, likewise | null, likewise | null, likewise | null, likewise | the inner backend's | null, likewise | null, likewise | null, likewise | the inner backend's |
| `InMemoryBackend` (test helper) | null | itself, so the batteries run both of `StorageScope.move`'s paths | its own: the exact reference | true, or false when built without | false | null | null | null | null | null | itself | null | null | null |

`ForwardingBackend` passes its inner backend's `conditions`, `encryption`,
`leftovers` and `storeAccess` through since it changes neither what the store holds nor the
objects' keys and bytes; it does not pass `ageStamps` or `clearer` through, so
a wrapper that needs them must offer them itself; a decorator of your own overrides
`capabilities` to narrow that. It offers no `keyLocks`, since a subclass may
rename keys; `EncryptedBackend` passes `keyLocks` through, since it keeps them.

**A move keeps the time the object was written, on every stack `Cellar.open`
builds.** On the filesystem that time is the file's modification time, which
cellar sets only to step off a tie (see [The filesystem sidecar](#the-filesystem-sidecar)) and a rename carries. In a record store it is a field cellar
itself stores. On IndexedDB a move copies the source's parts to a new
generation, then commits the destination record with the source's `writtenAt`
and deletes the source record in one transaction, and sweeps both old
generations; a crash before that step leaves the source whole and an orphan
generation that the sweep removes, and after it the destination only. In a
part-store engine a move writes the destination record naming the same parts
generation and deletes the source record, copying no part. A move of a
sealed object is the same move, with a new wrapped data key in the record that
it writes, so it keeps the time too. Three moves of an encrypted object write it
anew at its new place, and its time is then the move's: one over a store whose
mover cannot rewrite a record within its move, as an application's own backend
may be, one of an encryptor-format object, and one to a place with another
wrapping key. The move of an unencrypted object keeps the time over every mover,
and every move keeps the object's age.

**Move.** `StorageScope.move` calls `capabilities.mover` when the backend
offers one, and copies then deletes the source when not; both go through the
scope's error wrapper, and `Cellar.move` announces the same keys either way.
A move that copies or writes the object again gives the destination the source's age stamp;
an object with no stamp ages from its store date, which new bytes do not keep,
so the destination gets that date as its stamp. With a trusted source such an
object has no age yet: after the move it ages from the first trusted time it is
given, at the move or at a later pass, and never from its store date. The scope
hands this rule to the encryption layer's mover (`AgeKeepingMover`), which knows
when it writes the object again and stamps in that commit, so no move reads a head for it.
`ObjectMover`'s promise: afterwards the destination holds the object with its
content type, metadata and last-modified time and the source holds none (a move
writes no bytes, so the time the object was written stays, as it does for a
metadata change); a crash leaves the source,
the destination or both, never neither, and never a destination that holds one
object's bytes with another's metadata; a missing source throws
`ObjectNotFoundError` naming it and changes nothing; the key rule of a write
applies to the destination, and a refused move leaves the source as it was.
`EncryptedBackend` opens the source's wrapped data key, seals the data key again
for the destination, and the store's own move writes the new one inside its
commit (`MetadataRewritingMover`, which every store of cellar's own offers), so
no body is opened. Over any other mover the layer copies the stored bytes beside
the new wrapped data key and then deletes the source. A move or a `copy` to a
place with another wrapping key reads the content and writes it again, sealed
under a new data key ([Writing](#10-writing) says why). A place with no wrapping
key throws `EncryptionKeyMissingError`, and nothing moves. A `copy` writes the
stored bytes beside a wrapped data key of its own in the same way. An
unencrypted object is the inner backend's move, and an encryptor-format object
is sealed at the destination and then deleted at the source. Held by
`test/batteries/sealed_transfers_battery.dart` and, for the promise above, by "the mover
   capability" group of `move_law.dart` (every backend that
offers one), the "move over …" groups of `batteries/scope_battery.dart` (one
result whether the stack renames or copies), "The mover" group of
`batteries/stack_battery.dart`, `batteries/move_time_battery.dart` (the time,
the records left, over a part store on the VM and over IndexedDB, plain and
encrypted, in Chrome), the "a move" group of
`platform/web/indexed_db_commit_battery.dart` (the requests of the commit, and
a commit that aborts) and the move laws of `batteries/part_store_battery.dart`
(the record kept, no part copied).

`ForwardingBackend` (`lib/src/decorators/forwarding/forwarding_backend.dart`)
is the public base for a decorator of one's own: it forwards the whole
contract to `inner`, and it obeys the ownership law like the other
decorators. Its `dispose()` marks the wrapper disposed and never touches
`inner`, so every forwarded member then throws `StateError` while `inner`
keeps working for whoever built it.

Two rules:

1. **A wrapper computes its value from its inner backend's, and never offers
   what it cannot deliver.** A wrapper that does not understand a capability
   offers null for it. A wrapper that changed the bytes a volume holds would
   not offer the host.
2. **The full constructor asks for every capability 2.0.0 has.** Each of
   those fields is required, so a backend or a wrapper does not compile until
   it decides to offer or hide each one. A capability added after 2.0.0 is an
   optional parameter that defaults to not offered, so a wrapper written
   before it keeps compiling and hides it.
   `BackendCapabilities.none()` is the answer of a backend that offers
   nothing, and `ForwardingBackend` takes `conditions`, `encryption`,
   `leftovers` and `storeAccess` from its inner backend. `make test-guards`
   refuses an `is` test that names one of the backend classes it lists
   (`EncryptedBackend`, `FileSystemBackend`, `ForwardingBackend`,
   `IndexedDbBackend`, `PartStoreBackend`) in the facade's code, outside the switch
   (`test/guards/facade_code_guard_test.dart`, rule 4). No guard covers an
   `is` or `as` test on a capability type such as `VolumeHost`.

To add a capability, follow the recipe in [`UPDATING.md`](UPDATING.md).

### Stored-bytes reports

A size limit that is kept as writes happen needs a bucket's stored bytes
without a walk. `capabilities.storedBytes` (`lib/src/contract/capabilities/stored_bytes.dart`)
lets the store that performs a mutation say what it did, and the lifecycle
runner keeps a total from those reports between walks.

**The quantity.** Stored bytes are exactly what `listPage` answers as
`ObjectEntry.storedBytes` for a key, on the same backend at the same moment:
the body's size on the filesystem, an IndexedDB object's stored record size,
a part-store record's size, and the ciphertext size through the encrypted
layer. A key that a listing does not return (a sidecar, a write temp, a part,
a hidden decrypt temp, a volume) has none and is never reported. A report of 0
means no object, so an empty object is the same as none in a total.

**The law of a report.** There are three reports: a notice,
`StoredBytesChanging(key, before)`; `StoredBytesChanged(key, before, after)`;
and `StoredBytesUnknown(prefix)` for objects whose keys begin with a raw string
prefix and changed by an amount the backend did not measure.

- A notice is made inside the key's commit queue, after `before` is read and
  before the first step that can change what a listing answers for the key
  (the sidecar commit and body rename; the record commit or its delete; the
  put of a part-store record), synchronously. The queue is not
  reentrant, so a report is made from inside the routine that holds the key.
- Every notice is closed, on every path: by `changed` once the commit point
  has passed (`after == before` when the mutation failed before it and nothing
  changed), or by `unknown` when the backend cannot say what happened, as
  when the source of a move cannot be checked after the rename. A failure
  after the commit point still closes with what is true. A move gives a notice
  for each of its two keys.
- A mutation that changes nothing a listing answers and never starts a commit (a
  refused key, a failure before `before` is read) makes neither. A delete of a
  key that does not exist makes neither on the filesystem and over a part store;
  on IndexedDB it makes a notice and closes it with 0 before and after.
- The closing `changed` is made before the mutation's future completes,
  synchronously. A caller that awaits a write and then asks a listener's total
  sees the write in it.
- Reports for one key arrive in the order the mutations committed, and each
  one's `before` is the previous one's `after`, unless another instance or a
  delete of a prefix changed the key between the two: the size is read inside
  the key's commit queue, never before it.
- A prefix delete and every other change of objects that is not measured
  report `unknown` before the work starts and again after it ends,
  also when it fails part way, so a count that began in between is spoiled by
  the second.
- A listener that throws does not fail the mutation and does not stop the
  other listeners; the error goes to `Zone.current.handleUncaughtError`.

Nothing relies on when a listing changes relative to a report. A layer over a
backing that goes on working after its record is visible (a store whose
`write` returns later than the record can be read, as the slow part-store
harness models) reports later than a listing can show the change, and the
notice, which names the key before the first visible step, is what a walk
relies on.

**Who reports what.**

| Layer | Operation | Report |
|---|---|---|
| `FileSystemBackend` | a commit at a key (write, writeStream, copy's destination, move's destination) | a notice with the body file's size read in the queue before the sidecar commit, and `changed` when the commit ends: the new size once the body is renamed, the old one when it failed before |
| | `move`, the source | a notice with the notice of the destination, closed by `changed(source, size, 0)` once the source name is gone, or `unknown(source)` when another file holds the name afterwards or the name cannot be checked |
| | `delete` | a notice with the size from the stat, closed by `changed(key, size, 0)` once the body file is deleted |
| | `deletePrefix` | `unknown(prefix)` before the work and after it, also when it fails part way |
| | the volume operations | nothing: a volume is no object, and no listing shows a change of one |
| `IndexedDbBackend` | a write, `replaceMetadata`, `copy` or a move's destination | a notice with the record's size before the commit, closed by `changed` when the transaction commits (the old size when it aborts or fails before) |
| | `move`, the source; `delete` | a notice, closed by `changed(key, size, 0)` in the same place |
| | `deletePrefix` | `unknown(prefix)` before the work and after it; `clear` reports `unknown('')` |
| `PartStoreBackend` | a commit (write, writeStream, copy, a move's source and destination) or delete | a notice with the record's size before the commit, closed by `changed` when it commits (the old size when it fails before), or by `unknown(key)` when the store cannot say what stands at the key |
| | `deletePrefix` | `unknown(prefix)` before the work and after it; `clear` reports `unknown('')` |
| `EncryptedBackend` | all | the inner backend's, without notices and changes of a hidden record (`isStateKey`), the layer's own mark among them |
| `StorageScope.storedBytes` | all | with a key prefix `p`: notices and `changed` for a key under `p/` with the prefix stripped, others dropped; `unknown(q)` as `unknown(q without p/)` when `q` begins with `p/`, as `unknown('')` when `p/` begins with `q`, else dropped; a notice or `changed` of the bucket's record (see the lifecycle section) is always dropped |

Stamps, leftover sweeps, tombstones, sidecars, temps and `materialize` report
nothing, and neither does `replaceMetadata` on the filesystem and over a part
store.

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

**What a report cannot see.** A rename that the operating system hides from a
directory read running at the same moment, are seen only by the next walk. The
writes of another process or browser tab are seen through [Other
writers](#other-writers).

Held by `batteries/stored_bytes_battery.dart` (the reports of every stack, the
law, the scope's mappings; with `platform/native/file_system_stored_bytes_battery.dart`
for the silence of volumes, every notice closed and a report made exactly when
the listing changes at every point where a filesystem operation fails, and
`platform/web/volumes_battery.dart` in Chrome),
the "the stored bytes it knows" and "a layer that reports after its record is
visible" groups of `batteries/lifecycle_battery.dart` (the runner, a walk beside
writes and its inexact cases, over its slow part store whose calls return a few
turns after their record is visible), the "the timer"
group of the same file (the stepped timer), and
`batteries/stored_total_model_battery.dart` (seeded random sequences compared
with a fresh walk, over the slow stack too).

### Other writers

A second instance on one store (another tab, process or isolate) writes without
telling the first, so a total kept from one instance's reports is false the
moment the other commits. `capabilities.otherWriters` (`OtherWriters`,
`lib/src/contract/capabilities/other_writers.dart`) lets a backend say so: `commitToken()` answers a
number that is different from the last answer when another instance has
committed since, `settle()` completes when every commit counted before the last
`commitToken()` is visible to a listing. A commit of this instance, whether it
succeeds or fails and however many are in flight, never changes the token. A
backend that cannot tell offers null, and the runner then works as it does for
one writer.

**Where the count lives.** On the filesystem it is the number of commits in the
commit counter (`.cellar/clock`, **The commit counter**), which every commit raises under the
clock's lock; the backend subtracts the commits it made itself, so the token is
the commits of the others. On IndexedDB it is the `commits` row of the
`reserved` store, raised inside the transaction of every commit: `write`,
`writeStream`, `replaceMetadata`, `delete`, `deletePrefix`, `copy` and `move`,
and of every change of a volume's place; never by a put of a part of a fill, and
never by a write that only puts or removes a tombstone. The record of the
lifecycle runner is no object: a commit whose only records belong to the state
key leaves the count alone.

**Why the filesystem needs `settle()`.** A filesystem commit counts before its
change is visible, and holds its stripe lock from before it counts until after
its change. An instance that reads the count and then passes through every
stripe lock has waited for every commit that had counted. A commit that counts
after the read shows as a different token later. IndexedDB counts and shows a
commit in one transaction, so its `settle()` completes at once.

**Own commits on the web.** The instance counts its own completed commits when
their transactions complete, and `commitToken()` reads the record through a
`readwrite` transaction that writes nothing. Transactions whose scopes overlap
run in the order they were created, and every counted commit opens the
`reserved` store, so every commit created before a `commitToken()` has
completed, and been counted, before the `commitToken()` reads, and none created
after it has: neither a commit in flight nor a failed one (never counted, since
it never completes) changes the token.

**The runner.** Each bucket keeps the token at which its known total was proven.
A walk takes a token, settles, reads its pages, takes a token again, and is exact
only if the two are equal; `countBytes` asks for the token before it answers from
the known total, and walks when it differs. With `enforceOnWrite` each instance
holds its own view of the size, its last walk plus its own changes, within the
limit: with several instances the bucket can pass its limit by what the others
added since this instance's last walk, and the timer's pass, which always walks,
corrects it.

**Limits.** Without file locks (`onNotice` of the filesystem backend says so) the
count is not exact. A scope with a key prefix hears of commits under other
prefixes, a false alarm that costs a walk. An engine's writes to a volume are
never counted. A change of a volume's place is, although no listing shows it: a
false alarm too.

**Owed cleanups.** When another instance reads a key, a commit cannot remove
the old parts while a reader holds the generation, and the cleanup it owes is
refused. A part-store engine keeps the generations it could not remove and
deletes them when its last reader lets go. On IndexedDB a removed generation
whose lock was held stays for the next sweep, which takes its lock with
`ifAvailable` and deletes its parts once the reader or handle has let go. A
cleanup that cannot run leaves the store as it was; a later sweep removes it.

Held by `platform/native/file_system_other_writers_battery.dart` and
`platform/web/indexed_db_other_writers_battery.dart` (the count, own commits that
fail or are in flight, the state record, the reserved record and the records
that sort after it), and
`batteries/two_writers_battery.dart` (a known total against a fresh walk with a
second instance, and two writers that each enforce a limit, a pass of either
leaving the bucket within it, on the filesystem and in Chrome).

### Persistence

A browser may delete everything an origin stored (IndexedDB and the origin
private file system together, so every bucket and every volume) when the
device is short of space, and Safari does it after seven days of use without
a visit, until the origin is granted persistence (`navigator.storage.persisted()`
and `persist()` of the WHATWG Storage standard). `capabilities.persistence`
(`PersistencePermission`, `lib/src/contract/capabilities/storage_persistence.dart`) is how a
backend says so: `state()` asks the system each time, since a grant can be
revoked, and `request()` asks it to grant and answers what holds afterwards,
a refusal being `StoragePersistence.bestEffort`, never an error.

`IndexedDbBackend` offers a `BrowserPersistence`
(`lib/src/backends/indexed_db/browser/browser_persistence.dart`, pure Dart) over the two
calls it reads from `navigator.storage` of the global scope: a missing
`persisted` (no secure context, an old browser) is `unknown`, a missing
`persist` (a worker) leaves `bestEffort` as the answer of `request()`, and a
call that throws is `unknown`. The encryption layer passes the capability through
unchanged, since it does not change where the bytes live; `ForwardingBackend`
offers none, and a subclass that wants one overrides `capabilities`.

`Cellar.persistence` and `Cellar.requestPersistence` answer what the bucket's
backend says, and `unknown` when the backend offers no `persistence`; they
never throw `CapabilityMissingError`. `FileSystemBackend` answers from its
`purgeable:` argument: `bestEffort` for a folder under a cache root that the
system cleans file by file, `persistent` otherwise. Cellar never requests
on its own: a browser may show a prompt and grants more readily inside a
user's action, so the application chooses the moment.

Held by `batteries/persistence_battery.dart` (every row of the browser's table
against fakes, a revoked grant, the facade over a fake permission and through
the decorators, and `lastingStorageIsBestEffort`, the decision of the notice,
over fakes), the persistence ability of `batteries/capability_law_battery.dart`,
`platform/native/file_system_persistence_battery.dart` and
`platform/web/indexed_db_persistence_battery.dart` (the answer equals the
Storage API's, read directly, in Chrome).

### Checksums

A checksum notices corruption: a bad sector, a write the filesystem tore. It
is a CRC-32 (`lib/src/foundation/crc32.dart`) of the
bytes as the layer stores them, so under encryption it is of the ciphertext.
It does not say who wrote the bytes or whether two objects are equal, and
cellar offers no content digest: the digest of an encrypted object's plaintext
kept beside it would say what the object is.

**Where the CRC lives.**

| Stack | Place | Form |
|---|---|---|
| `FileSystemBackend` | `crc32` of the `body` of the sidecar's current entry (**The filesystem sidecar**) | eight lower-case hex digits |
| `IndexedDbBackend` | the `crc32` field of the `objects` record | eight lower-case hex digits |
| `PartStoreBackend` | the `crc32` field of the object's record | eight lower-case hex digits |
| `EncryptedBackend` | none of its own: the inner backend's checksum is of the ciphertext it stores | |

The field name `crc32` carries the algorithm, as the sidecar's field does: a
stronger checksum later is another name, and an old object is never misread.

**When it is computed.** Only for a bucket with `BucketConfig.checksum`, as the
bytes pass: `FileSystemBackend(checksum:)`, `IndexedDbBackend(checksum:)` and
`PartStoreBackend(checksum:)` take the flag. The filesystem has one more
case that is no flag's: a body written with a content type or metadata is
walked for a CRC, since its sidecar holds one anyway. A write of an object with
no metadata, in a bucket with no checksum, runs no CRC pass over its bytes: that
is the cost rule, held by `platform/native/file_system_checksum_battery.dart`,
which counts the walks over a body.

**The cost on the filesystem.** The flag adds the CRC pass over the bytes and
one field of the sidecar. It adds no file, no flush and no rename, since every
commit writes a sidecar: a write is `renames: 2, flushes: 3` with the flag and
without it, and with metadata too. A `copy`, whose body the operating system
copies, takes the CRC from the source's entry when that entry names a body of
the source's size and the source is still the same body after the copy, and
reads the new temp once otherwise; a `move` carries what the source's entry
holds. The sidecar of an object with no metadata is a sidecar as cellar writes
one (`Sidecar.isWrittenByCellar`), and the leftover sweep treats it like any
other. Crash safety is the sidecar's own: the checksum is written with the
identity of the body it names, so a kill at any point leaves the old object or
the new one and `verify` never reports damage for either. On IndexedDB the CRC
is one field of the `objects` record committed with it; in the part-store engine
one field of the record, at no further cost.

**`verify`.** `ObjectVerifier.verify(key)` reads the stored bytes once and
compares. `FileSystemBackend` reads the CRC-32s its sidecar commits, the current
body's and the previous one's, each with the size that body had, and takes the
bytes' CRC-32 and size from the body. The bytes are named when a committed CRC
matches them at their size. The entry of the body holds no CRC (an object with
no checksum, or no sidecar): `noChecksum`, also when the entry beside it holds
one, which is of other bytes. A size that matches no committed body, or a CRC that
matches none, is `CorruptedObjectError`. The time of the body is not part of
the rule, so a file another program rewrote, with any time, is corrupted, never
`noChecksum`. On IndexedDB and over a part store `verify` walks the stored
parts and compares the record's `crc32`, so any changed part is caught.

**The checksum promise.** In a bucket with `checksum`, for every object whose
entry holds a CRC-32, a whole read with `verifyReads` and `verify` return the
bytes the store committed for that object or throw `CorruptedObjectError`,
whatever any time says. A bucket with `checksum` takes no outside writers. Two
CRC-32s answer two questions, and the code keeps them apart. `committedCrc`
answers which checksum the entry's committed bytes have, whatever the time: the
read rule uses it, and a commit that walks no bytes (a metadata change, a move)
carries it into the sidecar it writes. `crcIfSame` answers what the file's
CRC-32 is when the entry names the body by size and time, which needs no read:
the commit path uses it for the `previous` identity, and never hashes the file
it replaces. A restore does nothing to the checksum: its times move,
and the committed CRC still names the bytes. `crcOfCopy` is the
committed one for a copy of the body, which has the size the entry names: a
checksum taken from the copied bytes would call the copy of a damaged object
whole.
After a mismatch it stats again: another size or modification time means the
object was replaced meanwhile, and the check starts over, at most four times;
the same identity is `CorruptedObjectError`, whose `cause` names both values.
Those four checks hold no lock, since one would hold the key for the length of a
large file. An object that changed in each of them is checked once more under
the key's stripe lock, and only one that still changes there is a `ReadError`. A
record with no `crc32` is `noChecksum`, and a missing part stays the error it
is. `Cellar.verify` and `StorageScope.verify` call it, and throw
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
the read stands. On IndexedDB the parts read are compared with the record's
`crc32`, and over a part store the parts of the record's generation are.

**The plaintext store of an encrypted bucket** that `Cellar` builds under
`.cellar-plaintext/` never gets either flag: it holds decrypted handles, which
its sweep at open clears once the instance that made them is gone.

**Held by** `batteries/checksum_battery.dart` (every stack: the operations,
one changed byte, no checksum, the flag turned on and off over a store, the
verified reads, the key overwritten while a read or a verify holds it) over
`PartStoreBackend` over `MemoryPartStore` with and without encryption in both
runners, the filesystem over a folder, the volatile disk and under encryption,
and IndexedDB; `batteries/checksum_cellar_battery.dart` for the facade and a
bucket end to end; `platform/native/file_system_checksum_battery.dart` for the
cost, the crash safety with the flag on (`forEveryKillPoint`,
`forEveryCrashState` and `forEveryThrowPoint` over a first write, an overwrite
and a move) and the four-attempt bound; and the same-key and stored-bytes
batteries, run once more with the flag on over the filesystem and the
part-store engine.

---

## Volumes

Cellar stores **objects**: bytes that land whole and are never edited
where they sit. Some things an app keeps are not objects. A database, a
model file — an engine opens them where they are and rewrites them as it
goes. A **volume** is cellar's second kind of space: a managed place in a
bucket that an engine keeps open and rewrites in place. Cellar gives it a
place and a lifetime and never reads or writes what the engine keeps in it.
No object operation, listing, count, lifecycle pass or stored-bytes report
reaches a volume, and a volume and an object may have the same
key: they are two spaces.

`Volume` has three forms today, and is not sealed, so that a minor can add
one. `VolumeDirectory`
carries the absolute path of a folder the engine names its own files in.
`VolumeIndexedDb` carries the name of an IndexedDB database cellar owns for
the key, which an engine with an IndexedDB-backed virtual filesystem opens.
`VolumeOpfsDirectory` carries the path of a folder of the origin private file
system, which an engine running in a worker opens. A caller asks for a form
with `VolumeForm` (`directory`, which is one of the two folder forms, or
`indexedDb`) in `Volumes.create`; `Volumes.forms()` answers what a bucket's
store can host, and a form it cannot host throws `CapabilityMissingError`. A
volume of a bucket under the cache root is refused with `ArgumentError`.
A consumer switches on the type exactly once, where it opens the engine;
everything above that holds a `Volume` and names no platform.

`VolumeHost` is the capability: `create` (makes the volume at a key when there
is none, does nothing when it exists), `keys` (by raw prefix, sorted), `size`
(null for a key with none), `delete`, `copyTo`, `moveTo` and `forms` (what the
store can host now). It is deliberately NOT part of `StorageBackend`
— a remote object store cannot host a space an engine holds open, and the
`StorageBackend` contract is what every backend can honor. A caller finds the
host by reading `backend.capabilities.volumes`: the host, or null.
`FileSystemBackend` and `IndexedDbBackend` each offer a host of their own, a
small object and not the backend, since the backend's `delete` is an object's.
`EncryptedBackend` and `ForwardingBackend` are not hosts: each offers the host
of what it wraps, the same object, or null when that has none. `StorageScope`
throws `CapabilityMissingError` for `volumes` on a null.

**The contract.** A delete or move of a volume either succeeds, or throws
`VolumeInUseError` having changed nothing. It never waits on an engine. Close
every engine on a volume before you move or delete it; cellar does not
coordinate with an engine that has the volume's files open. On Windows cellar
refuses with `VolumeInUseError` while a file of the volume is open. On other
systems it does not promise to see the engine. After a move within one
filesystem, the files the engine has open are the volume at its new key, and a
file the engine creates by its old path fails. After a move to another
filesystem the engine writes into files that are gone when it closes, and a
volume copied while the engine wrote may be damaged. After a delete it writes
into files that are gone when it closes. A volume created later under the old
key is never touched by it, and a folder it makes again at its old path is not a
volume. Two things carry that last sentence. Each volume, and each move, gets a
folder with a new random name, so cellar never makes the old name again. An
engine can make it again, so a folder is a volume by the file `made` that cellar
writes last in it, never by its name alone.

**Fencing by incarnation.** Each time a volume comes into being it gets a
random incarnation id (16 hex digits from `Random.secure()`), which is part of
what the engine is given. A delete removes the incarnation, and a later `create`
makes a new one with a new path or a new database name, so an engine that was
still open on the old one can never touch the new one. That is why a delete
needs no lock held for the life of an engine: an operating
system lock is held only for the length of a commit.

**Volumes bypass encryption and most settings.** The engine owns the bytes
and reads them through its own handle, so `EncryptedBackend` offers the inner
host as it is. A bucket's location, backup flag and `keyPrefix` apply to a
volume; its size limit, eviction, durability, encryption, checksums and
etags do not. An app that needs the contents encrypted asks the engine to
encrypt them.

**The doors and the bulk operations.** `Cellar.volumes` and
`StorageScope.volumes` answer one small object, `Volumes`, with `create`,
`forms`, `listKeys`, `size`, `delete`, `copy` and `move`; on a `Cellar` each
takes `bucket:` (and `copy` and `move` `toBucket:`), and on a scope those are
null. `copy` and `move` of one key are volume operations and do not look at
objects, and the object `copy` and `move` do not look at volumes.
`deletePrefix`, the empty prefix included, deletes objects only and leaves
volumes and the reserved space alone, at the `Cellar` and scope level and in a
backend. `clearOnOpen` of a cellar with a `keyPrefix` removes the objects and
the volumes under the prefix, and nothing else: other cellars may keep theirs in
the same bucket. `clearBucket`, and `clearOnOpen` with no `keyPrefix`, clear the
whole store through `capabilities.clearer` when the backend offers one: every
object, every volume and what else the reserved space holds, strangers included,
except what `StoreClearer` lists as staying; a stack without one deletes its
objects and the volumes it knows. `moveBucket` (its
`filter` sees volume keys too) and `copyPrefix` and `movePrefix` carry the
volumes under the prefix after the objects. A volume that refuses
(`VolumeInUseError`) does not stop the rest: the others are done, and one error
names those that stayed. Any other failure ends the operation at once, with
every volume it did not reach where it was; an object part that fails leaves the
volumes untouched.

### File names

A volume may fold case (the default on macOS and Windows, and Android's shared
storage), take `aux.txt` for a device, or strip a dot at the end of a name. So a
key is never used as a path: `format/file_system_names.dart` gives every key its
file names and reads them back, and nothing else builds a name from a key.

| Key segment | File name | Rule |
|---|---|---|
| `sunset` | `sunset` | small letters, digits, `.`, `-` and `_` stay |
| `aA` | `a!a` | a capital is `!` and its small letter |
| `My File` | `!my!_20!file` | any other character is `!_` and two hex digits for each UTF-8 byte |
| `v1.` | `v1.!` | a dot at the end gets `!` |
| `aux.txt` | `!!aux.txt` | a device name gets `!!` in front |

A dot in front is escaped too, so no key can name `.cellar` or leave the bucket.
A name over 245 characters is cut into nested folders joined by `!-` markers. The
reverse is strict: a name that no key gives belongs to someone else, is never
listed and is never removed by itself. The names on disk have their own order,
which a listing follows and no caller may rely on.

**A store of 1.0.0** has the keys themselves as names. The first open renames
them (`format/file_system_names_rung.dart`) under every lock, before anything is
read, and then writes the format mark. It runs in phases with one flush after
each (folders, bodies, sidecars), because a disk may keep a later rename and lose
an earlier one; a kill or a power cut at any point leaves a store that the next
open finishes. A name the system refuses to rename (no room, a read-only volume,
a file another program holds) does not stop the open: `os/kept_names_os.dart`,
the one layer that knows of such names, shows it under its new name, reads and
deletes it under the old one, and tries the rename again at a write; the mark
waits until none is left. The walk of every open also finds a plain name an older build
wrote after the upgrade. Two keys that a folding volume had already merged under
1.0.0 stay one object: nothing on the disk tells that there were two.

Held by `test/format/file_system_names_battery.dart`,
`test/platform/native/key_names_battery.dart` and
`test/platform/native/names_rung_battery.dart`; the door
(`os/spec_checked_os.dart`) refuses to create any name the spec does not list,
in every test and in production.

### The per-backend truths

The one place the two backends genuinely differ.

| | Filesystem (native) | IndexedDB (web) |
|---|---|---|
| where a volume lives | `<bucket>/.cellar/volumes/<key>/.v<16 hex>/`, a folder where no key can lie (a key segment starts with a letter or a digit). It holds the file `made`, whose presence makes it a volume, and the folder `data`, whose path the engine gets | a database `{bucket db}__volume__{16 hex}`, or for the form `directory` a folder `cellar-volumes/d-<db>/v<16 hex>` of the origin private file system; each is registered as a `volumes/<key>` row of the `reserved` store |
| `create(key)` | under the volume lock (`.cellar/locks/10`): find a `.v…` folder with a `made` under the key, and make its `data` again if the engine removed it; else create `data`, then `made`, flush both with their folder chain, and look again. More than one (only possible without file locks) answers the first by name | one transaction reads the record and puts a new one when there is none |
| creates storage | the folder `data`; the engine names its files in it | the folder; a database is made by the engine |
| `delete` | under the lock, rename the incarnation folder to `.cellar/trash/<id>` in one step, flush, and remove the key's empty folders; after the lock, remove the trash folder. A rename that fails because a file is open (Windows) throws `VolumeInUseError` with nothing changed. The key's `.v…` folders with no `made` that hold at most `data` go after it, and one that cannot go is left for the sweep | one transaction removes the record and puts a tombstone for the database, then the delete of the database or the folder is asked and never waited for |
| `move` in a bucket | one rename of the incarnation folder to a new incarnation under the destination key | one transaction re-keys the record: nothing is copied |
| `move` to another bucket | the same rename; across filesystems, a copy that commits and then a delete of the source | a copy that commits, then a delete of the source |
| `copy` | copy every file into `.cellar/staging/<id>/`, flush, rename it into place as the destination's incarnation. Every source file's size and modified time are taken before and after, and a change fails the copy with `VolumeInUseError` and removes the staging folder. A link (a junction on Windows too), a pipe, or a file that its path does not reach (Linux takes a name that is no text) fails it with a `WriteError` that names it: a copy never leaves one out in silence, since a move to another filesystem then deletes the source. Links are asked for with `linksUnder`; no listing shows them | a tombstone for the new database first, a whole-database copy (stores, key paths, auto-increment, indexes, keys and values), then one transaction puts the destination's record and removes the tombstone. Nothing tells that a database is in use. A folder is copied file by file; its files' stamps are taken before and after, and a change fails the copy with `VolumeInUseError` |
| `size` | the bytes of the files under the incarnation, without `made` | a cursor walk over the records of the database, or the bytes of the folder's files; paid here and nowhere else |
| what a crash leaves | `trash/` and `staging/` hold only what cellar put there; the sweep at open empties `trash/` at once and `staging/` once its owner is gone; a file the sweep cannot remove waits for the next sweep; with no file locks another instance's `staging/` goes at the opening step alone. A `.v…` folder with no `made` that holds at most `data`, from a create that was cut or an engine that made its old path again, goes at the open with the key folders it empties | a tombstone, whose database or folder the sweep at open deletes again, without the open waiting for it; a copy's only once no instance holds its Web Lock (a day old where there are no Web Locks) |
| time, commit count, stored-bytes report | no time and no stored-bytes report; each change of the volume's place counts one commit | the same; a write that only puts or removes a tombstone counts none |

Rules that follow from the table:

- **Close the engine before deleting or moving its volume.** On Windows an open
  file makes the call throw. On POSIX the engine's open files stay open: after a
  delete, or a move to another filesystem, they are gone when the engine closes
  them, and after a move within one filesystem they are in the moved volume. A
  file it creates by its old path fails. On web the browser deletes the
  database when the last connection closes, and a tab that closes first leaves
  a tombstone for the next sweep.
- **`size` of an IndexedDB volume is a byte count, not the engine's notion of
  file size.** It sums every record of every object store: a record counts as
  its `byteLength` when it is an ArrayBuffer or a view of one, as its UTF-16
  code units times two when it is a string, and as zero otherwise. A virtual
  filesystem keeps a file's contents in one store and its bookkeeping in
  another, and both are counted. Zero means the engine has not created the
  database yet.
- **A folder with no marker is nobody's volume.** `keys`, `size`, `create`,
  `copy` and `move` do not see it. The open's sweep looks for one with no lock,
  and removes what it found under the volume lock, taken without waiting. Every
  `create` holds that lock from its first folder to its flush, and a copy or a
  move brings in only a folder that has its `made`, so under the lock such a
  folder is no `create` in flight. It goes only when it holds nothing, or the
  folder `data` alone, empty or written: that is what a cut `create` and an
  engine's own `mkdir` leave, and a store of 1.0.0 can hold an object elsewhere
  in it. So an old folder in which the engine also wrote beside `data` is never
  cleaned up. A lock another instance holds, or an open file
  on Windows, leaves the folder for a later open. Without file locks nothing
  proves it, so the folder goes only in a sweep that was given a deletion time,
  after 24 hours in which nothing in it changed. The opening has no such time.
- **Without file locks two instances can create one key twice.** Each makes a
  whole volume, then looks again and answers the first by name. They answer the
  same one when each wrote its marker before the other looked. Otherwise the
  instance that answered first can hold a path that every later call passes
  over. Only a lock closes this, and the notice about missing locks says so.
- **The key check counts the key, never the path.** `checkCreatable` allows 320
  characters of key, whatever folder the bucket lies in. Cellar's own calls open
  the longest path on Windows through the long form of `winApiPath`. An engine
  that opens the plain path has the Windows limit of 260 characters: measured
  under a temp folder of 53 characters, a key of 138 small letters is the longest
  whose `app.db-journal` such an engine opens.
- **On IndexedDB the registry row is the marker.** An engine that opens a volume
  again after it was deleted, or moved to another bucket, can make its database
  or folder again, empty. No row names it, so cellar never takes it for a volume,
  and nothing removes it.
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
  removes a delete's leftovers (`trash/` on the filesystem, a delete's tombstone
  on web) at once, since nobody uses them. A copy that is being filled belongs
  to another instance that may be running now: its staging folder (its owner's
  file lock) and its tombstone (the copy's Web Lock) are removed only when no
  instance holds them. Where there are no locks, a staging folder goes at the
  opening step and never during a run, and a tombstone on web once it is over a
  day old, by the time a deletion may believe. A copy swept while another
  instance still fills it (possible only without locks) fails instead of
  committing: on the filesystem the rename into place finds the staging folder
  gone, and on web the commit transaction finds its tombstone gone, and either
  is a `WriteError` for the destination key with no volume put there.

Held also by `platform/native/file_system_volume_concurrency_battery.dart` (a copy
in flight against another instance's sweep, the rule without locks, no lock held across a
copy or a removal, a source that vanishes) and, on web, the "a copy in flight",
"the sweep of tombstones" and "the schema" groups of
`platform/web/volumes_battery.dart`.

Held by `platform/native/file_system_volume_marker_battery.dart` (what makes a
folder a volume, an old path made again, the sweep of folders with no marker, two
instances that create one key), `platform/native/file_system_volumes_battery.dart` (the fence, one
incarnation under a race, that objects never see a volume, the operations and
the copy net), `platform/native/file_system_volume_crash_battery.dart` (a kill or
a power cut at every step of a create, a delete, a move and a copy over the volatile
disk), `platform/native/file_system_volume_bulk_battery.dart` (the bulk
operations and the refusal), the "A stack over a backend with no volumes" group
of `batteries/stack_battery.dart`, and `platform/web/volumes_battery.dart` in
Chrome.

---

## The facade

`Cellar` composes everything. Construction is synchronous; `open()` is
the explicit async step that does the real IO (bucket directories,
backup attributes, tombstone sweep, `clearOnOpen`). Same lifecycle for
every constructor:

- **`Cellar(name, buckets, …)`** — the platform default backend per
  bucket: `FileSystemBackend` on native, `IndexedDbBackend` on web
  (built by `default_backend/`). Native roots are CALLER-SUPPLIED via `roots:
  StorageRoots(persistent:, purgeable:, noBackup:)` — required at open(). The
  core never guesses locations: no HOME/XDG/APPDATA conventions, no
  plugin asks, no environment reads. A native open() without roots
  throws one teaching error (pointing at cellar_flutter for Flutter
  apps, explicit roots or a `FileSystemBackend` through
  `Cellar.withBackends` for everyone else). Web ignores roots —
  IndexedDB has no directories. Finding an app's folders belongs to
  `cellar_flutter`'s `openCellar`, never to the core: see
  [How and where](#how-and-where).
- **`Cellar.withBackends({...})`** — ready-made backends per bucket
  (the low-level kit's entry; caller disposes what it provided). A folder
  of your own is a `FileSystemBackend` per bucket here, and an encrypted
  bucket an `EncryptedBackend` with a `plaintextStore` of its own. With
  `encryption:`, `encryptionModes:` gives the mode of each bucket, and one it
  does not name is `required`. An `EncryptedBackend` built for another
  bucket's name, and one beside `encryption:`, are refused with an
  `ArgumentError`.

Decorator application per constructor: `Cellar(name:)` and
`Cellar.withBackends` apply `EncryptedBackend` when `encryption:` is configured.
A bucket with no encryption layer goes under `LockedBackend` when its store
holds the encryption mark, when that mark cannot be read, or when the cellar
encrypts other buckets, so the stored bytes of an encrypted object are never
handed out as its content. Native files go straight to disk; on web,
`IndexedDbBackend` stores each body as parts in the `parts` store and one
`objects` record, which is invisible above it. A `PartStoreBackend` over a
capped `PartStore` is the stack for another backend that caps a value; compose
it yourself and pass it to `Cellar.withBackends`. A 1.0.0 hand-built
`ChunkedBackend` stack opens through `ChunkedBackendUpgrade`.

The structural model — two organizational concepts:

- **Buckets** divide data by category. A bucket is a NAME with
  optional rules attached (`BucketConfig`: lifecycle, encryption
  mode, backup opt-out). Names match `[a-z][a-z0-9_]*`; `system_`
  is reserved; validated at construction. Backends know nothing about
  buckets — the facade holds one `StorageScope` per bucket and
  routes by the optional `bucket:` parameter (present on every data
  method; defaults to `defaultBucket`). Cross-bucket operations
  (`copy` and `move` with `toBucket`, `copyPrefix` and `movePrefix` with
  `toBucket`, `moveBucket` with optional key filter) stream through the
  facade, carrying metadata. A move onto the same key in the same bucket
  (`move`, with or without `toBucket`) does nothing to the object and
  announces nothing, and a missing object still throws `ObjectNotFoundError`:
  a move that copies then deletes would, on one key, delete the object.
  `moveBucket` onto the same bucket throws `ArgumentError`. A `move` within one
  bucket is a rename where the backend offers `capabilities.mover`; with
  `ifAbsent` it is a copy then a delete. A `move` into another bucket and
  `moveBucket` are always a copy then a delete, because two buckets are two
  backends: their cost is the object's bytes twice, whatever the backends are,
  and a crash between the two steps leaves the object in both buckets.
  `movePrefix` renames each object inside one bucket where `capabilities.mover`
  is offered, and elsewhere copies each object and deletes its source with
  `ifMatch` on the etag the copy read, so a write that lands on the source
  meanwhile is never lost; a move that stops partway leaves every object at its
  source or at its destination, never in neither. `moveBucket` walks the source
  with `listPage`, a hundred keys at a time, and moves and deletes each key a
  page returned: a page promises every object that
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
  into `read()` unchanged. `clearBucket` deliberately ignores the
  prefix (clearing is a bucket-level op; per-tenant cleanup is
  `deletePrefix('')`, which honors it).

**Lifecycle.** Per-bucket `Lifecycle(maxBytes, maxAge, clearOnOpen, runInterval,
purgeable, canEvict, onEvicted, enforceOnWrite, evictTo, order)` with
`Lifecycle.cache(...)` and `Lifecycle.scratch()` shortcuts. One background timer
per cellar asks for a pass on every bucket with a `maxAge` or `maxBytes`;
`runLifecycle()` asks for the same pass on demand, for every such bucket or for
one; `shrinkTo(bytes)` runs a one-off pass that evicts the oldest objects until
the bucket holds at most `bytes`, with no age rule. `purgeable: true` (the
`cache` default) puts the bucket's folder under `StorageRoots.purgeable`, and
false under `StorageRoots.persistent`, on every native platform. A bucket with
`excludeFromBackup` goes under `StorageRoots.noBackup` instead when the app gave
one, unless its folder is already under `persistent`. What the system
does with its cache folder is the platform's: iOS and Android may delete it
under storage pressure. It has no effect with `Cellar.withBackends` and on web.
Cellar's own rules run everywhere regardless; the system's deletion is never the
load-bearing story.

*A pass* walks the store's own entries with their information (past a layer
that would add to them, `StoredEntries`: a pass counts stored bytes and ages,
and what `canEvict` and `onEvicted` hear of an object comes from a head), and never calls
`list` or `listPage`. It adds each entry's `storedBytes` to a total, so
`maxBytes` counts what the bucket takes in the store, an encrypted object's
stored size included. With information the walk carries each object's age
stamp, `ObjectInfo.agedFrom`, on every stack: on the filesystem the walk reads
one sidecar per object for it, the cost the [age stamp](#the-facade)
measures below.

*The age stamp* is the time cellar counts an object's age from, never
`lastModified` while a trusted source is given. It lives beside the object (in
the filesystem's sidecar, the IndexedDB record, the part-store record) and
`AgeStamper.stamp` writes it at a pass without changing the object's etag,
rev, `lastModified`, bytes, metadata or stored-bytes reports; a backend that
offers no `ageStamps` keeps none and ages by `lastModified`; with a
`trustedNow` it leaves an object without a stamp alone, and `Cellar.open` says
so once through `onNotice`, naming the bucket. The layer over a 1.0.0 chunk
store offers the stamps of its current store, on the etag a caller sees; it
refuses one for an object still in the old layout, which the drain moves and a
later pass stamps. With a
`trustedNow`, a write is stamped with the source's latest answer plus the time
since it came: the larger of what the monotonic clock and the wall clock say. A
stamp is an upper bound of its write's time, or absent. So a write gets no stamp
when the source has not answered in this run, and none when the two clocks
differ by more than five seconds (`stampClockTolerance`): the monotonic clock
stands still while Android, Linux and most browsers sleep, and the wall clock can
be set, so nobody knows then how long ago the answer came. Not covered: a sleep
and a wall clock set back by the same length, within the tolerance, between two
answers; and the time an answer took to arrive, at most the three seconds a pass
waits for it. On the web the monotonic clock is `performance.now()`, in a page
and in a worker; a pass that hears an answer T stamps an object with no
stamp, or with a stamp later than T, with T and keeps it in that pass; a stamp
written while the cellar had no `trustedNow` is believed as it is; a pass
that hears no answer leaves such an object alone, even when it believes an
earlier answer, since a stamp must never be earlier than the write; it still ages
the objects whose stamp is not later than the time it believes; and `lastModified` is never read
for age. Without a trusted source the
bucket's record keeps `believed`, the highest time any pass has used as
`deletionNow`; a write is stamped with the later of the device's clock
and `believed`; an object with no stamp ages by `lastModified` as before; and a
pass that meets a stamp, or an unstamped `lastModified`, later than both the
device's clock and `believed` resets its stamp to the later of those two and
keeps it in that pass. A pass writes at most 256 stamps
(`_ageStampsPerPass`, `eviction_pass.dart`): with a trusted source an unstamped
object is never aged, so the rest wait for later passes. Without a trusted
source a `maxAge` pass also ages against the observation stamp: the time an
earlier observation saved, never a reading seen for the first time, so a clock
set forward ages nothing by the jump and a clock set back is believed at once.
The size rule orders candidates by `(age stamp, lastModified, key)`. The age
stamp is the entry's `agedFrom` when it has one, else its `lastModified`. It
ranks an entry dated after the pass's time as dated at it (the trusted time for
a stamped entry when there is a trusted source). The record that keeps the saved
times and `believed` is written for every bucket with a `maxAge`.

**The cost of the stamp**, measured on 2026-12-17 on an Apple M4 Pro, 48 GiB,
macOS 27.2.1 (load average 8.4), Dart 3.14.0, on a real folder: 10,000 objects
of 10 bytes in 10 folders, each with a content type and metadata, all stamped
fresh under a trusted source at a fixed clock: the median of ten runs after one
warm. Before is the pass that walks without information; after is the pass
that walks with information, one sidecar read per object:

| Arm (10,000 objects) | Walk without info | Walk with info | Added |
|---|---|---|---|
| a `maxAge` pass, none evicted or stamped | 126.8 ms | 364.8 ms | 238 ms |
| a `maxBytes`-only pass, under its limit | 134.1 ms | 388.7 ms | 255 ms |
| the bare walk without information | 121.7 ms | 127.4 ms | 6 ms |
| the bare walk with information | 356.1 ms | 363.8 ms | 8 ms |

The method: `tool/bench/age_pass.dart`, run on the tree and on the pass that
walked without information, each on its own fresh folder (the two bare-walk
arms in that bench measure the walk alone). Both passes pay the sidecar read
per object, because a `maxBytes` pass orders by `agedFrom` too; the bare walk
without information costs the same either way.

Any other entry may become a candidate: the pass keeps the 8,192 oldest it has
seen, ordered by `(age stamp, lastModified, key)`. Among objects of equal age
no order is promised; the code settles it by key, so objects written at one
instant come out by key. After the walk, when the total is over `maxBytes`, the pass evicts
candidates oldest first until the total is at or under the target (`evictTo`,
which is `maxBytes` unless set; see below). When candidates run out with the
total still above the target, it walks again. It ends when the total is at or
under the target, when a whole walk removed nothing, or when the store refused
eight deletes in a row (`RefusalRun`); the next pass then goes on past those
keys. Memory is one page, the candidates, the keys whose eviction failed, up to
1,024 keys that changed during the walk (`maxTouched`) and, with `canEvict`, the
heads it asked about, whatever the bucket holds. Held by the "bounded memory and
order" group of `test/batteries/lifecycle_battery.dart`, which runs the pass
with a page of three and four candidates and counts the walks, and by its "the
walk" group, which proves no call to `list`.

*What an eviction decides on.* An eviction checks the object's time and etag, not its size, so a rewrite that keeps the time and changes only the size is evicted on the rule's old facts, since a listing carries the stored size and a head the logical one, which differ on decorated backends.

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
more than it held. The first pass after an open that found no saved estimate,
and the first after a change the backend could not measure, has no estimate and
uses the count bound alone. A walk that left a candidate out for the need, and
whose candidates then failed to delete, walks again: the failed keys are skipped
from then on, so each such walk moves the pass forward. No queue of candidates
is kept between passes: it would save a walk only when a pass leaves candidates
unused, which is when the bucket is small and a walk is cheap, while a large
bucket uses them all. The candidates are a binary max-heap by `(age stamp,
lastModified, key)` whose top is the newest entry held: an offer costs a
logarithm of the entries held, however the listing orders the bucket (a sorted
list took up to eight thousand moves per offer when the listing returned newer
objects first), and one sort when the walk ends puts what is left in eviction
order. The "candidate set" group of the lifecycle battery holds it against a
plain statement of the rule over 200 seeded offers, and bounds 200,000 offers
newest first to a second.

*Two numbers per bucket.* `known` is the total when the runner can prove it
equals a walk. `estimate` is the total as far as the runner can tell: every
walk sets it, exact or not, every `changed` report moves it, and it is null only
before the first walk when no saved record gave one, after an `unknown` report,
after a walk during which one arrived (what that walk counted may be gone), and
when a report would take it below zero. When `known` is not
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
pass that fails goes to `onLifecycleError` with a null key, once, and the next
growing write asks again. The target of such a pass is `evictTo`, or nine
tenths of `maxBytes` when unset: a bucket evicted exactly to its limit would
walk for every write after that, while the gap lets one walk buy room for a
tenth of the limit (with an `evictTo` equal to `maxBytes`, a walk for every
write over the limit, which the lifecycle battery counts). `Cellar.open`
throws `ArgumentError` for `enforceOnWrite` or `evictTo` without `maxBytes` and
for an `evictTo` outside 0 to `maxBytes`, and `CapabilityMissingError` for
`storedBytes`, naming the bucket in `needed`, when its backend reports no
stored bytes, before any pass or clear runs.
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

*An object the listing could not read* (an entry with a null `info`) is never
judged by its entry, whose size and time may be unknown (0 and 1970). The pass
reads its head: when that fails, the object is kept, reported once for the pass
and skipped for the rest of it.

*An eviction* looks at the object again first. An object that is gone is not
announced and no longer counts. An object whose `lastModified` is not the
one the walk saw was rewritten, and it is kept and still counted. The
pass deletes an object on the etag of the head it judged, then announces it to `Cellar.changes` and
to `Lifecycle.onEvicted` with its reason (`maxAge`, `maxBytes` or
`shrinkTo`) and the key the caller wrote. A delete that fails is reported
through `onLifecycleError` once for the pass, the key is skipped for the rest of
it, and its bytes stay counted, so newer objects are evicted in its place; a
pass stops after eight failed deletes in a row. After eight questions in a row
that `canEvict` left with no answer in time, a pass asks no more and keeps what
it would have asked about, and the next pass goes on after them
(`UnansweredRun`). `canEvict` is asked before an object becomes a candidate or
is evicted for age; a kept object still counts toward the limit, so a bucket
whose objects all stay ends over the limit without an error. A `canEvict` that
throws, or gives no answer within three seconds, keeps its object, and the error
goes to `onLifecycleError` with the object's key. An `onEvicted` or an
`onLifecycleError` that throws fails nothing: the error goes once to the zone's
uncaught-error handler, and the pass goes on. Held by the "the walk", "bounded
memory and order" and "Lifecycle callbacks" groups of the lifecycle battery,
which run over the in-memory backend, `PartStoreBackend` over `MemoryPartStore`
and the encrypted layer.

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
(`lib/src/foundation/key_hash.dart`), written in the package because the bits are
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
(`shrinkTo` included), reach the bucket's own target, the one
`rulesOf(bucket).target` (`eviction_pass.dart`) computes: `evictTo`, else nine
tenths of `maxBytes` with `enforceOnWrite`, else `maxBytes`. That is one
turnover of the bucket, so a `shrinkTo` to a small size does not clear the
recency. A bucket with no `maxBytes` (only `shrinkTo` ever evicts for size
there) turns over at the stored bytes it held when the pass began: the estimate
before the walk, else that walk's total, never under one. An object read at
least once in two turnovers stays. A turn also happens inside a pass, when its
walk skipped a marked object, evicted every candidate, and the bucket is still
above the target: the pass turns the marks and walks again. A pass makes at most
two such turns, and after the second it ignores marks until it ends, so a mark
never holds a bucket over its limit. The bound of each loop: a walk ends with
the backend's cursor; a pass makes at most two walks for a turn, and after the
second turn no walk skips an object, so the walks that follow are the ones that
the rule of the pass above already bounds (each removes an object or moves past
a failed delete). Marks that every object holds therefore end a pass within
three walks.

*What is approximate, and in which direction.* A bit is chosen by a hash, so
an object nobody read can share a bit with a read one and stay too until the
bit ages out: the order keeps too much, never too little, and an object that
was read is never evicted early. It is not a least-recently-used order. It
says nothing about which of two read objects was read last, only that each was
read in the last two turnovers. It resembles the generations of recency that
multi-generation page reclaim keeps, and claims no more than that.

*The record.* A bucket whose eviction order is `unreadFirst`, or that sets
`maxAge` or `enforceOnWrite`, and not `clearOnOpen`, keeps one small object through its scope's backend at the key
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
null,"lastPassAt":N or null,"witnessed":true or false,"believed":N or null}`; a
record that does not parse, or gives sets that are not `bits` bits, is ignored
and replaced by the next save, and one with a higher `v` is ignored and left as
it is.

A field added to a bucket's record at `v: 1` must be one whose absence means a
later deletion, never an earlier one, because a build that does not know the
field drops it when it rewrites the record; a field whose absence could delete
earlier needs a higher `v`, which older builds leave untouched and do not use.
Held by the "a field a later build adds to the bucket's record" group of
`test/batteries/later_minor_cellar_state_battery.dart`.

`Cellar.open` loads it for each bucket that keeps one: the marks and
`turnBytes` as they were, and `estimate` and `objects` as the runner's
estimate only, never as the known total, since nothing proves they equal a
walk. After a restart `enforceOnWrite` therefore needs no counting walk,
`Cellar.storedBytes` still counts once, and every walk corrects the estimate.
A load that fails is reported through `onLifecycleError` and is not an error of
`open`. The runner saves as the bucket's own exclusive job, like a pass: at
`Cellar.dispose` before any backend is disposed, when something changed, and
while the cellar is open `stateInterval` (five minutes) after the first change
since the last save, by a one-shot timer armed only when there is something to
save, in steps of `timerStep`. A failed save goes to `onLifecycleError` with a
null key and is tried again after the next change. A process that dies
without closing leaves the last saved record: marks a few minutes old and an
estimate that misses what was written since. That is what a hint is.

Held by `batteries/key_hash_battery.dart` (fixed vectors, and 10,000 random
keys against a `BigInt` implementation, on the VM and in Chrome), the
"unreadFirst" groups of `batteries/eviction_order_battery.dart` (the order, the
turns, the other rules, what a read is, the size of the marks),
`batteries/eviction_order_model_battery.dart` (100 seeded random traces against
a plain statement of the rule with exact marks, over the in-memory backend and
a part-store stack), `batteries/state_scope_battery.dart` (the hidden record, over
every stack), `batteries/state_record_battery.dart` (round trip, restart with
`enforceOnWrite`, stale and damaged records, the save timer, close), and
`platform/native/file_system_state_battery.dart` for a real folder.

*One pass at a time.* A bucket runs one pass at a time. A pass asked for
while one runs marks that one more is wanted, however many ask, and each of
those callers completes when that extra pass has ended. The passes, counts and
saves of a bucket stand in one queue (`BucketLedger.jobs`), and an entry leaves
it only when its last call of the store has ended. `Cellar.dispose` stops the
timer and lets nothing more into the queues but one last save of each bucket,
which decides at its own turn whether the record changed. It returns when every
queue is empty and every sweep has ended, before any backend is disposed, so no
call reaches a backend once it has returned. A pass looks at the closing flag
before each page and each eviction. The queues and the sweeps of all buckets are
waited for together, five seconds at most: then the rest is released, no job
that waits begins a call, and `dispose` throws `LifecycleStopTimeoutError`. Slow
jobs of one bucket share those seconds. The backends the cellar built are then
disposed side by side, each once and each within five seconds, so the dispose
takes ten at most, and of several failures the caller gets the
first in the order lifecycle, layers, backends, plaintext stores. A
pass that fails as a whole is reported through `onLifecycleError` with a null
key on the timer and retried at the next tick, and is thrown to the caller of
`runLifecycle` or `shrinkTo`. Held by the "one at a time, and close" and "one
more pass, never two" groups of the lifecycle battery.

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
but the writer's. `dispose` waits for the backend call that a pass has in
flight, and for no longer than those five seconds.

*What no test holds.* A failed `open` disposes the backends the cellar built
(never those of `Cellar.withBackends`), but no test sees it: a disposed
backend of the cellar's own cannot be reached from outside, so the failed-open
tests cover the `withBackends` origin by what they leave behind
(no timer, `open` works again), and none covers `Cellar(name:, roots:)`.

**Materialize.** `materialize(key)` returns the platform's notion of a usable
handle, a sealed `MaterializedObject` of two types: a `MaterializedFile` on
native (`path`; a hard link of the stored file when unencrypted and shared, so
nothing is copied), a `MaterializedUri` on web (`uri`, a Blob URL of the stored
bytes, or for a decrypted object of a private file) — with
`decrypt`/`privateCopy` axes, `isSnapshot` saying whether it is a copy that
stays until dispose, and `dispose()` as the caller's end of the deal. Deleting
or overwriting a key never invalidates a live handle. The full per-backend
behavior matrix lives on `ObjectMaterializer.materialize`'s doc comment. A stack
whose `capabilities.materializer` is null (the in-memory backend, a
`PartStoreBackend`) hands out no handle: `StorageScope.materialize` and
`Cellar.materialize` throw `CapabilityMissingError` for `materializer`.

On the filesystem a handle lives at `.cellar/handles/<instance>/<n>/<name>`:
one instance folder per backend object, one folder per handle, the key's last
segment as the name, letter case included, since no other file is in the
folder. A segment the name rule changes for another reason (a device name, a dot
at its end, a name cut into pieces) keeps its stored name. A shared handle is a hard link; `privateCopy: true` is a
copy there. Neither takes a lock: a link names the old file or the new one,
each whole. An instance folder is named by its object's owner (see Owners in
the file system's leftovers), and the sweep of another object removes it, with
its links, once that owner is gone: its file lock is free. Where the system
has no file locks, the folder goes at the opening step of another object, and
never during a run.
Where links are refused on
Linux and Android (Android refuses them to apps), the handle is the path of
a descriptor the backend keeps open, `/proc/<pid>/fd/<n>`: a snapshot, with
no folder or sweep, and the kernel closes the descriptor when the process
dies. Where the filesystem makes no links on any other system, the handle is
the stored file itself, `isSnapshot` is false, and `onNotice` says so once.
The limits: where there are no file locks, a live instance's handle folder
can be removed when another instance opens the store, and the
names of its handles go with it (a file it already has open or mapped is not
affected); a descriptor path means nothing to a
process of another user and carries no extension. The descriptor case runs on Linux and
in the Android emulator (`make test-device`). Held by
`test/platform/native/file_system_handle_battery.dart`.

On the web a handle of an object as it is stored is the Blob URL of one Blob
made of the object's stored parts: no byte is copied, and it reads at any
size. The handle holds the shared lease of the object's generation until its
`dispose()`, so a write, a delete or a sweep leaves the parts it shows in
place. An object that the 1.0.0 layout still holds is moved first; when there
is no room for that, the handle is a Blob of a copy of its bytes.

A decrypted object has no stored bytes to show, so its handle is a file of the
origin private file system at `cellar-handles/d-<db>/<instance>/<n>`: one
folder per backend object, `<n>` counting from 0. `materializeStream` writes
the bytes into the file as they arrive, then hands out a Blob URL of it. A
browser reads such a file back at any size, which a Blob built in memory does
not: in headless Chrome a Blob of 512 MB or more failed to read, and a file
did not at 3 GB. The file is the handle's own, and only its `dispose()`
removes it, so a write or a delete of the key leaves it as it was.
While a backend object has such a handle it holds the Web Lock `cellar h <db>
<instance>`. The sweep at opening asks for the lock of every other instance
folder under `cellar-handles/d-<db>/` with `ifAvailable`: when it is granted
the instance is gone, and the sweep removes the folder while it holds the
lock; when it is not, the instance is alive and stays. No clock or age decides
it. The files use the origin's storage while their handles are held. A page
with no `navigator.storage.getDirectory`, no `createWritable` on a file
handle, no Web Locks, or one that refuses them (a `SecurityError`,
`NotSupportedError` or `TypeError` on first use) falls back to a Blob in
memory, decided once per backend object and told once to `onNotice`; such a
Blob may not be readable above a few hundred megabytes. `createWritable` needs
Chrome 86, Firefox 111 or Safari 26, which is why the fallback exists. The
sizes above are Chrome's; the suite runs both paths in every browser. Held by
`test/platform/web/indexed_db_blob_battery.dart`.

The plaintext of an encrypted object never goes among its bucket's objects.
`Cellar(name:, roots:)` gives each encrypted bucket on native a store of its own for it,
`.cellar-plaintext/<bucket>/` under the cache root of `Cellar(name:, roots:)`
(`<cache>/<name>/`), or under the `plaintextStore` of an
`EncryptedBackend` in `Cellar.withBackends`: a `FileSystemBackend` that asks the
system to leave it out of a backup, and that the bucket's `list`, stored total
and `bucketNames` never show. A decrypted handle is a file in that store's
handles folder, made by the store's own `materializeStream`. The instance that
made it owns it under the store's owner lock: its `dispose()` removes the file,
and a sweep removes it once that instance is gone. A shared handle is
one decrypt of one version of the object, held by the callers of one instance; a
later version of the object gets a handle of its own, and the fill checks the
etag after it reads, so a write that landed in between starts the materialize
again. Two instances on one folder each decrypt their own copy. Where an engine
builds the encryption layer itself (`Cellar.withBackends`), the caller gives it
a `plaintextStore` of their own. Without one, the layer hands its
plaintext to the inner backend's `materializeStream`: the decrypted file is then
in the bucket's own handles folder (`.cellar/handles/`), so a backup of the
bucket's folder can hold it. After a crash a decrypted file stays until a sweep.
The opening step of the encryption layer sweeps the plaintext store, and so does
the layer's `capabilities.leftovers`; a file goes once its owner's lock is free.
An age counts only when the owner's file is missing: the decrypted file then
goes once nothing has changed for 24 hours, in a sweep that was given a time. A
sweep that fails at the opening fails no call, and the periodic sweep tries
again. A cellar opened without `encryption:` and a bucket with
`EncryptionMode.none` build no plaintext store, so they sweep none. On the web
the bucket's own store makes the file, and the first operation of that store
starts the sweep and does not wait for it. Where the system has no file locks,
the opening of a second instance removes a file that the first still holds. A
shared handle is given only to a caller for whom the application answers a
wrapping key. The layer's own hidden mark (`.cellar-state-encrypted`,
`lib/src/rules/key_validation.dart`) is left out of listings, stored totals and
reports. A version 1.0.0 leftover in the bucket, a decrypted temp under the
reserved marker with the source `decrypt-fresh`, or with no metadata at all when
a kill came before its metadata file, is removed by the encryption layer's
opening step (`lib/src/decorators/encrypted/format/encrypted_ladder.dart`,
through the frozen reader `format/from_1/encrypted_from_1_leftovers.dart`),
which looks for such leftovers in the plaintext store too and then writes the
mark; later opens find the mark and walk nothing. The cost is one sentence: an
encrypted object is decrypted again at the first `materialize` after its last
handle was disposed, which is the price of leaving no plaintext at rest. On the
web the handle is a file of the page's private file system, or a Blob where the
page cannot make files, and it lives until its `dispose()`. Held by the
plaintext handles group of `test/platform/native/plaintext_handles_battery.dart`
and the encryption groups of `test/platform/native/cellar_at_path_battery.dart`.

**Changes.** `changes` is a broadcast stream the facade adds to after
each mutating call returns — `KeyChanged` for one key, `PrefixChanged`
for a prefix delete, clear or bucket move — carrying the unprefixed key
and the resolved bucket, so a reader matching with `touches(key,
bucket:)` re-reads for itself. A lifecycle pass announces each key it
evicted, on the timer's tick as well as `runLifecycle()`, so a pass
that deletes nothing wakes nobody; the volume operations announce nothing,
since a volume is no object and the facade never writes what an engine keeps
there. A `deletePrefix` or `clearBucket` announces its prefix; `clearOnOpen` runs
before the cellar is open and announces nothing. A call that fails announces the events of its success when one of its
changes was made, or may have been: `ChangeSteps` (`cellar_change.dart`) follows
each commit of the call, so a refusal at the first object of a `movePrefix`
announces nothing and the same refusal at the second announces both prefixes.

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
| `support`, `support-write` | Check `tool/support.yaml` against the lists written from it (the jobs of `checks.yml`, the `check:` line, `docs/SUPPORT.md`); write them again. |
| `analyze-example` | Analyze the example's two packages, which use `cellar_ciphers`. It fails, and says why, where that package cannot be had. |
| `archive`, `archive-write` | Hold the files and the size of the archive pub would upload to `tool/archive.tsv`; write the size again. The release uploads the file that `archive` checked. |
| `needs-write`, `seal-vectors` | Write the README's blocks from `tool/needs.yaml`, and the seal format's test vectors with their Dart copies. |
| `test-example` | Run the tests of `test/example`, which hold the output of `example/main.dart` to `test/example/expected_output.txt`. |
| `verify-example` | Build `example/main.dart` as a release program with its native library, run it, and hold what it prints to the same file. |
| `hooks`, `format`, `clean` | Local helpers; no workflow calls them. |
| runner | In a workflow, the GitHub machine a job runs on. In the tests, a file under `test/runners/`. |
| platform | In a gate or a workflow, an operating system or a pub.dev platform tag. In `lib/src/`, one system or the browser: the folder `os/platform/` holds what one system alone does, and `CellarOrigin.platform` is a cellar over the platform's own backends. |

### Workflows

| Workflow | Trigger | Kind |
|---|---|---|
| `checks.yml` | Pull request to `dev` or `prod` opened, pushed or reopened; Mondays at 03:00 UTC and the 1st of each month on `dev`; manual dispatch | Generated by `make support-write` from `tool/support.yaml`: a `plan` job, the static jobs, one rows job per class, and the gate, `gate: Checks into <base>` on a pull request, one of its two required checks |
| `pull-request.yml` | Pull request to `dev` or `prod` opened, pushed, reopened or edited | Thin caller: the title, the commits' authors, the promotion chain and the rules of the base branch. Its gate, `gate: Pull request into <base>`, is the other required check |
| `debug-ssh.yml` | Manual dispatch | Local: opens an SSH session to a runner through a `whuppi/ci` action |
| `upgrade-check.yml` | Daily at 08:00 UTC; manual dispatch | Thin caller; its `pins` input keeps the Flutter pins (see `docs/UPDATING.md`, **Flutter version pinning**) |
| `release.yml` | A push to `dev` or `prod` that touches `CHANGELOG.pre.md` or `CHANGELOG.md`; manual dispatch | Thin caller: the shared workflow runs `make archive` on the stamped tree before the tag and uploads that file |
| `triage.yml` | An issue opened; a pull request opened or pushed (`pull_request_target`) | Thin caller |
| `retry.yml` | A `Checks` run completes (`workflow_run`) | Thin caller |
| `unattended-failures.yml` | Daily at 09:00 UTC; manual dispatch | Thin caller: one issue labelled `ci-unattended-failure` while the newest scheduled `Checks` or `Cross-version` run is red |
| `cross-version.yml` | A push to `dev` or `prod` that touches `CHANGELOG.pre.md` or `CHANGELOG.md`; Mondays at 03:00 UTC; manual dispatch | Local: runs the released 1.0.0 against this tree on Linux, macOS and Windows |
| `auto-close.yml` | Daily at 09:00 UTC; an issue labeled or commented; manual dispatch | Thin caller |
| `labels.yml` | A push to `dev` that touches the repository's own extra label file or the workflow itself (a new `whuppi/ci` pin changes it); manual dispatch | Thin caller: syncs `whuppi/ci`'s label tables plus the repository's own extra label file, when it has one |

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
  `test/runners/web_runner_test.dart` in the browser `BROWSER` names, Chrome by
  default, which is what a local `make check` runs. The rows of `checks.yml`,
  generated from `tool/support.yaml`, run it in each browser the rows name,
  Safari on macOS, the one system that has it. The rows are the record of what
  is run and at which version; no version is repeated in a doc.
- **A browser test never skips by engine.** A difference between engines is
  written as an expectation, so every browser row runs the same tests. A
  test that skips itself says why, by what the stack under test can do.
- **A browser row that ran nothing is red.** `dart test` exits 0 when every
  test was skipped. whuppi/ci's `web_report_check.dart` reads the run's report and
  fails the target unless every suite ran in the browser the row names and
  at least one test ran and passed; it prints each skip reason with its
  count.
- **What a CI machine needs is the row's, never the Makefile's.** Firefox
  asks the user before it grants persistence and waits for the answer, so
  the row's `firefox: true` answers that prompt; Safari is driven through
  `safaridriver`, which the row's `safari: true` switches on, and which the
  `test` package uses from 1.33.0 on.
- **Supported is wider than run.** `tool/support.yaml` states what is
  promised and which folders may call a browser; every combination that no
  row runs has its reason there, and `docs/SUPPORT.md` shows each one.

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
                package:test, core vocabulary, scope, the 1.0.0 chunk upgrade, encrypted,
                cellar facade, decorator stacks
  byob_example/ a package of its own: a backend written outside cellar, run
                against the kit
  conformance/  a backend that breaks one promise at a time, which each
                check of the kit must catch
  downgrade_100/
                a package of its own over the released 1.0.0 (see Downgrades)
  fixtures/     committed stores and records of old formats
  format/       batteries of the stored forms: names, records and layouts
  doc_samples/  a package of its own that holds the code of the README's
                samples: a test calls each function of run/, and web/ is
                built with dart2js
  vectors/      the seal format's test vectors, for any language
  harness/      in-memory backend, faulty backends, a capability
                wrapper, fake encryptor,
                temp dirs, and the volatile filesystem: an in-memory
                FileSystemOs that keeps durable and pending state apart
                and builds every disk state a crash may leave
  example/      a package of its own that runs example/main.dart: it pins
                every line the tour prints and builds it as a program. The
                tour uses cellar_ciphers, which cellar itself does not know
  guards/       tests of the suite itself: the bound every test carries
  platform/
    native/     batteries only a real disk can host: FileSystemBackend
                (+ its conformance run), the OS seam, withBackends stacks
                over a folder, the materialize matrix, the frozen-strings pin
    web/        suites only a browser can host: Blob-URL materialization,
                volumes over real IndexedDB databases
  stress/       batteries tagged `stress`: two processes or isolates on one
                real folder for thousands of commits
  runners/
    native_runner_test.dart         every platform-blind battery on the VM (the list is native_batteries.dart)
    native_file_system_runner_test.dart
                                    the batteries of platform/native/, but for
                                    those of the next two files
    native_earlier_stores_runner_test.dart
                                    the batteries of platform/native/ that open a
                                    store an earlier build wrote; it runs beside
                                    the file above, in the same process
    native_committed_stores_runner_test.dart
                                    the committed stores of the releases, with
                                    no file beside it (tag `committed-stores`)
    native_model_<mode>_runner_test.dart
                                    the stored-total model over a real
                                    folder, one runner per mode
    native_stress_runner_test.dart  the stress batteries
    web_runner_test.dart            the IDENTICAL batteries in a real browser,
                                    plus IndexedDB conformance, Blob, and
                                    volume suites
    web_no_writable_runner_test.dart
                                    the same in a browser that cannot write
                                    files
    web_no_blob_put_runner_test.dart
                                    one battery, in a browser that cannot
                                    store a Blob
    cross_version_web_runner_test.dart
                                    a page of the released 1.0.0 beside one
                                    of this tree
```

`make test-guards` enforces the shape mechanically, one guard per
bullet (the `test-guards` target in the `Makefile` holds each one):

- `check_changelog_shape.sh` (stamped from whuppi/ci, run through `tool/ci_tool.sh`): the shape of every changelog entry.
- `tool/check_migration.sh`: the newest entry with a **Breaking:** bullet
  has its section in `docs/MIGRATION.md`, from version 2.0.0 on.
- `make doc-samples` (the tool is in whuppi/ci, run through
  `tool/ci_tool.sh`): every Dart sample of the README equals a region of a
  file under `test/doc_samples/`; `make doc-samples-web` builds the ones a
  browser runs.
- Browser imports (`package:web/`, `dart:js_interop`) appear only in the web
  runners, in `test/platform/web/`, and in the two packages of their own
  `test/doc_samples/` and `test/downgrade_100/`.
- No `dart:ffi` in `lib/` outside `file_system/os/`, and none in `test/` outside
  `test/platform/native/unix_ffi/` and `win32_ffi/`, which test the zlib and the
  Windows calls themselves: every other test drives the OS seam, not syscalls
  (rule P9 of `test/guards/layout_rules.dart`).
- `dart:io` in `lib/src/backends/file_system/` only under `os/`; the
  backend imports `FileSystemException` alone, to catch what the port
  throws.
- No empty directory in `lib/` or `test/`.
- No 64-bit ByteData accessor in `lib/` or `test/` (dart2js has none).
- No two test files share a name.
- `dart:io` appears only under `test/platform/native/` and
  `test/stress/`, in the runners and `test/guards/`, or in a file marked
  `vm-only:`.
- No `*_test.dart` outside `test/runners/` and `test/guards/`, but for the
  packages of their own `test/downgrade_100/` and `test/example/`.
- Every battery is imported by both runners; a `test/platform/web/` battery by
  the web suite or by the runner of a browser that stores no Blobs
  (`web_no_blob_put_runner_test.dart`), a `test/platform/native/` battery by
  one of the three native file system runners alone, a `test/stress/` battery by
  the native stress runner alone.
- No test sets `Directory.current`: the runner files are isolates of one
  process, which has one current folder, and the committed stores are read
  from it.
- `test/guards/api_names_guard_test.dart` (public names, [The platform
  law](#the-platform-law)): no platform word or means word in a public
  name the facade library exports; the words are `tool/api_words.tsv`,
  and a line of `tool/api_words_allowed.tsv` that matches no name fails.
- `test/guards/doc_words_guard_test.dart` (public docs, [The platform
  law](#the-platform-law)): no confession of a half feature and no
  platform word outside a paragraph that begins "For example", in the
  doc comments of the files `lib/cellar.dart` exports and the README;
  the patterns are `tool/doc_words.tsv`.
- `test/guards/ask_law_guard_test.dart` and
  `test/batteries/ask_law_battery.dart` (the ask law, [The platform
  law](#the-platform-law)): every option of the facade has its `ask:`
  test and every test names one, no observe only reads a field back, every
  runner runs the tests, and `make ask-mutation` proves each test fails
  when cellar stops reading its ask.
- `test/guards/facade_code_guard_test.dart` (no platform in the facade,
  [The platform law](#the-platform-law)): no platform fact, no conditional
  import outside the switch, no backend type test or construction outside
  it, and only backends returned from it.
- `test/guards/backend_contract_guard_test.dart` (contracts, [The
  platform law](#the-platform-law)): no public method of a backend class
  outside `StorageBackend`, no exported backend class that implements a
  capability interface, and no unprotected helper in `DisposeGuard`.
- `test/guards/clock_guard_test.dart` and
  `test/batteries/jump_battery.dart` (one clock for deletions, [The
  platform law](#the-platform-law)): a deletion reads the clock only
  through `deletionNow` unless its line says why, and with the device
  clock four years ahead and four years behind across opens, passes and
  the sweep, nothing a right clock keeps is gone beyond the README's
  stated limit.
- `test/guards/conditional_api_guard_test.dart`: every conditional pair
  exports the same public API on each platform.

The failures an editor meets: a new battery missing from a runner →
`test-guards` fails. A `dart:io` import outside `test/platform/native/`
without `vm-only:` → fails. A 64-bit ByteData accessor → fails. A
`*_test.dart` file outside the runner and guards folders → fails. A
breaking changelog entry without its migration section → fails.

This repo's `example/main.dart` is a runnable pure-Dart tour of every
capability — and the integration surface: `make test-example` pins each
line it prints, and `make verify-example` proves a release program
runs against the package. The tour uses `cellar_ciphers`, so both run from
`test/example`, a package with a pubspec of its own, and `example/` has none:
a pubspec there makes every `pub get` in cellar's folder resolve it too. No CI
row runs them until `cellar_ciphers` is on pub.dev; a developer's machine does,
with a checkout of that package. The Flutter showcase — the example app, its
host-VM journeys and the per-platform integration smokes through the real
path_provider — lives in the [cellar_flutter
repo](https://github.com/whuppi/cellar_flutter), which depends on the published
`cellar` release, never on a checkout of this repo. Real-OS legs for THIS repo
(Windows tombstones, real Chrome IndexedDB) run in the rows of `checks.yml`.

---

## The testing library

`package:cellar/testing.dart` ships the checks a backend of the
application's own must pass: `StorageBackendConformance`,
`ConditionsConformance`, `KeyLocksConformance`, `SameKeyConformance` and
`IdentityConformance`; and the checks a cipher of its own must pass,
`SealCipherConformance`, which holds a cipher numbered 1 to 3 to published bytes
as well. Each is a list of
`ContractCheck` (a name, an optional bound, a `run()`) and a `run()` that
reports. A suite asserts nothing; the caller decides what to require, by the
report or by one test per check.

Every suite that takes a stack gives `create` the name of the bucket it is for,
`conformanceBucket` (`lib/src/testing/kit/conformance_bucket.dart`), and a check
that opens a cellar puts the stack under that name. An encryption layer built
for another name is refused there. The shape is the same in the suites that open
no cellar, since a later minor may add a check that does, and the type of
`create` cannot change then.

`SameKeyConformance` holds the checks that need only the backend: the writes of
one key while another write is filling, the reads while the key is overwritten,
deleted or removed by a prefix. The probes that hold a call open inside a stack
(`holdNextWriteStreamEnd`, `holdNextRangeRead`, `holdNextDeletePrefix`) stay in
`test/batteries/same_key_battery.dart`: they assert how cellar's own layers are
built, not what a backend must do, so no hook enters the public API.

- **The collector** (`lib/src/testing/kit/suite.dart`). A suite function takes a
  `Suite` and declares groups, set-ups, tear-downs and checks on it, in the
  vocabulary a test file uses, so a check's body is a test's body. Each
  `run()` of a check runs the set-ups from the outside in, the body, the
  cleanups the body added, last first, and the tear-downs from the inside
  out, whatever the body did; the body's failure wins over a tear-down's. A
  group whose set-up never started is not torn down. A check that is about
  something the backend does not offer ends with `notApplicable`.
- **The kit** (`lib/src/testing/kit/expect.dart`). `expect`, `expectLater`,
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

> **One `StorageBackend` contract, pinned identically on the VM and in real Chrome by one conformance battery, is implemented by the filesystem and IndexedDB backends and wrapped by the encryption and forwarding decorators, under one `Cellar` facade that adds buckets, a key prefix and a lifecycle; what a backend can do beyond the contract is a value beside it, `BackendCapabilities`.**
