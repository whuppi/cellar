<!-- Generated file — do not edit by hand; changes here are overwritten. -->

# cellar

> Instructions for AI coding agents working in this repository — read by Codex, Cursor, Copilot, Aider, Devin, Junie, Gemini and any tool that follows the [agents.md](https://agents.md) convention. Everything an agent needs is in this repository: this file and `./docs/`.

---

## What this tool does

Cellar is cross-platform object storage for Dart & Flutter — pure Dart,
no Flutter SDK, no plugins: the filesystem (native, dart:io) and
IndexedDB (web, package:web) behind one key/value `StorageBackend`
contract. Remote backends are
bring-your-own: implement `StorageBackend`, run the conformance
battery. On top of the backends
sit composable decorators (chunking for stores with per-record limits,
bring-your-own-crypto encryption) and a `Cellar` facade adding
buckets, key-prefix scoping, lifecycle eviction, and platform-local
materialization (file path on native, Blob URL on web). Native storage
roots are caller-supplied — the core never guesses locations; the
sibling `cellar_flutter` package resolves them for Flutter apps. No
app-domain concepts anywhere — keys in, bytes out.

The architecture, design and reference docs for this code live in `./docs/`. They are the authority on how it is shaped.

---

## Build and test commands

Run these after every code change. A failing test or analyzer error means the task is not done: never silence it with `// ignore:`, `# noqa` or `--no-verify`; fix the cause.

```bash
make check          # full gate: format + analyze + floor + lint-shell +
                    # platforms + test-guards + VM tests + Chrome tests
make test-unit      # VM batteries + native platform suites (dart test)
make test-web       # every battery again in real Chrome (dart test -p chrome)
```

---

## Code style

- Match the existing code in this repository first: naming, comment density, file layout, idiom.
- A comment explains only what the code cannot say: an invariant, a constraint, a surprising choice that matters, a foot-gun. Never history, dates, doc section numbers, or the code restated in English.
- A rename sweeps every reference in one pass — code, docs, comments, tests, configs — until a search for the old name finds nothing.
- No `TODO` in place of a fix, no empty methods, no placeholder comments.

---

## Tool-specific notes

- **The conformance checks are the contract.** Every `StorageBackend` —
  shipped or custom — must pass `StorageBackendConformance`
  (`package:cellar/testing.dart`; the checks are in `lib/src/testing/`)
  identically, on the VM and in Chrome. A new backend's first test is one
  `runStorageBackendConformance` invocation in each runner, the adapter in
  `test/batteries/conformance_battery.dart`, with one `runCapabilityLaw`
  call beside it that lists by hand what the backend offers. A check is
  added in `lib/src/testing/`, never in the adapter.
- **What a backend may lack is a capability, never a throw.** A method of
  `StorageBackend` works on every backend. An optional ability is a field
  of `BackendCapabilities`, present or null, and the layer the application
  calls turns a call that needs an absent one into `CapabilityMissingError`.
  No `throw UnsupportedError` or `throw UnimplementedError` under `lib/`
  outside a `*_stub.dart` file; `make test-guards` refuses it.
- **Prefixes are RAW string prefixes, S3-style.** `list('photos')` matches
  `photos2`; end with `/` to scope to a pseudo-directory. ChunkedBackend's
  physical suffix keys depend on raw matching — do not "fix" this to
  segment-scoped.
- **Write atomicity is a contract.** A failed writeStream never leaves a
  torn object: FileSystemBackend stages to a temp + renames; ChunkedBackend
  writes generation-tagged chunks and swaps the manifest last.
- **Creator disposes.** Decorators never dispose the backend they wrap;
  `Cellar.dispose()` disposes only what it built.
- **Web tests use `dart test -p chrome test/runners/web_runner_test.dart`**,
  never `flutter test --platform chrome` (CanvasKit hang — see
  dart_test.yaml). No 64-bit ByteData accessors anywhere — dart2js has
  none; a guard rejects them.
- **The core never guesses storage locations.** No env reads, no
  conventions, no plugin asks — `roots:` / `atPath` are the only
  sources. Autos belong to `cellar_flutter`.
- **The package is app-blind.** No userId/profileId/domain concepts may
  enter the API. Apps build key schemes on top.

---

## Data, secrets and gitignore

`.gitignore` already covers:

- `data/.env` and every other `.env` flavor (only `.env.example`, `.env.template` and `.env.sample` are committed)
- `data/auth/` (captured tokens, cookies, OAuth credentials)
- `data/db/*.sqlite*` (full app state)
- `cookies*.json`, `*.token`, `*.pem`, `*.key`
- `output/`, `debug/`, `logs/`, `cache/`

Never commit a sensitive file even if it is somehow not ignored — tell the maintainer instead. The ignore file is a second line of defense, not the only check.

---

## Working with AI agents

- **Run the test suite before claiming a task is done.** Always.
- **Fix what you find.** A `TODO` is not a fix: fix it in this pass or tell the maintainer.
- **No backwards-compatibility shims** for code that has not shipped. Code assumes the latest schema and contracts; migrations handle old data once.
- **No refactoring "for cleanliness" without a stated reason.** Suggest it before changing surrounding code.
- **No AI co-author lines in commits.** The maintainer is the author.
- **Never force-push a protected branch** (`prod`, `main`, `dev`), and never skip pre-commit hooks.
