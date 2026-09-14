# Prerelease Changelog

<!--
═══════════════════════════════════════════════════════════════════════
CHANGELOG STANDARD — read before editing. Applies to both changelogs.
═══════════════════════════════════════════════════════════════════════
Two INDEPENDENT lane changelogs — do NOT mirror one from the other:
  • CHANGELOG.pre.md — the prerelease lane (`## X.Y.Z-dev.N`). Add an
    entry per prerelease you cut on dev.
  • CHANGELOG.md — the stable lane (`## X.Y.Z`). Add an entry per stable
    release, CONSOLIDATING the prerelease entries that ship under it.
They share prose but track their OWN version sequences. There is no
`cp + sed` regen: that mirror falsely assumed every prerelease becomes a
same-numbered stable, so it manufactured stable headings for versions
that never shipped — which the release tooling's `--check-versions` flags.
Hand-edit each lane's file directly.

ADDING A VERSION
  Add a heading at the TOP (newest first) of the right lane's file and
  write the summary. Exactly ONE new (untagged) version may sit at the
  top of each file — every heading BELOW it must already have its git tag
  (or a verified `release: no-tag` HTML-comment directive). `--check-versions`
  enforces this at PR + release time: a second un-released version is
  rejected, since it would collapse into the one release the merge cuts.
  Versions, commit lists, tags, publishing — the release tooling owns all
  of it; you only write the human summary.

ENTRY SHAPE
  ## X.Y.Z-dev.0
  <one-line prose lead — only to frame a big release or signal "no
   behavior change"; omit when the bullets speak for themselves>
  - **Breaking:** <what changed> → <migration step, INLINE>   ← always first
  - <upgrade action>                                          ← any required action next
  - Added/Changed <capability or improvement>                ← then improvements
  - Fixed <bug> ([#N](issue-url) reported by [@user](abs-url), [PR #N](abs-url))  ← fixes last

  Order IS the grouping — Breaking → action → added/changed → fixed. No
  `###` subsections: bullet order carries the categories. Only Breaking
  is bold-tagged; everything else is verb-led. Fixes start with "Fixed".

  EXCEPTION — the genesis entry (a ground-up build, no prior published
  version) uses facet tags instead of deltas: **API:** / **Platforms:** /
  etc., describing the new package's dimensions. See the 1.0.0-dev.0 entry.

CONTENT RULES (never change)
  • Migrate from the entry ALONE — breaking changes inline, old → new.
    (pub.dev freezes each version's CHANGELOG as a snapshot, so an entry
    can't rely on anything that later moves.)
  • NEVER link a living doc (README, docs/*) from an entry — it rots when
    the doc moves on.
  • Links point only at IMMUTABLE targets — a PR, commit, or issue:
    ([#N](https://github.com/whuppi/cellar/issues/N) reported by
    [@user](https://github.com/user), [PR #N](https://github.com/whuppi/cellar/pull/N)).
    Credit the issue + reporter when a reported issue drove the fix; the PR
    (or commit) link alone otherwise.
  • No capability inventories — "what's shipped" lives in README +
    docs/CAPABILITY_ROADMAP.md; the changelog says only what CHANGED.
═══════════════════════════════════════════════════════════════════════
-->

<!-- Add new versions below, newest first. -->

## 2.0.0-dev.0

- **Breaking: the vocabulary is the object store's.** A partition is a `bucket` (`PartitionConfig` → `BucketConfig`, `partitions:`/`defaultPartition:` → `buckets:`/`defaultBucket:`, `partition:` → `bucket:`, `copyAcrossPartitions`/`moveAcrossPartitions`/`copyPrefixAcrossPartitions`/`wipePartition`/`movePartition`/`partitionNames`/`validatePartitionName` → the `Bucket` spellings), an engine file is a `DatabaseFile` (`EngineFile*` → `DatabaseFile*`, `engineFile`/`isEngineFile`/`copyEngineFile` → `databaseFile`/`isDatabaseFile`/`copyDatabaseFile`), and one stored thing is an object (`fileSize` → `objectSize`). Identifiers only: every directory name, IndexedDB database and store name, metadata key and sidecar filename is byte-for-byte what it was, pinned by `test/frozen_strings_test.dart`.
- **Breaking:** `FileEncryptor.decryptChunk` now takes a required `isFinalChunk` named argument → add `{required bool isFinalChunk}` to your implementation's signature. Encryptors whose chunk authentication covers finality (the STREAM construction, as in age and Tink's Streaming AEAD) need it to verify a chunk at all; ignore it if yours does not.
- Added a second kind of key beside objects — a database file: one an engine holds open and rewrites in place (a database, a model). `Cellar.databaseFile(key)` answers a filesystem path on native and an IndexedDB database on web; `DatabaseFileHost` is the capability a backend implements beside the 13-method contract, decorators forward it, and `copyPrefixAcrossBuckets` copies a whole prefix, database files included. IndexedDB schema changes now run as rungs on the stored version; orphaned database files are swept at open.
- Changed `EncryptedBackend` to pass `isFinalChunk` from the geometry it already resolves — the header's chunk count for a finalized file, the sidecar/ciphertext-length reconstruction for a streamed one — so a truncated file now fails to decrypt instead of reading as a short file.
- Fixed zero-byte encrypted files failing to read — encryptors that frame an empty file as one empty final chunk (MAC only) no longer trip the geometry check, which now rejects only a final unit shorter than a bare MAC.

## 1.0.0-dev.0

First release — cross-platform object storage for Dart & Flutter.

- **Kinds:** objects (bytes by key) and engine files (a key an engine opens in place — a filesystem path on native, an IndexedDB database on web) via `Cellar.engineFile` and the `EngineFileHost` capability beside the 13-method backend contract.
