The recipes are for the maintainer, who writes the changelog entry.

# Updating cellar

Maintenance recipes. For architecture see
[`ARCHITECTURE.md`](ARCHITECTURE.md). For capability status see
[`CAPABILITY_ROADMAP.md`](CAPABILITY_ROADMAP.md).

---

## When to update

| Trigger | Recipe |
|---|---|
| A dependency bump (a Dependabot or `chore/lockfiles` pull request) | [S1 — Upgrade a dependency](#s1--upgrade-a-dependency) |
| A Flutter SDK pull request (`chore/flutter-sdk`) | [Flutter version pinning](#flutter-version-pinning) |
| A pins pull request (`chore/pins`) | [The pins](#the-pins) |
| A new backend is wanted | [S2 — Add a backend](#s2--add-a-backend) |
| A new decorator is wanted | [S3 — Add a decorator](#s3--add-a-decorator) |
| A backend can hold a space an engine opens in place | [S3b — Make a backend a volume host](#s3b--make-a-backend-a-volume-host) |
| A thing only some backends can do | [S3c — Add a capability](#s3c--add-a-capability) |
| A promise of the backend contract needs a check | [S3d — Add a check to the conformance, conditions or same-key suite](#s3d--add-a-check-to-the-conformance-conditions-or-same-key-suite) |
| A new `Cellar` method or `StorageBackend` member | [S4 — Add a facade method](#s4--add-a-facade-method) |
| An OS behaves differently for a file operation | [S5 — Add an OS quirk](#s5--add-an-os-quirk) |
| Before cutting a release | [S6 — Release](#s6--release) |
| `cellar_ciphers` is on pub.dev for the first time | [After the first release of cellar_ciphers](#after-the-first-release-of-cellar_ciphers) |
| A change reaches what `cellar_flutter` re-exports or forwards | [S7 — Keep the satellite `cellar_flutter` in step](#s7--keep-the-satellite-cellar_flutter-in-step) |
| A browser, or a version of one, is to be run by CI | [S8 — Add a browser to the web rows](#s8--add-a-browser-to-the-web-rows) |
| A release run does not start, or fails | [Release mechanics](#release-mechanics), Failure recovery |

---

## The pinned-behavior watchlist

cellar leans on behaviors that are not part of anyone's semver-stable
API. Every dependency or SDK bump re-verifies the affected rows against
the new version's source (read the source in the pub cache — never
trust memory or docs):

| Pinned behavior | Where it's relied on | Re-verify when |
|---|---|---|
| Native roots are caller-supplied — `initBackendForBucket` throws without them; the core reads no environment | `default_backend_io.dart` | if anyone proposes re-adding convention guessing: autos live in cellar_flutter, never here |
| `package:web` IndexedDB surface (`indexedDB.open/deleteDatabase`, request event model) | `store/idb_requests.dart`, `store/idb_connection.dart` | any package:web major |
| `indexedDB.open(name)` without a version opens an existing database at its current version, and fires `upgradeneeded` with `oldVersion == 0` when absent, which is aborted so no store is created (Safari on an iPhone, seen in 15.4 and 26.2, keeps the name in its list of databases; on 15.4 it is at version 0 and without data) — how volume existence, copy and a newer store's version are read; `indexedDB.databases()` is never called, since Firefox 126 does not answer it while a delete is blocked | `store/idb_connection.dart`, `store/volume_databases.dart` | any package:web major or browser change to open, abort or `upgradeneeded` |
| `kCFURLIsExcludedFromBackupKey` as the backup-exclusion promise, stored in the raw `com.apple.metadata:com_apple_backup_excludeItem` attribute with the value the system's own property layer writes (61-byte plist on macOS, 22 ASCII bytes `com.apple.MobileBackup` on iOS) and read back through the property layer; the deprecated raw attribute whose *name* is `com.apple.MobileBackup` is never used | `os/shared/darwin/darwin_backup_exclusion.dart` | OS majors; both halves are observed end-to-end (roadmap) |
| Windows `DeleteFile` sharing-violation + rename-with-open-handles behavior | `os/platform/windows/windows_file_system_os.dart` tombstones; the real calls are NT calls (`win32_ffi_calls.dart`) that return their status | never expected to change; the CI Windows leg would catch it |
| Windows refuses a rename of a folder that holds an open file (`ERROR_ACCESS_DENIED` or `ERROR_SHARING_VIOLATION`), and POSIX renames it and keeps the open files working | `os/platform/windows/windows_file_system_os.dart` `isFolderInUse`, the volume fence test | never expected to change; the CI Windows leg runs the fence test and accepts either outcome |
| dart2js has NO 64-bit ByteData accessors | everywhere — `make test-guards` rejects `get/setUint64/Int64` in `lib`, `example/lib` and `test` | Dart SDK majors (if dart2js ever grows them, the guard can relax) |
| `dart test -p chrome`, never `flutter test --platform chrome` | `make test-web` | flutter_test bumps — CanvasKit hangs headless Chrome (see dart_test.yaml) |
| Every string cellar persists — filesystem suffixes, directory names, IndexedDB database and store names, metadata keys, sidecar filenames | `test/platform/native/frozen_strings_battery.dart` | any rename sweep — a renamed identifier is free, a renamed stored string orphans every object already written |

---

## Flutter version pinning

cellar is pure Dart and needs no Flutter SDK, but the repository pins
one: `.fvmrc` names the Flutter release, and the `Makefile` runs every
gate through `fvm dart`, so that release supplies the Dart SDK for the
gates and for CI. `.fvmrc` is the only place the version is written; the
`environment.sdk` range in `pubspec.yaml` is the floor consumers need and
moves by hand only when the code needs a newer Dart.

### The pins

| Pin | Holds | Bumped by |
|---|---|---|
| `.fvmrc` | The Flutter SDK release | The `flutter-sdk` job of the shared `upgrade-check.yml`: a draft pull request from `chore/flutter-sdk`, daily at 08:00 UTC |
| `pubspec.lock` | The resolved dependency versions | The `lockfiles` job of the same workflow (`chore/lockfiles`, in-range updates); Dependabot (weekly, pub only, into `dev`) for the constraints |
| `tool/versions.env`, `PANA_VERSION` | The pana version the `platforms` gate runs | The `pins` job of the shared `upgrade-check.yml` (`pins: true`), which raises the pins every package shares and opens a draft pull request from `chore/pins`; it tracks the latest pana on pub.dev |
| Every `uses:` ref in `.github/` | The `whuppi/ci` version and the third-party action SHAs | The `action-refs` sweep of the same workflow (`chore/action-refs`); Dependabot has no `github-actions` entry on purpose |
| The fvm, Chrome and gate-binary pins | The tools the shared actions install | `whuppi/ci` itself; they arrive with a `whuppi/ci` release |

The Flutter pin and `PANA_VERSION` move together. the stamped platforms gate
installs the pinned pana on the SDK `.fvmrc` selects, and pana needs a
recent stable SDK: when the SDK cannot run the pinned pana, the install
fails loudly and `make platforms` goes red. A `chore/pins` pull request
that raises `PANA_VERSION` can therefore need the `chore/flutter-sdk`
pull request first, and an SDK pull request is checked with
`make platforms` for the same reason.

### Upgrading Flutter

A `chore/flutter-sdk` pull request changes only `.fvmrc`. What it can
still break is code, which the steps below find.

1. Read the Flutter and Dart release notes and breaking-change guides of
   every release between the old pin and the new one.
2. For each change, search this repository for what it touches and apply
   its migration. Run the `dart fix` code a guide names, then
   `fvm dart fix --apply` once more.
3. Run `make platforms`. When it fails on the pana install, move
   `PANA_VERSION` as the previous section says.
4. Run `make check`. A failure of `analyze-floor` after a fix means the
   fix uses an API newer than a lower bound in `pubspec.yaml`; raise the
   bound (S1, step 3).
5. Add the `test-all` label, press "Re-run all jobs" on the Checks run, since
   a label counts from the next run on, and read every row.
6. Merge the pull request whole, or keep it open.

`example/` holds one Dart file and a README, with no platform folders.
`example_flutter/` has two, `android/` and `ios/`, which come from Flutter's
app template. After an upgrade, make a new app with the new Flutter in a
folder outside the repository (`flutter create --platforms=android,ios`),
compare its two folders with these, and take over what the template changed.

---

## S1 — Upgrade a dependency

1. Read the changelog between current and target (pub cache:
   `~/.pub-cache/hosted/pub.dev/<pkg>-<version>/CHANGELOG.md`).
2. Re-verify every watchlist row for that package against the new
   source.
3. `make check` — the floor gate (`analyze-floor`) proves the lower
   bounds stay honest; bump them if the new code needs newer APIs.

## S2 — Add a backend

1. New sibling folder under `lib/src/backends/<name>/` implementing
   `StorageBackend`, `listPage` included: a page of at most `limit`
   entries and a cursor in a form of your own, which you refuse with an
   `ArgumentError` when it is not one you made for that prefix (`cursorKey`
   in `lib/src/contract/list_page.dart` does it for a tag and a key).
   Platform-variant code follows the seam rules
   (**The platform seam** in `ARCHITECTURE.md`): plain-named switch,
   `_io`/`_web` files, and an `_unsupported` default that mirrors the full surface.
2. `cellar/` and the shared layers (`foundation/`, `contract/`, `rules/`) are
   not touched. If the backend needs a
   BYO seam (a transport or client interface), the interface lives in the backend's
   own folder.
3. Entrypoint: export from `backend.dart`, or give it its own
   `lib/cellar_<name>.dart` barrel when its deps shouldn't ride along.
4. **Its first test is one `runStorageBackendConformance` invocation in
   each runner** (`test/runners/`). Backend-specific behavior gets its
   own battery; anything genuinely platform-bound goes under
   `test/platform/`.
5. `make platforms` — a new dependency can silently drop platforms
   from pana's walk; check its pubspec and barrel imports before
   importing it.
6. Roadmap section + changelog entry. The gate is `make check`.

## S3 — Add a decorator

Same as a backend but under `lib/src/decorators/<name>/`: implement
`StorageBackend` (or extend `ForwardingBackend`), wrap `inner`, never
dispose what you didn't create. Build its `capabilities` from the inner
backend's with the full `BackendCapabilities` constructor, offering only
what the decorator can still deliver. Conformance-run it over `InMemoryBackend` in both runners (the
encrypted invocation is the template), and add a `runCapabilityLaw`
call beside each with the exact set it offers. If it composes with
others, add a stack to `stack_battery.dart`. The gate is `make check`.

## S3b — Make a backend a volume host

A volume is a space inside a bucket that an engine opens in place and
rewrites — see **Volumes** in `ARCHITECTURE.md` for the kind and **The
per-backend truths** for how the two backends differ. A backend earns the
capability only when it can hand an engine something to open; a remote
object store cannot, and stays a plain backend.

1. Write a class that `implements VolumeHost` (`create`, `forms`, `keys`, `size`,
   `delete`, `copyTo`, `moveTo`) and offer an instance of it as `volumes:`
   in the value the backend answers from `capabilities`. It is an object of
   its own, never the backend: the backend's `delete` is an object's. A
   decorator is not a host: it offers its inner backend's `volumes`.
   Answer the `Volume` form the backend speaks (a folder, an IndexedDB
   database and an OPFS folder ship). A backend that is truly a fourth kind
   adds a subtype of `Volume`: a minor version may do that, since the type is
   not sealed. Give it a branch in `ScopeVolumes.volumeCreate`, and name it in
   the changelog.
2. `create` makes the volume when there is none and answers the same volume
   when asked again, also when two instances ask at once: decide it in one
   step of the store (a lock, a transaction), never by looking and then
   making. Give each volume that is made a random incarnation id as part
   of what the engine is given, so a delete can remove the incarnation and
   a later `create` can never hand an old engine the new volume. It touches no
   bytes.
3. The volume space is outside the object space: no override of `exists`,
   `head`, `list`, `listPage`, `delete`, `deletePrefix` or `copy` sees
   it, and no change of it raises the commit count `OtherWriters` reports.
4. `delete`, `copyTo` and `moveTo` keep the contract: a delete or move
   either succeeds, or throws `VolumeInUseError` having changed nothing. They
   never wait for an engine and do not promise to see one. An engine still open
   on the old place never touches a volume created later under the old key,
   since the host never makes the name of the old place again. `copyTo` and `moveTo`
   throw `ObjectNotFoundError` for a source with no volume and `KeyConflictError` for a destination that has one;
   they reach the destination through `dest` and throw `ArgumentError`
   when it belongs to another kind.
5. Every step that a crash can cut leaves the old volume or the new one,
   whole: a rename in one step on a filesystem, one transaction on a
   store. What a crash leaves behind (a trash folder, a half copy) is
   removed by a sweep at open that never slows the open. What a delete left
   goes at once; what a copy is filling goes only when no instance holds its
   lock (with no locks: at an opening on a filesystem, after a day on web), since another instance may be
   running it, and a copy swept late fails instead of committing. No lock is held across a copy or a removal.
6. The stub mirrors the surface, so the analyzer resolves real
   signatures on every platform.
7. Battery under `test/platform/<world>/`, invoked from that world's
   runner. Cover the fence (an open engine, then a delete), one incarnation
   under a race, a crash at each step, that no object operation sees a
   volume, and the bulk operations.
8. Roadmap row + changelog entry, and a row in the per-backend truths
   table if the new host answers any of them differently. The gate is
   `make check`.

## S3c — Add a capability

A capability is something only some backends can do, offered as a field of
`BackendCapabilities` (see **Capabilities** in `ARCHITECTURE.md`).

1. Define the interface the caller will use, in `lib/src/contract/capabilities/`, and export
   it from `backend.dart`.
2. Add a nullable field of that type to `BackendCapabilities`, as an optional
   parameter of the full constructor with no default (a `bool` defaults to
   `false`), and to its `none()` constructor. Only the fields 2.0.0 was
   released with are required: a required one added later is a major version,
   since every backend and wrapper an application wrote stops compiling.
3. No compile error lists the places that must decide, so search `lib/` and
   `test/` for `BackendCapabilities(` and decide at each one by its rule: a backend that can do it offers a
   private object that does it, never itself (**Capabilities** says why); a
   decorator offers its inner backend's value only when it still delivers it
   (an encryption layer that changes the bytes does not), and null
   otherwise. Update the table in **Capabilities** and the capability
   tests in `stack_battery.dart` and the platform suites, which pin the
   value of every stack the package builds. Add the field's name to
   `capability_law_battery.dart`, with its real use and its refusal, and to
   the `offers` of each stack that declares it: what a scope does without it
   is `CapabilityMissingError`, never a throw from inside a backend.
4. A caller reads `backend.capabilities.<field>`. A type test or cast to
   the interface in `lib/` fails `make test-guards`: add the interface to
   that guard in the `Makefile`.
5. Changelog entry and roadmap row. The changelog tells the author of a
   wrapper that the wrapper hides the new capability until it offers it. The
   gate is `make check`.

A later ability of a capability that is already there is a second interface
that extends it, never a new member or parameter: an application implements
the first one. Cellar asks for the second by type, in one place
(`AgeKeepingMover` over `ObjectMover`, in `StorageScope.move`, is the shipped
example). `test/guards/interface_members.txt` holds the members of every such
interface, and its guard refuses a change of one.

`make interface-members` writes that file from the sources, and prints each line
it changed. Nothing else writes it: not a gate, not a hook, not an edit by hand.
A new interface adds lines, and that is no break. When a pull request changes or
removes a line that a release has, its reviewer asks two questions. Is this the
next major version? If it is not, why is the new ability no new capability and no
second interface? Without an answer to the second, the sources go back and the
file with them. A line that no release has yet can change freely.

## S3d — Add a check to the conformance, conditions or same-key suite

1. Write the check in the law file that holds its law: `lib/src/testing/<suite>/<law>_law.dart`. A law file holds one `void xLaw(Suite s, …)` and nothing else; guard T1 refuses another top-level declaration. A new law gets its own file, named for what it proves, and its suite's orchestrator calls it where the check runs: `storageBackendChecks` in `storage_backend_conformance.dart`, `conditionsChecks` in `conditions_conformance.dart`, `sameKeyChecks` in `same_key_conformance.dart`. Write the groups with `s.group`, `s.check` and `s.setUp`, and the law's own `expect` alias (`final expect = s.expect;`). A helper that laws share goes in a file that does not end `_law.dart`.
2. The order and the names of the checks are public behaviour. `test/guards/kit_check_names.txt` is the golden list, and `test/guards/kit_check_names_guard_test.dart` fails until a new check is added to it in the position it runs. Add the line in the same change, and say so in the changelog.
3. The adapters in `test/batteries/` pick the check up as one test per check. A probe that holds a call open inside cellar's own layers is not a check: it goes in `test/batteries/same_key_battery.dart`.
4. A check about something a backend may not offer ends with `s.notApplicable(reason)` rather than returning early.
5. A matcher the kit does not have goes in `lib/src/testing/kit/expect.dart`, with its rows (matching and not matching) in the agreement table of `test/batteries/testing_library_battery.dart`, which holds it to `package:test`. Nothing under `lib/` imports a test framework.
6. Changelog entry, and the roadmap row if the check pins a new promise. The gate is `make check`.

## S4 — Add a facade method

1. In 2.x nothing is added to `StorageBackend`: an application implements it,
   so a new member or parameter stops its backend from compiling, and that is
   a major version. What a backend can newly do is a capability (S3c). In a
   major version, a member that belongs to the per-backend contract goes on
   `StorageBackend`, must be implementable by every backend, and gets
   conformance cases that pin it.
2. Facade-level orchestration (cross-bucket, lifecycle, scoping)
   goes on `Cellar`, routed through `StorageScope`. Results must speak
   scope-relative keys (`storage_scope.dart` `_unscoped` is the rule).
3. Battery coverage in `cellar_battery.dart` (or `scope_battery.dart`),
   which runs on both worlds automatically.
4. If the capability is user-visible, it earns a section in
   `example/main.dart` and its pinned lines in
   `test/example/expected_output.txt`; the gate is `make check`.

## The bound of a test

A test has 5 seconds, or the `t(N)` it states, on the reference machine with its
file run alone. The bound finds a hang and a test that grew, so it moves by one
thing only: `SLOWDOWN`, which a row or a person on a slow machine states. A test
may use at most half of its bound there. `make test-headroom` names each one that
uses more. Cut it into smaller tests that prove the same together; never raise
its number, excuse it or run it again until it passes. On a busy machine only a
run that names nothing counts, so judge a named test again when the machine is
quiet: the line of its file gives the load.

---

## S5 — Add an OS quirk

One new override of a `FileSystemOs` port member on the subclass for that
OS (or a new subclass wired into `currentFileSystemOs()` in
`os/current_file_system_os.dart`, the one file that reads `Platform`). A member
the port lacks is added to the port, to `DartIoFileSystemOs` and to
`VolatileFileSystem` together. Never an inline branch in the backend or under
`store/`.
White-box tests import the native file directly and build the backend with `fileSystemBackendWithSeams`;
cross-OS behavior is testable from any host that way, with the real-OS
CI leg as the final proof. The gate is `make check`.

## S6 — Release

A release is a changelog entry that reaches `dev` (a prerelease) or
`prod` (a stable release). Versions, tags and publishing belong to the
shared release workflow; **Release mechanics** below holds the rules and
the failure table.

1. Read the released floor: `git fetch --tags origin`, then the changelog
   as it stands at the newest tag.
2. Write the entry from the diff since that tag, in the standard each
   changelog links. A breaking
   bullet also needs its section in `docs/MIGRATION.md`.
3. Preview what pub.dev will show as the changelog (see **Release
   mechanics**, "Preview the pub.dev changelog").
4. Run `make test-guards`: it checks the entry's shape and its
   migration section.
5. Run `make test-cross-version`. It is not part of `make check`: it runs the
   cross-version suites against the v1.0.0 tag, then `make migration-before`
   (every Before sample of `docs/MIGRATION.md` compiles against the tag) and
   `make migration-cases` (the store samples, run on the tag and on HEAD).
   It needs Chrome. Run `make migration-cases` alone when only the samples
   changed.
6. Run `make ask-mutation`: every ask test must be killed and none may
   survive. It is too slow for `make check`, so it runs here, before a
   release.
7. Run `make test-headroom` on a quiet machine: it must name no test (see
   [The bound of a test](#the-bound-of-a-test)).
8. Follow the prerelease or the stable steps in **Release mechanics**.
   The gate is `make check` green on the pull request. A new tag also needs
   its committed stores: follow **After a release tag**.

A format spec file that a `v*` tag holds is frozen: its bytes at HEAD equal its
bytes at that tag, and it is never deleted. A change to a frozen spec is a new
minor (additive) or a new major spec file, and the freeze guard in
`test/guards/spec_freeze_guard_test.dart` fails on any other change.

---

## After the first release of cellar_ciphers

The example uses `cellar_ciphers`, which is published after `cellar`. Until then
its three checks are `local` in `tool/support.yaml`: they have no row, and only a
machine with a checkout of that package runs them. Once it is on pub.dev:

1. In `test/example/pubspec.yaml` and `example_flutter/pubspec.yaml`, replace
   `any` with the published version, and delete each `pubspec_overrides.yaml` on
   your machine. Commit `example_flutter/pubspec.lock`.
2. In `tool/support.yaml`, replace each `local:` with the keys of a check that has
   rows, as `test-byob` has them. `analyze-example` runs at one cell. `test-example`
   and `verify-example` take `inner_limit_seconds: 60` and `hung: test-hung`, and
   run on Linux, macOS and Windows; `verify-example` also takes `not_in_check`.
3. Under `never`, say that neither runs on a phone, nor on the Dart floor, which is
   older than the Dart that `cellar_ciphers` needs. Add their `rows`.
4. Put `test-example` and `verify-example` back into the list in
   `test/guards/test_bounds_test.dart`.
5. In the `Makefile`, take the empty `cellar_ciphers` package out of
   `test-device`, so that a phone row always runs the tour too.
6. Run `make support-write`, then `make check`, which must name nothing as not run.

## After a release tag

The tag's own code writes its committed stores, so after the tag exists a
person only adds data. The folder `test/fixtures/compat/<tag>/` may be there
already: the first tag of a new format brings the stores of that format, written
just before the tag. Nothing in it changes any more; new stacks go beside them.
Run these in order, from the repository root, with the tag fetched.

1. Add the tag's row to `compatTags` in `tool/compat/core/fixture_stacks.dart`:
   `api` (1 or 2), the native `stacks`, and the web `webStacks`. An api 2 tag
   writes `plain`, `encrypted` and `partStore` natively, and `webPlain` and
   `webEncrypted` in the browser. Ciphertext does not compress, so the two
   encrypted stacks write smaller bodies: the web one by `webEncryptedPlan`, and
   the native edge seeds (101 to 104) by `sealedEdgeOpMix`. That mix draws the
   ops of the plain stack's edge seeds with their long lengths at a quarter, one
   byte either side of whole 4096-byte chunks, the size these stores seal in.
   Both also hold seed 403, drawn by `oneChunkOpMix`: an empty body, one chunk,
   and one byte either side of it.
2. Fill `tool/formats.yaml`. For each row whose spec file the tag is the first to
   hold, set `tags: {<minor>: <tag>}` and add its `fixtures:` folders under
   `test/fixtures/compat/<tag>/` to those listed. `make test-guards` prints each
   row it wants and the exact line to write.
3. `make compat-fixtures TAG=<tag>` and `make compat-web-fixtures TAG=<tag>`.
   Each writes only the runs whose files are missing and prints a line for each
   run it skips. A run with only one of its two files fails.
4. `make compat-manifest TAG=<tag>` adds a row to the folder's `MANIFEST.json` for
   each new pack, or writes the file when there is none. Never edit it by hand:
   once the tag exists, new rows are the only change the guard allows.
5. Commit, then `make test-guards` must be green: the guards read the commit.
6. `dart test test/runners/native_committed_stores_runner_test.dart
   test/runners/native_earlier_stores_runner_test.dart -n <tag>` and
   `dart test -p chrome test/runners/web_runner_test.dart -n <tag>`: the
   committed-stores batteries for the tag.
7. To check the committed files without writing them, run the two make targets
   again with `VERIFY=1`. The web run compares each record's answers and dump; a
   native run compares the same and writes nothing.

A web run on a Mac with Chrome that asks for the keychain needs
`CHROME_EXECUTABLE` set to a script that adds `--use-mock-keychain
--password-store=basic` to Chrome. Keep that script outside the tree.

---

## S7 — Keep the satellite `cellar_flutter` in step

`cellar_flutter` is the one satellite: it depends on the published
`cellar` release (the caret floor of `cellar` in its `pubspec.yaml`) and re-exports
`package:cellar/cellar.dart`. It is never a submodule or a path
dependency; local co-development uses its pub overrides file.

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

## S8 — Add a browser to the web rows

The web suite is one file and the browser is a variable
(`docs/ARCHITECTURE.md`, **Browsers**). A new browser is a new group of
rows, never a new test file.

1. Run the runner in it once, on the machine that has it:
   `make test-web BROWSER=<name>`, with a name the `test` package knows.
   Read every failure before changing anything: a test that waits for a
   person (a permission prompt) needs the machine set up, a test that fails
   on an answer needs the code or the test fixed.
2. What the machine needs goes into a `whuppi/ci` capability, set by a
   flag on the row (`firefox: true`, `safari: true`), never into the
   `Makefile`.
3. Add the browser as a value of the `browser` factor in `tool/support.yaml`,
   with the row key that sets its machine up, and a row for each system that
   can host it; then `make support-write`. The rows of `checks.yml` are
   written from that file, never by hand: the first system is the base row
   and the tool marks the others as portability rows.
4. Never add a skip for the browser. When it truly behaves differently,
   the test states what it expects there.
5. A combination the new browser adds and no row runs needs its reason: a
   rule under `verdicts` of the `web` world. `make support` names each one
   that has none.

---

## The Linux versions

The Linux rows are what the Dart SDK needs. cellar adds nothing to that. They
were measured with Dart 3.13.0, 3.13.3 and 3.14.0 on eight systems. On each one
where Dart starts, a program wrote, read and deleted one object. The x64 runs
were emulated. Debian 10 and AlmaLinux 8 have glibc 2.28, and AlmaLinux 9 has
2.34. Dart itself supports fewer systems: "Debian stable, Ubuntu LTS under
standard support" ([its system requirements](https://dart.dev/get-dart)).

On Linux Arm64 (kernel 6.8, glibc 2.41, ext4), all native tests of cellar
passed, the encryption tests and the example too. Not run there: real x64
hardware, musl, Btrfs, XFS, NFS or SMB, and a power cut.

---

## S9 — Call a new browser API or system symbol

Every call that leaves Dart is made in a seam folder (`seams` of
`tool/support.yaml`), and the support lock holds each one with the first
version of every browser or system that has it. `make support` fails when
the code and the lock differ, and when a call is newer than the floor of a
promised range.

1. Write the name as a string literal at the call (`lookupFunction(...)`,
   `getProperty('x'.toJS)`, `has('x')`). The scan reads a name only where
   it is a literal, and `make support-lock` stops on one it cannot read.
2. Run `make support-lock`, then `make support-write`, and commit the
   lock, `docs/SUPPORT.md` and `test/platform/web/support_probe.dart` with
   the code. The lock step downloads the makers' tables at the pins of
   `tool/versions.env`.
3. `call-above-floor` means a promised browser or system does not have the
   call. Choose one: do without the call; detect it and take another path,
   then state that as an entry of `exceptions` with the reason; or raise
   the floor. A minor version may do that only when Flutter, Dart or the
   browser's maker no longer supports the old one (README, Where it runs),
   and the changelog names it. Any other raise is a major version.
4. A browser name the code reads as text has no type, so `names` says what
   it is, once.
5. A system symbol the table of the shared CI lacks
   (`tool/native_symbols.yaml`) is added there, with the
   vendor's page and its quoted words, and reaches this repository with the
   next version of the shared CI.

---

## Release mechanics

Versions, tags and publishing belong to the shared `whuppi/ci` release
workflow, which `.github/workflows/release.yml` calls. The shared engine
is described in `docs/ARCHITECTURE.md` of [whuppi/ci](https://github.com/whuppi/ci)
under "The release surface"; the modes of whuppi/ci's release script are
listed in that script's header. This section holds what is cellar's own.

### Branches and lanes

| Branch | Changelog file | Releases | Approval environment |
|---|---|---|---|
| `dev` | `CHANGELOG.pre.md` | Prereleases, `X.Y.Z-dev.0` | `dev` |
| `prod` | `CHANGELOG.md` | Stable releases, `X.Y.Z` | `prod` |

Pull requests target `dev`. A stable release reaches `prod` through a
pull request from `dev`. The publish job waits for the approval of the
environment named after the branch. The two lanes are independent: each
file keeps its own version sequence, the stable lane skips a prerelease
heading, and the prerelease lane skips a stable heading.

`version: 0.0.0` in `pubspec.yaml` is a placeholder. The release stamps
the heading's version into the tagged commit only.

### Rules

- Change `dev` and `prod` through pull requests.
- Never force-push `dev` or `prod`, and never skip a git hook.
- Keep one untagged heading at the top of each changelog file. Every
  heading below it already has its git tag. `Checks` and the release
  gate reject a second untagged heading.

### Prerelease

1. Pull request: add `## X.Y.Z-dev.0` at the top of `CHANGELOG.pre.md`
   with the summary, in the pull request that carries the change or in
   its own.
2. Pull request: wait for `Checks` to pass, then
   squash-merge into `dev`.
3. Automatic: the push touches `CHANGELOG.pre.md`, so `Release` starts.
   The gate fires when the push added a heading. The archive is built from
   the stamped tree and checked by `make archive`: when that fails, no tag
   is made. `discover` stamps the version over the `0.0.0` placeholder in
   a tag commit and creates the GitHub release, then `git-install-note`
   adds the git install snippet.
4. Manual: approve the `dev` environment. The publish job uploads the
   archive that was checked and adds the pub.dev install snippet.

### Stable

1. Pull request: add `## X.Y.Z` at the top of `CHANGELOG.md`,
   consolidating the prerelease entries that ship under it, and merge it
   into `dev`. The push touches `CHANGELOG.md`, which the `dev` lane does
   not read, so nothing is released.
2. Pull request: open a pull request from `dev` to `prod` titled
   `release: promote dev to prod — X.Y.Z` and merge it with a merge
   commit. The `1.0.0` promotion is the model: `git log --merges origin/prod`.
3. Automatic: the push to `prod` touches `CHANGELOG.md`, so `Release`
   starts and runs the same gate, `discover` and `git-install-note`.
4. Manual: approve the `prod` environment; publish runs.

After a promotion the merge commit exists on `prod` only, so `prod` is one
commit ahead of `dev`.

### Run a release by hand

Use this when `Release` did not start, or to repeat it. `--ref` is the
branch the workflow runs on, `--field branch` is the input the release
reads, and the two must match:

```bash
gh workflow run "Release" --repo whuppi/cellar --ref dev --field branch=dev
```

Without a before-commit, the gate falls back to a tag check: when the top
heading already has a tag, the run is skipped.

### Rebuild a release

When the GitHub release exists but its notes or stamped content are wrong,
and the version has not reached pub.dev, delete the release and the tag,
then run the release by hand:

```bash
gh release delete vX.Y.Z --repo whuppi/cellar --yes
git push origin --delete refs/tags/vX.Y.Z
```

`discover` skips a version whose release exists, which is why the delete
comes first.

### Preview the pub.dev changelog

`release.sh --stamp-changelog` overwrites `CHANGELOG.md` in the folder it
runs in, so run it in a copy. It needs `GITHUB_REPOSITORY` and a checkout
of whuppi/ci:

```bash
mkdir -p "$TMPDIR/changelog-preview"
cp CHANGELOG.md CHANGELOG.pre.md pubspec.yaml "$TMPDIR/changelog-preview/"
cd "$TMPDIR/changelog-preview"
GITHUB_REPOSITORY=whuppi/cellar bash <whuppi/ci checkout>/tool/ci/release.sh --stamp-changelog vX.Y.Z
```

The stamped file is `CHANGELOG.md` in the copy.

### Failure recovery

| Failure | Fix |
|---|---|
| `Release` did not start after a merge | The push did not touch the lane's changelog file, or it added no heading. Run the release by hand |
| `Version sanity` failed | Two untagged headings sit in one file. Merge them into the higher version, open a pull request to the lane's branch, and the gate runs again |
| `discover` failed, no release exists | Re-run the failed jobs; `discover` skips a version whose release exists |
| A release exists, publish failed | Re-run the failed job. It uses the `PUB_CREDENTIALS` secret and the environment of the branch |
| Wrong release notes or stamped content | Rebuild the release, as above |

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Web suite fails with `Uint64 accessor not supported by dart2js` | A 64-bit `ByteData` accessor slipped in | Write the value as two 32-bit halves; the `test-guards` target rejects `setUint64`/`getUint64` before Chrome ever sees them |
| `StateError: cellar: Cellar(name:) on native platforms needs roots` | The default constructor opened without `roots:` | By design — pass `StorageRoots(persistent:, purgeable:)`, use `Cellar.withBackends` over a `FileSystemBackend`, or (Flutter apps) `package:cellar_flutter`'s `openCellar` |
| A battery passes on VM but fails on Chrome | Backend behavior diverged between worlds | The conformance battery is the contract — fix the backend, never fork the battery per platform |
| `git mv` of a case-only rename does nothing on macOS | Case-insensitive filesystem | Two-step rename: `git mv name tmp && git mv tmp Name` |
| `make analyze` clean locally, red in CI | Analysis ran against a stale `.dart_tool` | `dart pub get` first; `make check` does this ordering for you |
| `Release` did not start after a merge | The push touched neither changelog file, or added no heading | Run the release by hand (**Release mechanics**, Failure recovery) |
| `Release` stops at `Version sanity` | A changelog file holds two untagged headings | Merge them into the higher version (**Release mechanics**, Failure recovery) |
| `make platforms` fails on the pana install after a pins or SDK pull request | The pinned SDK cannot run the pinned pana | Merge the `chore/flutter-sdk` pull request first (see **The pins**) |
| `make analyze-floor` fails after a Flutter SDK pull request | A fix for the new SDK uses an API newer than a lower bound in `pubspec.yaml` | Raise the bound (S1, step 3) |
