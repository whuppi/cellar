# Updating cellar

> **Type:** maintenance · **Scope:** cellar · **Status:** SHIPPED · **Last verified:** 2026-12-03

Maintenance recipes. For architecture see
[`ARCHITECTURE.md`](ARCHITECTURE.md). For capability status see
[`CAPABILITY_ROADMAP.md`](CAPABILITY_ROADMAP.md).

---

## When to update

| Trigger | Recipe |
|---|---|
| A dependency or SDK bump | S1 — Upgrade a dependency |
| A new substrate (a backend) is wanted | S2 — Add a backend |
| A new decorator is wanted | S3 — Add a decorator |
| A backend can hold a file an engine opens in place | S3b — Make a backend a database-file host |
| A new `Cellar` method or `StorageBackend` capability | S4 — Add a facade method |
| An OS behaves differently for a file operation | S5 — Add an OS quirk |
| Cutting a release | S6 — Release |
| A change reaches what `cellar_flutter` re-exports or forwards | S7 — Keep the satellite `cellar_flutter` in step |

---

## The pinned-behavior watchlist

cellar leans on behaviors that are not part of anyone's semver-stable
API. Every dependency or SDK bump re-verifies the affected rows against
the NEW version's source (read the source in the pub cache — never
trust memory or docs):

| Pinned behavior | Where it's relied on | Re-verify when |
|---|---|---|
| Native roots are caller-supplied — `initBackendForBucket` throws without them; the core reads no environment | `default_backend_native.dart` | if anyone proposes re-adding convention guessing: autos live in cellar_flutter, never here |
| `package:web` IndexedDB surface (`indexedDB.open/deleteDatabase`, request event model) | `indexed_db_backend_web.dart` | any package:web major |
| `indexedDB.databases()` reports every database of the origin — how a database file's copy and size answer "does this exist yet" without opening (and creating) it | `indexed_db_backend_web.dart`, database-file helpers | any package:web major; a browser that drops or gates the method would need an existence check that does not create the database as a side effect |
| `kCFURLIsExcludedFromBackupKey` via `CFURLSetResourcePropertyForKey` (iOS, FFI) and `tmutil addexclusion` (macOS) as the backup-exclusion mechanism — the raw `com.apple.MobileBackup` xattr is deprecated since iOS 5.1 and must never come back | `os/ios_…` + `os/macos_…` | OS majors; both halves are observed end-to-end (roadmap) |
| Windows `DeleteFile` sharing-violation + rename-with-open-handles behavior | `os/windows_file_system_os.dart` tombstones | never expected to change; the CI Windows leg would catch it |
| dart2js has NO 64-bit ByteData accessors | everywhere — `make test-guards` rejects `get/setUint64/Int64` in lib, example, and test | Dart SDK majors (if dart2js ever grows them, the guard can relax) |
| `dart test -p chrome`, never `flutter test --platform chrome` | `make test-web` | flutter_test bumps — CanvasKit hangs headless Chrome (see dart_test.yaml) |
| Every string cellar persists — filesystem suffixes, directory names, IndexedDB database and store names, metadata keys, sidecar filenames | `test/platform/native/frozen_strings_test.dart` | any rename sweep — a renamed identifier is free, a renamed stored string orphans every object already written |

## S1 — Upgrade a dependency

1. Read the changelog between current and target (pub cache:
   `~/.pub-cache/hosted/pub.dev/<pkg>-<version>/CHANGELOG.md`).
2. Re-verify every watchlist row for that package against the new
   source.
3. `make check` — the floor gate (`analyze-floor`) proves the lower
   bounds stay honest; bump them if the new code needs newer APIs.

## S2 — Add a backend

1. New sibling folder under `lib/src/backends/<name>/` implementing
   `StorageBackend`. Platform-variant code follows the seam rules
   (`ARCHITECTURE.md`, the platform-seam section): plain-named switch, `_native`/`_web` impls,
   stub default that mirrors the full surface.
2. `cellar/` and `core/` are not touched. If the backend needs a
   BYO seam (a transport or client interface), the interface lives in the backend's
   own folder.
3. Entrypoint: export from `cellar_lowlevel.dart`, or give it its own
   `lib/cellar_<name>.dart` barrel when its deps shouldn't ride along
   (the `lib/cellar_<name>.dart` pattern).
4. **Its first test is one `runStorageBackendConformance` invocation in
   EACH runner** (`test/runners/`). Backend-specific behavior gets its
   own battery; anything genuinely platform-bound goes under
   `test/platform/`.
5. `make platforms` — a new dependency can silently drop platforms
   from pana's walk; check its pubspec and barrel imports BEFORE
   importing it.
6. Roadmap section + changelog entry.

## S3 — Add a decorator

Same as a backend but under `lib/src/decorators/<name>/`: implement
`StorageBackend`, wrap `inner`, never dispose what you didn't create.
Conformance-run it over `InMemoryBackend` in both runners (the
chunked/encrypted invocations are the template). If it composes with
others, add a stack to `stack_battery.dart`.

## S3b — Make a backend a database-file host

A database file is a key an engine opens in place — see the database-file
section of `ARCHITECTURE.md` for the kind and the per-substrate truths.
A backend earns the capability only when its substrate can hand an
engine something to open; a remote object store cannot, and stays a
plain backend.

1. `implements DatabaseFileHost` on the concrete backend, never on
   `StorageBackend`. Answer the `DatabaseFile` form its substrate speaks,
   or add a form to the sealed type when the substrate is genuinely a
   third one (a path and an IndexedDB database are the two that ship).
2. `databaseFile` prepares whatever the substrate needs so an engine can
   open the key, and touches no bytes. Calling it twice answers the same
   file. It does NOT create the storage — the engine does that on its
   first open, and until then the key reads as empty.
3. `isDatabaseFile` answers whether this backend TRACKS the key as one. A
   substrate where every key is already a file answers false and lets
   its ordinary object operations cover database files. A substrate that
   keeps them apart answers from its own registry, and then owes
   overrides of `exists`, `head`, `list`, `delete`, `deletePrefix` and
   `copy` so the key is a member of the key space rather than a secret.
4. `copyDatabaseFile` resolves the destination through
   `dest.databaseFile(destKey)` — never by type-testing `dest`, which a
   decorator wrapping the same substrate would fail. Check the answer's
   form instead and throw `ArgumentError` when it belongs to another
   substrate.
5. The stub mirrors the surface, so the analyzer resolves real
   signatures on every platform.
6. Battery under `test/platform/<world>/`, invoked from that world's
   runner. Cover the round trip, key-space membership, the copy's
   fidelity, delete and deletePrefix, and what object reads do to a
   database-file key — that last one is the sharpest edge and differs
   by substrate.
7. Roadmap row + changelog entry, and a row in the per-substrate truths
   table if the new host answers any of them differently.

## S4 — Add a facade method

1. If it belongs to the per-backend contract, it goes on
   `StorageBackend` — and then it must be implementable by EVERY
   backend, with conformance cases pinning it. If only some backends
   can honor it, it goes on the concrete class instead.
2. Facade-level orchestration (cross-bucket, lifecycle, scoping)
   goes on `Cellar`, routed through `StorageScope`. Results must speak
   scope-relative keys (`storage_scope.dart` `_unscoped` is the rule).
3. Battery coverage in `cellar_battery.dart` (or `scope_battery.dart`),
   which runs on both worlds automatically.
4. If the capability is user-visible, it earns a section in
   `example/main.dart` and its pinned lines in
   `test/example/example_battery.dart`; the gate is `make check`.

## S5 — Add an OS quirk

One new override on the `FileSystemOs` subclass for that OS (or a new
subclass wired into `current()` — the package's only `Platform.isX`
site). Never an inline branch in `file_system_backend_native.dart`.
White-box tests import the native file directly and inject `os:`;
cross-OS behavior is testable from any host that way, with the real-OS
CI leg as the final proof.

## S6 — Release

Versions, tags, and publishing belong to the reusable `whuppi/ci`
release workflow (`.github/workflows/release.yml` calls it):
`version: 0.0.0` in pubspec is a placeholder stamped at publish time
from the changelog's top untagged heading. You only write the changelog
summary — one untagged version max per lane file (`CHANGELOG.pre.md`
for dev/prereleases, `CHANGELOG.md` for prod/stable).

The pipeline itself — gate → discover → publish across the two lanes,
and the GitHub environment approval that gates every pub.dev push — is
the shared engine; see whuppi/ci's architecture doc, "The release
surface".

---

## S7 — Keep the satellite `cellar_flutter` in step

`cellar_flutter` is the one satellite: it depends on the published
`cellar` release (`cellar: ^1.0.0` in its `pubspec.yaml`) and re-exports
`package:cellar/cellar.dart`. It is never a submodule or a path
dependency; local co-development uses its `pubspec_overrides.yaml`.

1. A change to the `Cellar` default constructor, `StorageRoots` or any
   name `cellar_flutter` re-exports lands here first and is released
   here first.
2. After the release, `cellar_flutter` takes a bump PR (its own recipe
   "Bump the core"): its caret floor, its lock and the version-tagged
   core links in its docs move together, and its `core_link_pin` test
   fails the PR when a link is missed.
3. A new constructor parameter is forwarded by `openCellar` in the same
   `cellar_flutter` change, with a test that constructs with it.
4. A breaking change here (a major) needs a `cellar_flutter` major or a
   documented floor raise in the same bump PR; read its changelog
   before you merge it. The gate is `make check` in `cellar_flutter`.

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Web runner fails with `Uint64 accessor not supported by dart2js` | A 64-bit `ByteData` accessor slipped in | Write the value as two 32-bit halves; the `test-guards` target rejects `setUint64`/`getUint64` before Chrome ever sees them |
| `StateError: cellar: Cellar(name:) on native platforms needs roots` | The default constructor opened without `roots:` | By design — pass `StorageRoots(support:, cache:)`, use `Cellar.atPath`, or (Flutter apps) `package:cellar_flutter`'s `openCellar` |
| A battery passes on VM but fails on Chrome | Backend behavior diverged between worlds | The conformance battery is the contract — fix the backend, never fork the battery per platform |
| `git mv` of a case-only rename does nothing on macOS | Case-insensitive filesystem | Two-step rename: `git mv name tmp && git mv tmp Name` |
| `make analyze` clean locally, red in CI | Analysis ran against a stale `.dart_tool` | `dart pub get` first; `make check` does this ordering for you |
