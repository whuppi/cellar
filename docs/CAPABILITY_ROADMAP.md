# Capability Roadmap

> **Type:** roadmap · **Scope:** cellar · **Status:** SHIPPED · **Last verified:** 2026-12-03

Every capability the package offers or plans, with status. Nothing ships
while an active row sits un-resolved. Statuses: **DONE** · **BUILDING** ·
**PLANNED** · **WONT_DO**. Every DONE row names the test, battery or make
target that holds it; paths are under `test/`.

**WONT_DO is a design decision, not a backlog.** Each such row is a
capability cellar could technically ship but refuses to, because it
would break a contract rule, lie on some platform, or do another
layer's job (the app's, the OS's, or a sibling package's). Every row
names the reason and what to use instead — so the next maintainer
doesn't "helpfully" re-add it.

**The storage contract — non-negotiable.** Every backend passes the same
conformance battery (VM and real Chrome); every DONE row below holds on
every platform its surface supports. And the core never guesses storage
locations — locations are caller-supplied, autos live in
`cellar_flutter`. A capability that would break either rule is WONT_DO
by definition.

For the architecture see [`ARCHITECTURE.md`](ARCHITECTURE.md). For
maintenance recipes see [`UPDATING.md`](UPDATING.md).

---

## The contract — `StorageBackend`

| Capability | Status | Notes |
|---|---|---|
| 14-method interface, conformance-pinned | DONE | The conformance battery runs against every backend on the VM AND in real Chrome; a new backend's first test is one invocation per runner. Test: `batteries/conformance_battery.dart` |
| Raw string-prefix semantics (list / deletePrefix) | DONE | S3-style; pinned by dedicated conformance cases. Test: the "raw string-prefix contract" group in `batteries/conformance_battery.dart` |
| A listing walked a page at a time (`listPage`) | DONE | A page holds at most `limit` entries and a cursor for the rest; an object that exists for the whole walk is returned once, no order is promised, and an entry carries the stored bytes, not the logical size or the metadata. Test: the "listPage" group in `batteries/conformance_battery.dart`, on every backend and stack the runners build |
| Keys that name cellar's own files are refused for writes | DONE | A write, copy, move, `databaseFile` or metadata change onto a key with a segment ending `.meta.json` or containing `.cellar_write.` or `.cellar_tombstone.` throws `InvalidKeyError` on every platform; reads, deletes and listings are not refused. Test: `batteries/key_namespace_battery.dart`, run over every stack, the filesystem and the browser |
| A key is an object or a folder of objects, never both | DONE | The same result on every backend and stack: `KeyConflictError` naming both keys, enforced by each backend where it costs least (the filesystem's own refusal, the commit of the chunk layer over a chunk store, the registry transaction for database files). A key that already holds an object is never refused, so a store written by an earlier version that holds `a` and `a/x` keeps working for both. Limit: two writers at once can still create a pair. Test: the "a key is never both an object and a folder of objects" group in `batteries/conformance_battery.dart` (every backend), `batteries/legacy_pair_battery.dart` (over every stack and in Chrome), `batteries/key_namespace_battery.dart`, `platform/native/file_system_key_namespace_test.dart`, `platform/web/database_file_battery.dart`, and the "looking for an object under a key" group in `platform/web/indexed_db_commit_battery.dart` |
| An error names the key the caller used, with or without a `keyPrefix` | DONE | One wrapper in `StorageScope` around every call that reaches the backend maps a `StorageError` under the prefix to the scope-relative key, keeping type, cause and stack; a call across two scopes names each key by its own scope; an error outside the prefix passes through. Test: the "errors name the caller's key" group in `batteries/scope_battery.dart`, on the VM and in Chrome |
| A web write error says only what is known | DONE | An `InvalidStateError` after a failed write says that an earlier write failed and that this failure might follow from it, and the earlier failure is forgotten when a write commits. Test: the "an InvalidStateError after an earlier failed write" group in `platform/web/indexed_db_commit_battery.dart` |
| Typed `StorageError` family end to end | DONE | Not-found decided by existence, not exception subtype — dart:io-compatible substrates behave identically. Test: `batteries/core_battery.dart` (hierarchy), the "missing key" group in `batteries/conformance_battery.dart` |
| Dispose guards on every backend + facade | DONE | Idempotent `dispose`; every op throws `StateError` after; creator-disposes ownership rule. Test: the "dispose" group in `batteries/conformance_battery.dart`, the "close" group in `batteries/cellar_battery.dart` |
| Internal locking | WONT_DO | Only the app knows its write topology — a lock inside the package would serialize every caller to protect the few who race, and cross-isolate/cross-process races would still escape it. The atomic-write rule keeps crash-safety regardless; serialize same-key writes at the app layer |
| Disk-space queries | WONT_DO | A faker method: IndexedDB can't report space at all, and native answers vary by OS quota policy — the same call would mean five different things and `null` on web. The honest contract is reactive: write, and handle the typed `WriteError` (on web, `StorageFullError` when the origin's quota is used up) |
| Database files (`DatabaseFileHost` beside the contract) | DONE | A key an engine opens in place: a path on the filesystem, a whole IndexedDB database on web. Hosts implement the three methods and offer themselves as `capabilities.databaseFiles`; decorators offer the host they wrap, or none, and the scope throws `DatabaseFileUnsupportedError` on none; the contract's methods are unchanged by it. Test: `platform/native/database_file_test.dart`, `platform/web/database_file_battery.dart`, `batteries/stack_battery.dart` |
| What a backend can do as a value (`BackendCapabilities`) | DONE | `StorageBackend.capabilities` holds the object to call for each optional ability (database files, the chunk layer's atomic steps), or null; a decorator builds its value from its inner backend's; no type test in `lib/`. `ForwardingBackend` is the public base for a decorator of one's own. Test: `batteries/stack_battery.dart`, `make test-guards` |
| A caller's metadata cannot touch cellar's | DONE | Each layer owns its names, writes them after what it was given, strips them from what it returns and refuses only its own; `Cellar` and `StorageScope` refuse all five reserved names and any name that begins `cellar.` with `validateMetadata`. Stored names are unchanged. Test: the "reserved metadata names" and "validateMetadata" groups in `batteries/core_battery.dart`, the "Caller metadata over every stack", "Reserved metadata names at the facade" and "Each layer refuses only its own names" groups in `batteries/stack_battery.dart` |
| `ObjectInfo.encrypted` | DONE | A typed field the encryption layer sets, so whether an object is stored encrypted no longer rides in its metadata. Test: the "ObjectInfo" group in `batteries/core_battery.dart`, the "Caller metadata over every stack" and "an object that is not encrypted says so" groups in `batteries/stack_battery.dart` |
| Filesystem paths on regular CRUD | WONT_DO | Paths are one backend's implementation detail — IndexedDB and remote objects have none, so a `path` getter would be null-on-web API poison and would invite direct-file mutation behind the store's back. `materialize` is the deliberate door: a real path on native, a Blob URL on web, released when done |

## FileSystemBackend (native)

| Capability | Status | Notes |
|---|---|---|
| Atomic writes (temp + rename) | DONE | A process killed mid-write, copy or database-file copy leaves the old body or the new one, whole; every body replace is a temp + rename, and Windows replaces in one step. The sidecar is committed the same way, before the body. Test: `platform/native/file_system_kill_test.dart`, the "failed writeStream" group in `batteries/conformance_battery.dart`, `platform/native/file_system_partial_state_test.dart` |
| Returned writes and deletes survive a power cut (`Durability`) | DONE for bodies on native | The temp's data is flushed before the rename and the folders after it, to `BucketConfig.durability`; a returned delete flushes its folder. The sidecar is committed and flushed before the body is renamed, and a delete removes the body first. Test: `platform/native/file_system_power_cut_test.dart` (every disk state of a fake disk), `platform/native/file_system_flush_calls_test.dart`, `platform/native/file_system_flush_test.dart` (the real flush), the conformance battery once per level in `platform/native/file_system_conformance_test.dart` |
| A listing that does not read one object after another | DONE | `list` reads the metadata of 32 objects at once; `listPage` walks a folder at a time, stats only the entries it returns and reads no sidecar, and a resumed walk lists only the folders on the path to its cursor. Test: `platform/native/file_system_list_page_test.dart` |
| Sidecar metadata (`.meta.json`) that never lies about its body | DONE on native | The sidecar keeps the current and the previous object, each with the identity of its body, so after a crash `head` and `list` return the old pair or the new pair. An unparseable sidecar reads as no metadata and the next write replaces it. `deletePrefix` removes bodies before sidecars. Test: `platform/native/file_system_sidecar_test.dart` (every write path over every prior state at every crash point), `platform/native/file_system_delete_prefix_test.dart`, `platform/native/sidecar_test.dart`, the "sidecar self-heal" group in `platform/native/file_system_backend_test.dart` |
| Windows tombstoned deletes + `sweepTombstones` | DONE | Real-OS leg in the CI matrix; `delete()` succeeds immediately on every OS. Test: `platform/native/file_system_os_test.dart` (the tombstone delete runs on any host), `platform/native/file_system_quirks_test.dart` (sweep, listings) |
| Backup exclusion (iOS `kCFURLIsExcludedFromBackupKey` via CFURL FFI · macOS tmutil) | DONE | Via the `FileSystemOs` seam; survives `wipeBucket` (the wipe deletes children, never the attributed root); failures degrade to backed-up, never fail a write. Test: `platform/native/file_system_os_test.dart`, the "osBackup flag" group in `platform/native/file_system_quirks_test.dart` |
| Database files (path per key, companions as sibling keys) | DONE | `databaseFile` creates the parent directory and answers the path; `isDatabaseFile` is false because every key is already a file, so the ordinary object operations cover them. Test: `platform/native/database_file_test.dart` |
| OS seam (`FileSystemOs` + per-OS overrides, injectable) | DONE | The package's only `Platform.isX` branches live in `current()`. Test: the "FileSystemOs injection" group in `platform/native/file_system_os_test.dart` |
| Time Machine exclusion observed end-to-end (macOS) | DONE | Observed on real hardware at a real `~/Library` path: `osBackup: false` bucket → `tmutil isexcluded` reports **Excluded**, control bucket **Included**. `isexcluded` queries the same state backupd consults — the arbiter itself. Test: the macOS case in `platform/native/file_system_os_test.dart` |
| iCloud backup exclusion observed on the iOS runtime | DONE | Observed on the iOS 26.5 simulator via the integration smoke: the `osBackup: false` bucket reads back excluded from the OS resource layer — after a wipe. The observation caught two real bugs on arrival (the deprecated `com.apple.MobileBackup` mechanism, and wipe deleting the attributed root). Test: `integration_test/cellar_smoke_test.dart` in the `cellar_flutter` repo's example app |
| Physical-device backup-size observation (iOS) | DONE | Observed on a real iPhone through real iCloud backup cycles, A/B: with ~8 MiB in the `osBackup: false` bucket the app was ABSENT from the backup app list; with ~8 MiB added to the backed-up bucket (excluded data still on device) the app appeared at 8.1 MB — exactly the included set. The excluded bytes never entered a backup. Test: `integration_test/backup_size_probe_test.dart` and `backup_size_probe_control_test.dart` in the `cellar_flutter` repo's example app, which hold the recipe |

## IndexedDbBackend (web)

| Capability | Status | Notes |
|---|---|---|
| One database per bucket; atomic `wipeBucket` | DONE | `deleteDatabase` per bucket. Test: the "wipeBucket + moveBucket" group in `batteries/cellar_battery.dart`, run in real Chrome |
| Chunked records + manifest-last crash safety | DONE | Generation-tagged so torn writes never mix generations. Test: the "failed writeStream" group in `batteries/conformance_battery.dart`, run over `IndexedDbBackend` in `runners/web_runner_test.dart` |
| One transaction per object (chunks, manifest and old generation together) | DONE | A buffered write, a delete and a metadata change are one transaction each; a streamed write and a copy commit in one. Over a backing without the step the layer keeps ordered steps. Test: the "chunk layer over the browser" group in `platform/web/indexed_db_commit_battery.dart`, `batteries/chunked_atomic_battery.dart` |
| A key never destroys another (exact record keys, no prefix delete) | DONE | The chunk layer deletes only records that are exactly an object's own, so deleting or writing `a` cannot remove `a__gallery`. Test: `batteries/chunk_records_battery.dart`, the "a key never destroys another" group in `batteries/chunked_commit_battery.dart` |
| No leftovers after a failed write or delete | DONE | A failed write removes what it put; a write removes the chunks no manifest names before it puts one; a delete removes the manifest first. Test: the "a failed write leaves the old object and no leftovers" and "a failed delete" groups in `batteries/chunked_commit_battery.dart` |
| `deletePrefix` removes only objects whose key begins with the prefix | DONE | A prefix that ends inside a record suffix or another key's `__g` cannot damage a shorter key; a delete leaves no chunk of any generation. Test: the "deletePrefix" groups in `batteries/chunked_commit_battery.dart` and `batteries/chunked_atomic_battery.dart`, and the registry case in `platform/web/indexed_db_commit_battery.dart` |
| A web record holds only its own bytes | DONE | A chunk is not stored with the whole object it was cut from. Test: the "a record holds exactly its own bytes" group in `platform/web/indexed_db_commit_battery.dart` |
| A page of a listing reads no chunk and opens no value cursor | DONE | The cursor is a record key, so a page holds the records the chunk layer asks for (`getAllKeys` with a limit) and reads each manifest it returns once; database files are walked after the objects, from the registry, with one cursor. Test: "a page of 10 records" in the "chunk layer over the browser" group of `platform/web/indexed_db_commit_battery.dart` |
| A listing reads no chunk | DONE | Keys first, then each manifest once; no value cursor over chunk bodies. Test: the "chunk layer over the browser" group in `platform/web/indexed_db_commit_battery.dart` |
| A metadata change keeps `lastModified` | DONE | Every backend; on web the record's written time is carried forward. Test: "does not move lastModified" in `batteries/conformance_battery.dart` |
| A metadata change cannot undo a write that commits meanwhile | DONE on web | Holds on web (one transaction) and over a backing with the atomic step. Over any other backing the chunk layer reads the manifest and writes it back, so a write that commits between the two leaves an unreadable object; its class doc says so. Test: the "updateMetadata" group in `batteries/chunked_atomic_battery.dart` |
| `writtenAt` stamping (`lastModified` non-null on web) | DONE | Missing field = corruption, not compat. Test: "head reports every non-null contract field" in `batteries/conformance_battery.dart` |
| A returned write is stored (transaction `complete`) | DONE | Every raw write, delete, copy, metadata change and database-file registry write runs in one read-write transaction and returns when it completes; a transaction that aborts fails the call. Test: the "a write that does not commit is not reported as done" and "one transaction" groups in `platform/web/indexed_db_commit_battery.dart` |
| Typed full-store error (`StorageFullError`) | DONE | A `QuotaExceededError` from the request, the transaction or a throw is a `StorageFullError`; any other failed write is a `WriteError`. `estimate()` is advisory and is not used, and a browser may still evict an origin's data. Limit: the cases force the error, none fills a real quota. Test: the "a full store is typed" and "mapWriteFailure" groups in `platform/web/indexed_db_commit_battery.dart` |
| Every failure is a typed `StorageError` (`ReadError`, `WriteError`) | DONE | A failed filesystem operation is a `WriteError` (a `StorageFullError` by the OS's own error number) or a `ReadError`; a failed web read or database delete is a `ReadError` or `WriteError`; a missing key stays `FileNotFoundError`, decided by existence, and copying a missing key throws it on every backend. A caller's mistake (`StateError` after dispose, `ArgumentError`) is not converted. Limit: Windows and the mobile OSes' error numbers are read from their documentation and headers, not run here. Test: `platform/native/file_system_errors_test.dart`, the "copy" group in `batteries/conformance_battery.dart`, the "a failure outside a write transaction is typed" group in `platform/web/indexed_db_commit_battery.dart` |
| `Durability` on web | DONE | The level is the `durability` option of every write transaction. Test: the "durability reaches the browser" group in `platform/web/indexed_db_commit_battery.dart` |
| A chunk the manifest names and the store lost is `CorruptedFileError` | DONE | `read` and `materialize` report the same condition the same way. Test: "a chunk the manifest names and the store lost is corruption" in `platform/web/indexed_db_blob_battery.dart` |
| Full conformance + Blob materialization in real Chrome | DONE | `make test-web`; Blob URLs verified via actual fetch. Test: `runners/web_runner_test.dart`, `platform/web/indexed_db_blob_battery.dart` |
| Database files: registry store, key-space membership, whole-database copy | DONE | `_dbVersion` 2 adds the `engines` store in place; `exists` / `head` / `list` / `delete` / `deletePrefix` / `copy` see database-file keys; the copy reproduces stores, key paths, auto-increment, indexes, keys and values, verified in real Chrome against a database a virtual filesystem would build. Test: `platform/web/database_file_battery.dart` |

## Remote backends

| Capability | Status | Notes |
|---|---|---|
| First-party remote backend (S3 or otherwise) | WONT_DO | The seam is the product: `StorageBackend` + the conformance battery let anyone implement their remote of choice and run the same exam the built-ins pass. A first-party remote satellite package (family repo) returns only if a real consumer's read/write patterns drive it — an experimental half-implementation shipped for years with zero consumers and was deleted (git history keeps it). Lesson kept: a device-local `Lifecycle` must never delete shared remote data — mirror-only eviction; remote-side lifecycle belongs to the remote's own rules |

## Decorators

| Capability | Status | Notes |
|---|---|---|
| `ChunkedBackend` (chunk + manifest over any backend) | DONE | Range reads touch only overlapping chunk records. Test: `batteries/chunked_battery.dart` |
| `EncryptedBackend` (BYO `FileEncryptor` + `EncryptionKeyResolver`) | DONE | Streaming chunks, per-chunk MACs, self-describing header, range reads decrypt only overlapping chunks, cross-key `copy` re-encrypts. Test: `batteries/encrypted_battery.dart`, `batteries/stack_battery.dart` |
| Compression decorator | WONT_DO | Apps that store compressible data do it in two lines (`gzip.encode` before write) and own the trade; media is already compressed (~0% gain for the main payload class); transparent compression breaks the O(range) `readRange` promise unless cellar grows a block-compression format forever; S3/GCS made the same refusal. One rule to know: compress BEFORE encrypting — ciphertext doesn't compress |

## The facade — `Cellar`

| Capability | Status | Notes |
|---|---|---|
| Three constructors (default / `atPath` / `withBackends`) | DONE | Sync construction, explicit async `open()`. Test: the "construction validation" and "open" groups in `batteries/cellar_battery.dart`, `platform/native/cellar_at_path_test.dart` |
| Pure-Dart package (no Flutter SDK, no plugins) | DONE | Native roots are caller-supplied (`roots:` / `atPath`) — the core never guesses; Flutter apps route through `cellar_flutter`. Gate: `make platforms` (pana walks every platform) |
| Named buckets + `BucketConfig` | DONE | Name grammar validated at construction; `system_` reserved. Test: the "bucket name validation" group in `batteries/cellar_battery.dart` |
| `keyPrefix` tenant scoping, scope-relative results | DONE | Listed keys round-trip into `read()` unchanged. Test: the "keyPrefix tenant isolation" group in `batteries/cellar_battery.dart`, `batteries/scope_battery.dart` |
| Lifecycle (maxBytes / maxAge / wipeOnOpen / runInterval / osManaged) | DONE | Eviction-error resilience via `onEvictionError`; `runLifecycleNow()` on demand; injectable clock. Test: the "Lifecycle rules" group in `batteries/cellar_battery.dart` |
| Cross-bucket copy / move / `moveBucket` filter | DONE | Streams through, metadata carried. Test: the "cross-bucket operations" and "wipeBucket + moveBucket" groups in `batteries/cellar_battery.dart` |
| A move onto its own key keeps the object | DONE | `move` and `moveAcrossBuckets` on the same key in the same bucket do nothing to the object and announce nothing, and a missing object still throws `FileNotFoundError`; `moveBucket` onto the same bucket throws `ArgumentError`; `copy` onto its own key leaves the object whole. Test: the "move through a scope" and "copy" groups in `batteries/conformance_battery.dart` (every backend), `batteries/scope_battery.dart`, `batteries/cellar_battery.dart`, `batteries/changes_battery.dart` |
| `patchMetadata` | DONE | `head`, then `updateMetadata` with the merged map and the content type `head` returned: one crash-atomic step on one key, not safe against another writer of the same key; a key in both `set` and `remove` is set. Test: the "patchMetadata" group in `batteries/scope_battery.dart`, "patchMetadata changes metadata only" in `batteries/stack_battery.dart` |
| `Cellar.databaseFile` + engine-aware cross-bucket copy (`copyPrefixAcrossBuckets`) | DONE | A prefix of objects and database files moves in one call; each key takes the door its kind needs. Test: "copyPrefixAcrossBuckets carries database file, companions and objects" in `platform/native/database_file_test.dart` |
| `Cellar.changes` (`KeyChanged` / `PrefixChanged`) | DONE | A broadcast stream of every write as it lands, carrying the key the caller spelled and the resolved bucket; a lifecycle pass announces each evicted key; database-file bytes are outside it. Test: `batteries/changes_battery.dart`, run on the VM and in real Chrome |
| Materialize with `decrypt` / `exclusive` axes | DONE | Path on native, Blob URL on web; live handles survive deletes. Test: `platform/native/materialize_behavior_test.dart`, `platform/web/indexed_db_blob_battery.dart` |
| `totalSize` / `objectSize` accounting | DONE | Test: the "utilities" group in `batteries/scope_battery.dart` |
| Key queries / secondary indexes | WONT_DO | Cellar lists by raw prefix, nothing more — search needs an index, an index needs a schema, and that's a database's job. Keep the query→key mapping in your DB (drift/hive) and fetch bytes here |
| Per-key TTL | WONT_DO | Per-key expiry means a metadata scan (or an index) on every sweep and a second expiry vocabulary beside buckets — cost forever, for a need buckets already answer: give expiring data its own bucket (`maxAge`), or key it under a prefix and evict by prefix |
| User-visible file storage (Files app, Downloads) | WONT_DO | A different product with different physics: user-visible files need OS dialogs, permissions, share sheets, and survive-the-app semantics. That's `device_io`'s whole job. Cellar is the app-private store; pipe bytes between them at the app layer |
| Cross-cellar sync | WONT_DO | Sync is a distributed-systems product (conflict resolution, identity, transport, retry) that would dwarf the storage engine and force every consumer to carry it. Cellar stays a local store; sync layers compose ON TOP of the byte contract |

## Infrastructure

| Capability | Status | Notes |
|---|---|---|
| Strict lints + zero-issue analyzer | DONE | `analyze_core.sh` with `--fatal-infos`; suppression comments banned. Gate: `make analyze`, `make analyze-floor` |
| Makefile gates (analyze / analyze-floor / platforms / lint-shell / test-guards / test / test-example) | DONE | Shared gate scripts stamped from whuppi/ci. Gate: `make check` |
| Batteries × runners test suite | DONE | Shape in `ARCHITECTURE.md`, the test-architecture section. Gate: `make test-guards` rejects a test outside the shape, a battery a runner misses and a browser import in a VM suite |
| Runnable pure-Dart example (`example/main.dart`) | DONE | Every capability as a CLI run, every output line pinned; CI runs the pinned test and the `dart compile exe` build (verify) per OS; the Flutter showcase (journeys + smoke) lives with `cellar_flutter`. Test: `example/example_battery.dart`, `make verify-example` |
| CI via the shared workflow repo | DONE | Stock single-package callers (fast PR gate + label-triggered full-test + release lanes); each `ci.yml` job runs one `make check` prerequisite. Gate: `make check` |
| Publish to pub.dev | DONE | 1.0.0 is on pub.dev; later releases are maintainer-gated through the release workflow. Gate: `make platforms` runs the pana that pub.dev runs |
