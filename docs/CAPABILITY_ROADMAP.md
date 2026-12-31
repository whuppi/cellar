# Capability Roadmap

Every capability the package plans or refuses, with status. Nothing ships
while an active row sits un-resolved. Statuses: **BUILDING** · **PLANNED** ·
**WONT_DO**. What the package offers is in the README, generated from
`tool/needs.yaml`.

**WONT_DO is a design decision, not a backlog.** Each such row is a
capability cellar could technically ship but refuses to, because it
would break a contract rule, lie on some platform, or do another
layer's job (the app's, the OS's, or a sibling package's). Every row
names the reason and what to use instead — so the next maintainer
doesn't "helpfully" re-add it.

**The storage contract — non-negotiable.** Every backend passes the same
conformance battery (VM and real Chrome); every capability cellar offers
holds on every platform its surface supports. And the core never guesses
storage locations — locations are caller-supplied, autos live in
`cellar_flutter`. A capability that would break either rule is WONT_DO
by definition.

For the architecture see [`ARCHITECTURE.md`](ARCHITECTURE.md). For
maintenance recipes see [`UPDATING.md`](UPDATING.md).

---

## Planned calls

The needs that the design promises and no code holds yet. Written from
`tool/needs.yaml`.

<!-- needs:begin later -->
- A write that continues after your app restarts.
- A reader for many ranges of one version of an object.
- A URL that a video or audio player can read in ranges.
- The same URL for another device on your network.
<!-- needs:end later -->

---

## The contract — `StorageBackend`

| Capability | Status | Notes |
|---|---|---|
| Disk-space queries | WONT_DO | A faker method: IndexedDB can't report space at all, and native answers vary by OS quota policy — the same call would mean five different things and `null` on web. The honest contract is reactive: write, and handle the typed `WriteError` (on web, `StorageFullError` when the origin's quota is used up) |
| Filesystem paths on regular CRUD | WONT_DO | Paths are one backend's implementation detail — IndexedDB and remote objects have none, so a `path` getter would be null-on-web API poison and would invite direct-file mutation behind the store's back. `materialize` is the deliberate door: a real path on native, a Blob URL on web, released when done |

## Remote backends

| Capability | Status | Notes |
|---|---|---|
| First-party remote backend (S3 or otherwise) | WONT_DO | The seam is the product: `StorageBackend` + the conformance battery let anyone implement their remote of choice and run the same exam the built-ins pass. A first-party remote satellite package (family repo) returns only if a real consumer's read/write patterns drive it — an experimental half-implementation shipped for years with zero consumers and was deleted (git history keeps it). Lesson kept: a device-local `Lifecycle` must never delete shared remote data — mirror-only eviction; remote-side lifecycle belongs to the remote's own rules |

## Decorators

| Capability | Status | Notes |
|---|---|---|
| Compression decorator | WONT_DO | Apps that store compressible data do it in two lines (`gzip.encode` before write) and own the trade; media is already compressed (~0% gain for the main payload class); transparent compression breaks the O(range) `readRange` promise unless cellar grows a block-compression format forever; S3/GCS made the same refusal. One rule to know: compress BEFORE encrypting — ciphertext doesn't compress |
| Read an object while its write is running | PLANNED | An object can be read when its write has ended. Today a download that must play early is stored in parts, one object for each part. The seal format already lets a reader open the full chunks of a body that is still being written |
| Change the wrapping key of stored objects without a write of each | PLANNED | A new grant in the record is enough, since the body does not depend on the wrapping key. Until then a write, a copy or a move gives an object the current key |
| A cipher in this package | WONT_DO | A cipher that is fast on every platform needs a native library or the browser, and an application that does not encrypt must not carry one. `cellar_ciphers` has AES-256-GCM; any other is a `SealCipher` of the application's own |
| Hidden key names, sizes or metadata | WONT_DO | A listing, a size limit and a range read work without a key because these are readable. An application that must hide a name uses a random key and keeps the names in an encrypted object; one that must hide a size pads the bytes |
| A key from a password, a recovery key, a key shared with another person | WONT_DO | Each ends as the 32 bytes of a wrapping key, and how a person proves who they are is the application's or a key package's |

## The facade — `Cellar`

| Capability | Status | Notes |
|---|---|---|
| Key queries / secondary indexes | WONT_DO | Cellar lists by raw prefix, nothing more — search needs an index, an index needs a schema, and that's a database's job. Keep the query→key mapping in your DB (drift/hive) and fetch bytes here |
| Per-key TTL | WONT_DO | Per-key expiry means a metadata scan (or an index) on every sweep and a second expiry vocabulary beside buckets — cost forever, for a need buckets already answer: give expiring data its own bucket (`maxAge`), or key it under a prefix and evict by prefix |
| User-visible file storage (Files app, Downloads) | WONT_DO | A different product with different physics: user-visible files need OS dialogs, permissions, share sheets, and survive-the-app semantics. That's `device_io`'s whole job. Cellar is the app-private store; pipe bytes between them at the app layer |
| Cross-cellar sync | WONT_DO | Sync is a distributed-systems product (conflict resolution, identity, transport, retry) that would dwarf the storage engine and force every consumer to carry it. Cellar stays a local store; sync layers compose ON TOP of the byte contract |

## Infrastructure

| Capability | Status | Notes |
|---|---|---|
| The suite compiled to WebAssembly | PLANNED | `make test-web COMPILER=dart2wasm` runs Chrome and Firefox on Linux at their newest (rows `web/test-web/{chrome,firefox}/linux/newest/normal/dart2wasm/pinned`). Each browser's WebAssembly floor, from the features dart2wasm needs (WasmGC, JS String Builtins, Phase 4 exception handling), is not computed by the support tool yet; until it is, those cells are not claimed. Safari needs a runner with Safari 26.2 or newer |
| Firefox on Android at its floor | PLANNED | The row `web/test-web/android-firefox/linux/newest/normal/js/pinned` runs Firefox for Android on the emulator's one pinned release. An older Firefox for Android needs its own pin in whuppi/ci's Firefox install script, and the compat data carries no engine for Firefox to argue the floor from |
