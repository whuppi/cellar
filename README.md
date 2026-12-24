<!--
  Banner stays <picture> for GitHub's dark/light rendering. pub.dev strips
  <picture> when sanitizing the README and falls back to the inner <img>
  (the light variant) — which renders fine there. The heavy *-3x.png
  sources stay tracked in git; only the optimized *-web-min.webp files
  ship in the pub archive (see .pubignore). Drop the <picture> wrapper
  once pub.dev renders it. Tracking: dart-lang/pub-dev#5923.
-->
<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)"  srcset="assets/cellar-banner-dark-web-min.webp">
    <source media="(prefers-color-scheme: light)" srcset="assets/cellar-banner-light-web-min.webp">
    <img alt="cellar — cross-platform object storage for Dart & Flutter"
         src="assets/cellar-banner-light-web-min.webp" width="100%">
  </picture>
</p>

<p align="center">
  <a href="https://pub.dev/packages/cellar"><img src="https://img.shields.io/pub/v/cellar.svg" alt="pub package"></a>
  <a href="https://pub.dev/packages/cellar/score"><img src="https://img.shields.io/pub/likes/cellar" alt="likes"></a>
  <a href="https://pub.dev/packages/cellar/score"><img src="https://img.shields.io/pub/points/cellar" alt="pub points"></a>
  <a href="https://github.com/whuppi/cellar"><img src="https://img.shields.io/github/stars/whuppi/cellar?style=flat&logo=github" alt="GitHub stars"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="license: MIT"></a>
</p>

An object store for Dart & Flutter: buckets, keys and prefixes, over the native filesystem, IndexedDB, or a backend you bring yourself. Buckets clean themselves up on rules you set, keys can be scoped per user, encryption is yours to plug in, and every read and write streams, so a large object never sits in memory whole.

Pure Dart: no Flutter SDK, no plugins. The same package runs in a phone app, a desktop tool, a CLI, and a server. Writes are atomic, errors are typed values, streams never buffer a whole object, and nothing in your code ever branches on platform.

> **Building a Flutter app?** You want [`cellar_flutter`](https://github.com/whuppi/cellar_flutter) — one `openCellar()` call resolves the storage roots on every platform (on Android only the app itself can ask for them) and re-exports this entire API.

> like it? a [⭐ star](https://github.com/whuppi/cellar) or [👍 like](https://pub.dev/packages/cellar) is the entire marketing budget. [Bugs & features →](https://github.com/whuppi/cellar/issues)

---

<details>
<summary><b>👀 Peek inside</b></summary>

- [Install](#install)
- [Quick start](#quick-start)
- [The model](#the-model)
  - [Keys](#keys)
  - [Buckets](#buckets)
  - [Tenant scoping with `keyPrefix`](#tenant-scoping-with-keyprefix)
- [Which call do I use](#which-call-do-i-use)
- [Usage](#usage)
  - [Store](#store)
  - [Stream](#stream)
  - [Change only if unchanged](#change-only-if-unchanged)
  - [Lifecycle](#lifecycle)
  - [Encrypt](#encrypt)
  - [Materialize](#materialize)
  - [Volumes](#volumes)
  - [Your own folder — `FileSystemBackend`](#your-own-folder--filesystembackend)
  - [Bring your own backend](#bring-your-own-backend)
- [Error handling](#error-handling)
- [Going back to an older build](#going-back-to-an-older-build)
- [Platform support](#platform-support)
- [What cellar is not](#what-cellar-is-not)
- [Not in the box](#not-in-the-box)
- [For maintainers](#for-maintainers)
- [Docs](#docs)

</details>

---

## Install

```yaml
dependencies:
  cellar:
```

No platform setup, no permissions, no per-platform Dart.

One rule up front: **the core never guesses where your data lives.** You pass a `roots:` pair on native, or hand `Cellar.withBackends` a `FileSystemBackend` over a folder of your own; web needs nothing (IndexedDB). Flutter apps skip even that — [`cellar_flutter`](https://github.com/whuppi/cellar_flutter)'s `openCellar()` resolves the locations on every platform. The split is deliberate: cellar knows *how* to store on each system, your app says *where*, and `cellar_flutter` is only the Flutter way of saying where ([How and where](https://github.com/whuppi/cellar/blob/dev/docs/ARCHITECTURE.md#how-and-where)).

---

## Quick start

Construct, open, use, dispose — the whole lifecycle:

```dart
import 'package:cellar/cellar.dart';

final cellar = Cellar(
  name: 'my_tool',
  roots: StorageRoots(
    persistent: '/var/lib/my_tool',   // persistent buckets
    purgeable: '/var/cache/my_tool',  // buckets the system may delete
  ),
);
await cellar.open();

await cellar.write('photos/sunset', imageBytes, contentType: 'image/png');
final bytes = await cellar.read('photos/sunset');
final exists = await cellar.exists('photos/sunset');
await cellar.delete('photos/sunset');

await cellar.dispose(); // on shutdown, profile switch, etc.
```

That's the shape of every call: a `/`-separated key in, bytes or metadata out — `write`, `read`, `head`, `list`, `copy`, `move`, `materialize`.

Same code on every platform: native lands in real files under the app's private directory, web lands in IndexedDB (large objects chunked automatically, so a 1 GB blob doesn't OOM the tab).

<details>
<summary><b>🧩 the four lifecycle stages, precisely</b></summary>

<br>

1. **Construct** — `Cellar(...)`. Synchronous. Validates the configuration, stores it. No IO.
2. **Open** — `await cellar.open()`. Creates bucket directories, applies OS attributes (backup exclusion), sweeps Windows tombstones, runs `clearOnOpen` rules, starts the lifecycle timer. Idempotent.
3. **Use** — every data method, all async.
4. **Dispose** — `await cellar.dispose()`. Stops the lifecycle, finishes what runs, disposes the backends it built. A disposed cellar can't be opened again — construct a new one.

Operations before `open()` or after `dispose()` throw `StateError` — the lifecycle can't be half-entered.

</details>

---

## The model

Two organizational concepts. Everything else is a feature attached to them.

### Keys

Keys are a grammar, not file paths: `/`-separated segments of `[a-zA-Z0-9][a-zA-Z0-9._-]*`. No traversal, no leading/trailing or doubled `/`, nothing Windows-unsafe. The same key works on every backend, and `validateKey` / `validatePrefix` are exported so you can pre-check user input. Letter case counts on every platform: `photos/a` and `Photos/a` are two objects. The file that holds an object has a name that cellar makes from the key, so never build a file path from a key: `materialize` gives you a path that other code can open.

Two more rules apply to every key, and they are the same on every platform. A segment may not end in `.meta.json` or contain `.cellar_write.` or `.cellar_tombstone.`, because on the filesystem cellar keeps its own files under those names, so every operation that takes a key refuses such a key with `InvalidKeyError`, reads and deletes included. A key with one of these segments is not a key. And a key cannot be both an object and a folder of other objects: while `albums/summer` is an object, `albums/summer/1` is refused, and the other way round (`KeyConflictError`, naming both keys). An object lives at its key's path, and a path is a file or a folder, never both. Overwriting is fine, a key is free again after you delete the object in the way, and a web store that an earlier version filled with both keys keeps working for both.

A key may have at most 320 characters, counted as the key the backend is given, a scope's prefix included, and the same on every platform. A call that would create a longer key is refused before anything is written, with `KeyTooLongError` (a kind of `InvalidKeyError` that names the key, its length and the limit): a write, a streamed write, a copy or move onto it, a volume, and a prefix copy or move whose one destination (an object or a volume) is too long, which moves nothing. A metadata change of a key that does not exist stays `ObjectNotFoundError`. Reads, listings, deletes and the source of a copy or move are never refused, and an object an older build stored under a longer key can still be overwritten. 320 characters fit every system when the bucket's folder is at most 250 characters long. A longer folder can make macOS refuse a key, with the same error; Windows takes about 32,000 characters for a whole path, so it does not.

Listing and bulk deletion use **raw string prefixes**, S3-style: `list('photos')` matches `photos/a` *and* `photos_old/b` — end with `/` to scope to a pseudo-directory.

### Buckets

A bucket is a **named category of data with optional rules attached** — permanent vs cache vs scratch, backed-up vs excluded. Apps that don't need them use the default bucket implicitly.

```dart
final cellar = Cellar(
  name: 'my_app',
  roots: myRoots,   // your StorageRoots — see Quick start
  buckets: {
    'main': BucketConfig(),                                    // permanent, backed up
    'image_cache': BucketConfig(
      lifecycle: Lifecycle.cache(maxBytes: 100 * 1024 * 1024),    // 100 MB cap
      excludeFromBackup: true,                                            // skip iCloud / Time Machine
    ),
    'pending_uploads': BucketConfig(lifecycle: Lifecycle.scratch()), // clear on open
  },
  defaultBucket: 'main',
);
await cellar.open();

await cellar.write('messages/abc', bytes);                        // default bucket
await cellar.write('thumb/abc', smallBytes, bucket: 'image_cache');
await cellar.clearBucket('image_cache');                        // one atomic clear
```

`copy` and `move` with `toBucket:` stream across buckets with metadata; `copyPrefix` and `movePrefix` do the same for a whole key prefix, within one bucket or across two, and `moveBucket` migrates whole buckets (optionally filtered by key). `copy` and `move` take `ifAbsent: true` to throw `PreconditionFailedError` naming the destination rather than replace an object already there, including one that appears before the commit. A `move` inside one bucket renames the file on the filesystem, so it costs no copy of the object's bytes; across buckets, a move copies the object and then deletes the source, since two buckets are two backends.

### Tenant scoping with `keyPrefix`

One string stamps a namespace onto every key in the cellar — per-user data, test isolation, migration prefixes:

```dart
final cellar = Cellar(name: 'my_app', roots: myRoots, keyPrefix: 'user/$uid');

await cellar.write('photos/cat', bytes);   // stored at user/<uid>/photos/cat
final all = await cellar.list('');         // keys come back scope-relative: photos/cat
```

Results speak the same scope-relative keys you write with — a listed key round-trips into `read()` unchanged. The prefix exists only at rest.

<details>
<summary><b>🧩 buckets vs keyPrefix — which one do i want?</b></summary>

<br>

They're different axes. **Buckets** divide data by *kind* — what rules it lives under (does it expire? is it backed up? can I clear it wholesale?). **keyPrefix** divides data by *owner* — whose data it is.

One cellar has one `keyPrefix`; all its buckets share it. Need multiple namespaces alive at once — per-user data AND device-wide data? Open multiple cellars; each is its own closed universe, and there's no API that can accidentally cross tenants:

```dart
final accountCellar = Cellar(name: 'my_app', roots: myRoots, keyPrefix: 'user/$uid');
final deviceCellar = Cellar(name: 'my_app_device', roots: myRoots);
```

The one crossover: `clearBucket` ignores the prefix — clearing is a bucket-level operation, across all tenants. Per-tenant deletion is `deletePrefix('')`, which honors it. Cross-namespace transfers aren't built in — stream-read from one cellar, stream-write to the other.

</details>

---

## When your app is open in two tabs

On the web, a new build of your app may need to upgrade the store while an older build still has it open in another tab. The browser then makes the new tab wait until that tab closes or reloads, and cellar cannot end that wait. What holds the store is usually an older build; a tab that hangs looks the same.

1. Listen to `storeAccessChanges` before you call `open()`, and show your first screen before you await `open()`. In Flutter, a `StreamBuilder` on `storeAccessChanges` can show a notice while `storeAccess` is `heldByOlderBuild`, and delete it when it is `free`.
2. By default `open()` waits ten seconds, then throws `StoreHeldError`. Nothing was changed, and the same call succeeds once the hold ends. Pass `heldStoreWait: null` to wait without a limit instead.
3. When `storeAccess` is `supersededByNewerBuild`, this tab runs an older build, and every call throws `IncompatibleStoreError`. Reload the page.
4. A reload must fetch the new build. Serve `index.html` and `flutter_bootstrap.js` with a `Cache-Control` header that makes the browser check them on every load, as [Flutter's web FAQ](https://docs.flutter.dev/platform-integration/web/faq) shows.

<!-- readme-drift: lib/old_tab.dart -->
```dart
import 'dart:async';

import 'package:cellar/cellar.dart';

final cellar = Cellar(name: 'app');

void main() {
  // Show the first screen first; the store opens behind it.
  unawaited(openStore());
}

Future<void> openStore() async {
  while (true) {
    try {
      await cellar.open();
      return;
    } on StoreHeldError {
      await cellar.storeAccessChanges.firstWhere(
        (access) => access != StoreAccess.heldByOlderBuild,
      );
    }
  }
}
```

---

## Which call do I use

Every call, by the need it serves. A cost names what is spent; a claim that states a number names the test that measures it. The table is generated from `tool/needs.yaml`, which is the API's spec; edit the map, not the table.

<!-- needs:begin -->
| If you need to… | Call | Cost | Row |
|:---|:---|:---|:---|
| store bytes I hold | `write(key, bytes, {contentType, metadata, encrypt, ifAbsent, ifMatch})` | plain: memory: the object; encrypted: memory: the object and a unit | W1 |
| store what a stream produces | `writeStream(key, stream, {contentType, metadata, encrypt, ifAbsent, ifMatch})` | memory: a part and a unit, whatever the size | W2 |
| change an object's metadata, not its bytes | `replaceMetadata(key, {contentType, metadata, ifMatch}); patchMetadata(key, {set, remove, ifMatch})` | the metadata commit only; the body is not read | W4 |
| the whole object in memory | `read(key)` | memory: the object | R1 |
| one part in memory | `readRange(key, start:, length:)` | plain: memory: the range; encrypted: only the units the range overlaps are read and decrypted | R2 |
| the whole object, in order, with bounded memory | `readStream(key)` | memory: a part or a unit, not the whole object | R3 |
| a whole local file or URL for a consumer that only takes a whole file | `materialize(key, {decrypt, privateCopy}) -> MaterializedFile, MaterializedUri` | plain: the object is not copied; a hard link of the stored file; encrypted: the whole object is decrypted before its handle returns; its plaintext is a file while the handle lives | R5 |
| is there an object | `exists(key)` |  | L1 |
| one object's facts | `head(key) -> ObjectInfo` | the metadata only; no body is read | L2 |
| everything under a prefix, at once | `list(prefix) -> List<ObjectInfo>; listKeys(prefix) -> List<String>` | memory: the whole result; listKeys reads no metadata | L3 |
| go through a large bucket | `walk(prefix, {withInfo})` | a pass over the listing, bounded memory | L4 |
| one page, with nothing kept between calls | `listPage(prefix, {cursor, limit, withInfo}) -> ListPage` | each page re-reads the folders on the way to the cursor | L5 |
| is the object undamaged | `verify(key) -> VerifyOutcome` | reads the body | L6 |
| how much is stored | `storedBytes({bucket, prefix})` | a known total, or a walk | L7 |
| will the system delete my data | `persistence(); requestPersistence() -> StoragePersistence` |  | L8 |
| be told what this cellar changed | `changes -> Stream<CellarChange> (KeyChanged, PrefixChanged)` |  | L9 |
| compare, copy, hash or print a value | `copyWith, ==, hashCode, toString` |  | F1 |
| delete one object | `delete(key, {ifMatch})` |  | C1 |
| delete all under a prefix | `deletePrefix(prefix)` |  | C2 |
| clear a bucket | `clearBucket(bucket)` |  | C3 |
| copy | `copy(from, to, {bucket, toBucket, ifAbsent}); copyPrefix(fromPrefix, toPrefix, {bucket, toBucket})` |  | C4 |
| move or rename | `move(from, to, {bucket, toBucket, ifAbsent}); movePrefix(fromPrefix, toPrefix, {bucket, toBucket}); moveBucket(fromBucket:, toBucket:, filter:)` |  | C5 |
| change only if nobody else did | `ifAbsent and ifMatch on write, writeStream, metadata changes, delete, copy and move` | checked inside the commit, with no separate round trip | C6 |
| a place an engine opens and rewrites | `volumes.create(key, {bucket, form}), forms, list, size, delete, copy, move -> Volume` |  | V1 |
| keep a bucket within limits | `BucketConfig(lifecycle: Lifecycle(...)): maxBytes, maxAge, canEvict, onEvicted, ...` |  | K1 |
| apply the rules now | `runLifecycle({bucket})` |  | K2 |
| get down to a size now | `shrinkTo(bytes, {bucket})` |  | K3 |
| encrypt at rest with my own cipher | `CellarEncryption(encryptor:, keyResolver:); encrypt: on a write` |  | E1 |
| how hard a commit is flushed | `Durability.relaxed, Durability.strict` |  | D1 |
| make, open and close a store | `Cellar(name:, roots:, buckets:); Cellar.withBackends(backends); open(); dispose(); isOpen` |  | A1 |
| check a key or metadata before use | `validateKey, validatePrefix, validateMetadata` |  | A2 |
| tell that a store is held by an older tab, and stop waiting for it | `Cellar.storeAccess, Cellar.storeAccessChanges` |  | H1 |
| tell failures apart | `StorageError and its subtypes; CapabilityMissingError` |  | A3 |
<!-- needs:end -->

---

## Usage

Highlights below; every method and full signature lives in the [API reference](https://pub.dev/documentation/cellar/latest/).

### Store

Bytes with optional content type and custom metadata; metadata reads never touch bodies:

```dart
await cellar.write(
  'docs/report',
  bytes,
  contentType: 'application/pdf',
  metadata: {'source': 'export', 'v': '2'},
);

final info = await cellar.head('docs/report');   // size, type, metadata, lastModified
final all = await cellar.list('docs/');          // ObjectInfo per key, body-free
await cellar.copy('docs/report', 'docs/report_backup');

// Change metadata only: bytes and content type stay.
await cellar.patchMetadata('docs/report', set: {'v': '3'}, remove: ['source']);

await cellar.deletePrefix('docs/');              // bulk delete by prefix
```

`head` returns `null` for an absent key; `ObjectInfo.lastModified` is non-null on every backend, and `ObjectInfo.encrypted` says whether the object is stored encrypted.

`list` returns every object under a prefix at once, which suits a small bucket. To walk a large one, ask for a page at a time; a null cursor ends the walk. A page reads no metadata unless you pass `withInfo: true`, and then each entry's `info` is what `head` answers for it:

```dart
String? cursor;
do {
  final page = await cellar.listPage('docs/', cursor: cursor, limit: 100, withInfo: true);
  for (final entry in page.entries) {
    print('${entry.key}: ${entry.info?.size ?? entry.storedBytes} bytes');
  }
  cursor = page.cursor;
} while (cursor != null);
```

A page and a walk promise no order; `Cellar.list` and `Cellar.listKeys` sort by key, by UTF-16 code unit. A page may hold fewer entries than `limit`, and reads no object's metadata: an entry's size is what the object occupies in the store (for an encrypted object, as stored), and `head` gives the plain size. An object that exists for the whole walk is returned exactly once; one written or deleted during it may be seen or missed, and an entry for one that is replaced may carry either version's facts, or none of its metadata.

`ObjectInfo.metadata` holds exactly what you wrote. `encrypted` and `originalSize` are cellar's own, and so is every name that begins `cellar.`: a write with one of them throws an `ArgumentError`, the same on every platform. `validateMetadata` runs the same check, so you can test a map before you write it. The names `generation`, `chunkCount` and `totalSize` are the caller's again.

<details>
<summary><b>🧰 the full facade — every method</b></summary>

<br>

Every call, by the need it serves: see [Which call do I use](#which-call-do-i-use) above.

</details>


### Stream

For audio, video, model weights, downloads — anything that shouldn't live in memory:

```dart
// Write from a stream — only one chunk in memory at a time.
await cellar.writeStream(
  'models/llama-7b.gguf',
  downloadStream,
  onProgress: (written, total) => updateBar(written),
);

// Read as a stream — playback, processing, forwarding.
await for (final chunk in cellar.readStream('models/llama-7b.gguf')) { /* … */ }

// Read just a byte range — seeking in media, header parsing.
final slice = await cellar.readRange('audio/song.mp3', start: 44100, length: 8192);
```

Memory stays constant regardless of object size, and `readRange` touches only the overlapping parts — encrypted objects included.

<details>
<summary><b>🧩 wait — what does "atomic" actually mean here?</b></summary>

<br>

A filesystem write goes to a temp file and is renamed into place; an IndexedDB write tags its parts with a generation and writes the record that names them last. Either way: a crash mid-write leaves the **previous** object fully intact, and a reader never sees a torn file. A `writeStream` whose source stream fails leaves the previous object untouched too — pinned by the conformance suite on every backend.

A power cut is covered too, to the bucket's `Durability` level: with `relaxed` (the default) the last writes before the cut may be gone, each one whole; with `strict` a write that has returned is still there afterwards, at a higher cost per write on Apple platforms. The default backends hold this; a backend of your own says what its level means.

Concurrent writes to the *same key* are safe too: the last one to commit wins whole, with its own bytes, content type and metadata. On native, that holds across a second isolate or a second process of your app that uses the same folder, through lock files held for the length of a commit. In the browser, more than one tab (and a worker) on one store is supported in a secure context: the tabs coordinate through Web Locks, so a streamed write in one tab, a read in another and an overwrite in a third never lose bytes. What stays yours: a network filesystem with no file locks (cellar works there as one instance does; a `FileSystemBackend` you build yourself tells its `onNotice` once), and a page served over plain http, which has no Web Locks (an `IndexedDbBackend` you build yourself tells its `onNotice` once, and two tabs on that store are not coordinated).

</details>

### Watch

`cellar.changes` carries every write this cellar makes, as it lands. A reader that holds a key open re-reads on the event instead of waiting to be told:

```dart
Stream<Uint8List> avatarOf(String userId) async* {
  final key = 'avatars/$userId';
  yield await cellar.read(key);
  await for (final change in cellar.changes) {
    if (change.touches(key, bucket: cellar.defaultBucket)) yield await cellar.read(key);
  }
}
```

Two shapes arrive. `KeyChanged` is one key: a write, a metadata update, a delete, the target of a copy, one object a lifecycle pass evicted — eviction names its victims, so nothing re-reads for a pass that deleted nothing. `PrefixChanged` is everything under a prefix: `deletePrefix`, `clearBucket`, `moveBucket`, `copyPrefix`, `movePrefix`; its prefix is empty when the whole bucket moved. Both answer `touches(key, bucket:)`, and both speak the key you passed, before `keyPrefix` was applied.

The event is added after the backend call returned, so the bytes are already there when it arrives. Volumes are the one gap: they are no objects, and cellar never writes what an engine keeps in one, so it announces nothing for them — the engine that holds one open is the only thing that knows.

### Change only if unchanged

Every object has an `etag`, an opaque string that changes with every write, metadata change and content-type change. A write, a delete and a metadata change can say "only if nobody changed it since I looked":

```dart
// Read, change, write back — and start over when someone else got there first.
while (true) {
  final info = await cellar.head('counter');
  final value = info == null ? 0 : int.parse(utf8.decode(await cellar.read('counter')));
  try {
    await cellar.write(
      'counter',
      Uint8List.fromList(utf8.encode('${value + 1}')),
      ifMatch: info?.etag, // null: nothing to match, so the object must not exist yet
      ifAbsent: info == null, // "create once"
    );
    break;
  } on PreconditionFailedError {
    // Another writer changed it between the head and the write. Nothing was changed.
  }
}
```

`ifAbsent: true` writes only to a key that holds no object, which makes a write "create once". `delete` and `replaceMetadata` take `ifMatch` too, and `patchMetadata` retries by itself, so two patches of one object at once both land. A condition that does not hold throws `PreconditionFailedError` with the `expected` and `actual` etags and leaves the object as it was.

The check is part of the commit, so it is exact against every isolate and process that uses the folder, and against every tab of the browser that uses the database. It is there on the native filesystem, on IndexedDB, on a part store, and on an encryption layer over any of them. On a backend of your own that offers none, `etag` is null and a conditional call throws `CapabilityMissingError` before it changes anything; read `backend.capabilities.conditions` to know.

**Changing several objects as one step.** Write the new objects under new keys, then switch one small object that names them, with an `ifMatch` write. Readers read the small object first and follow it, so they see the old set or the new one, never a mix:

```dart
final pointer = await cellar.head('album/current');
final next = 'album/v${DateTime.now().microsecondsSinceEpoch}';
await cellar.write('$next/cover', coverBytes);
await cellar.write('$next/tracks', tracksBytes);
await cellar.write(
  'album/current',
  Uint8List.fromList(utf8.encode(next)),
  ifMatch: pointer?.etag,
  ifAbsent: pointer == null,
);
// Objects of the old set that nobody follows any more are deleted afterwards.
```

### Notice damage

A disk can hand back other bytes than it was given: a bad sector, a write the filesystem tore. A bucket that keeps a checksum lets cellar tell:

```dart
final cellar = Cellar(
  name: 'my_app',
  roots: myRoots,
  buckets: {
    'default': const BucketConfig(checksum: true, verifyReads: true),
  },
);

// Reads the stored bytes once and compares them with the checksum.
final outcome = await cellar.verify('docs/a.pdf');
// VerifyOutcome.verified, or VerifyOutcome.noChecksum for an object that has
// none. A mismatch throws CorruptedObjectError.
```

`checksum` stores the CRC-32 of every object's stored bytes. On the filesystem every object already has a metadata file, which holds the CRC, so the checksum adds no file; on IndexedDB it is one more entry in the object's record. Every byte written is also walked once. `verifyReads` checks every whole `read` and `readStream` against the checksum: a read throws `CorruptedObjectError`, and a stream ends with it after it has delivered its bytes. `readRange` and `materialize` are not checked, because nothing passes through cellar when a caller reads a handle. A bucket that turns `checksum` on later has older objects with no checksum until they are written again, and one that turns it off keeps what is stored.

A bucket with `checksum` takes no outside writers. The promise, for every object whose stored entry holds a CRC-32: a whole read with `verifyReads`, and `verify`, return the bytes the store committed for that object, or throw `CorruptedObjectError`, whatever any time says. A file that another program rewrote fails that check, on the filesystem as on every other store, and `verify` reports it as corrupted, never as `noChecksum`. To change such an object, write it through the store.

A CRC-32 finds damage. It does not say who wrote the bytes, and it does not say whether two objects are equal, so it is no defence against a person who changes them. Cellar offers no content digest on purpose: a digest of the plaintext kept beside an encrypted object would say what the object is. In an encrypted bucket the checksum is of the ciphertext, which the encryption layer's own MACs check on every read as well.

### Lifecycle

Self-cleaning buckets. Rules run identically on every backend; a background timer per cellar evaluates them, and `runLifecycle()` runs a pass on demand:

```dart
'image_cache': BucketConfig(
  lifecycle: Lifecycle.cache(maxBytes: 100 * 1024 * 1024),  // oldest evicted first
),
'downloads': BucketConfig(
  lifecycle: Lifecycle(maxAge: Duration(days: 30), runInterval: Duration(hours: 6)),
),
'scratch': BucketConfig(lifecycle: Lifecycle.scratch()), // cleared on every open()
```

A pass walks the bucket a page at a time, so its memory does not grow with the bucket, and `maxBytes` counts the bytes the bucket stores. Eviction failures surface through the cellar's `onEvictionError` callback and never wedge the pass.

A `maxBytes` limit is met when a pass runs, so a bucket can grow past it between passes. Add `enforceOnWrite: true` to keep it within the limit as you write: a write that takes the bucket over starts a pass at once (it does not wait for it), and a write under the limit costs no listing. A pass evicts down to `evictTo`, nine tenths of `maxBytes` by default, so one walk makes room for many writes. `cellar.storedBytes()` answers how many bytes a bucket holds.

```dart
'image_cache': BucketConfig(
  lifecycle: Lifecycle.cache(maxBytes: 100 * 1024 * 1024, enforceOnWrite: true),
),
```

By default a pass evicts the oldest written object first, read or not: an image shown every day goes before one fetched once yesterday. Pick `EvictionOrder.unreadFirst` for a cache of things the application shows again and again. A `read`, `readStream`, `readRange` or `materialize` marks the key in memory (it writes nothing and costs one bit), and a marked object is kept while the bucket evicts the oldest unread ones. A mark lasts two turnovers of the bucket, one turnover being as many bytes evicted for size as the bucket's own target (`evictTo`, else `maxBytes` less the `enforceOnWrite` gap), so an object read at least once in two turnovers stays. The order is approximate in one direction: an unread object can share a bit with a read one and stay too, until the bit ages out. It is not a least-recently-used order, and `maxAge` still evicts a marked object. The marks and the bucket's size are saved in a small hidden record at `dispose` and a few minutes after a change, and loaded at the next `open`, so a restart keeps them and `enforceOnWrite` needs no counting walk; a process that dies without closing leaves the last saved record.

```dart
'image_cache': BucketConfig(
  lifecycle: Lifecycle.cache(
    maxBytes: 100 * 1024 * 1024,
    order: EvictionOrder.unreadFirst,
  ),
),
```

To steer eviction, give the lifecycle a `canEvict` (return false to keep an object) or an `onEvicted` (called with the object and an `EvictionReason` after each delete), and call `cellar.shrinkTo(bytes)` to bring a bucket under a size on demand:

```dart
'image_cache': BucketConfig(
  lifecycle: Lifecycle.cache(
    maxBytes: 100 * 1024 * 1024,
    canEvict: (entry) => !entry.key.startsWith('pinned/'),
    onEvicted: (bucket, entry, reason) => print('evicted ${entry.key}: $reason'),
  ),
),
```

<details>
<summary><b>🧩 the purgeable flag — which folder holds the bucket</b></summary>

<br>

`Lifecycle.cache` defaults to `purgeable: true`: the bucket's folder is under `roots.purgeable`; with `false` it is under `roots.persistent`, on every native platform. What the system does with its cache folder is the platform's: iOS and Android may delete it under storage pressure. With `Cellar.withBackends` and on the web there is no roots pair to choose from, so the flag is not read.

Your `maxBytes` / `maxAge` rules run everywhere regardless; the system's deletion is not part of them.

A `maxAge` rule is a deletion rule on the device's clock. Cellar keeps these promises about it:

- **P1, it happens.** An object past its `maxAge` is deleted by the second time cellar looks at the clock after it became old: the first pass of the next run (the pass shortly after `open`), or the timer pass one `runInterval` after the last look while one run keeps going. This holds on a phone, in a tab and in a short session alike.
- **P2, one reading is never believed.** A pass ages against a time an earlier look saved, never against a reading it sees for the first time. A first run with no saved time deletes nothing by age.
- **P3, a clock set back deletes nothing extra.** The clock is believed at once, and objects age less, never more.
- **P4, a clock put right undoes its claim.** A saved time ahead of the clock is replaced by the clock at once.
- **P5, late is allowed, early is not.** With a `trustedNow`, an object is never deleted before its `maxAge` has passed since cellar could first vouch for it: the trusted time of its write, or of the first pass that saw it. Without one, an object is never deleted earlier than the device's own dates say; a date written while the device's clock was wrong is believed, since no device can tell it from a right one.

**An object dated ahead of the clock** is deleted at most one `maxAge` after the first pass that sees it.

Not promised: that an object is deleted the moment it is old, and, without a `trustedNow`, protection from a clock that is wrong at a write or at a look. A clock that is wrong at two looks is believed, since no device can tell a wrong clock from days that passed. An application that must not lose data to a wrong clock gives cellar a `trustedNow`, or sets no `maxAge` on that bucket: `maxAge` is for what may be lost.

**A clock you trust.** By default `maxAge` runs on the device's clock, under the promises above. A device's clock can be wrong, and no device can tell a wrong clock from days that passed. An application that has a better source of time gives it to cellar:

```dart
Cellar(…, trustedNow: () async => myServerTime());
```

The function answers the current time from a source you trust, or null when you have none right now. With it, cellar deletes by age only on that time. The device's clock is not used for a deletion, whatever it says and however long it says it. When your source cannot answer, nothing new is deleted by age until it can; a size limit still holds. A call to your function that has not answered within 3 seconds is no answer for that pass: the pass goes on without it, and a later answer does not change that pass.

It leaves everything else as it is: not the dates of your objects, not timers, not waits. Cellar never contacts a time service itself. Good sources: the time your own server sends with each answer, and on Android the system's network time or Google's TrustedTime.

It protects against a clock that is wrong at a write and at a look: an object written while the device's clock was wrong ages from the trusted time, and one written before the source first answered ages from the first trusted pass that saw it, kept one more `maxAge`. The `lastModified` of your objects stays the store's own date, for display only. An object the source cannot stamp ages from the device's dates, as it does without one.

</details>

### What the system may delete

A bucket's bytes are safe from your own code's mistakes, not always from the system that holds them:

| Where the bytes live | Who may delete them without asking |
|---|---|
| iOS and Android cache folder (`Lifecycle(purgeable: true)`) | The system, when the device is short of space |
| Any other native folder | Nobody but the user and your app |
| A browser, without the grant | The browser, under storage pressure; Safari after seven days of use without a visit. It deletes the whole origin at once: every bucket and every volume |
| A browser, with the grant | Only the user |

Ask, and request the grant at the moment the user saves something they would not want to lose, from a user's action (a browser grants more readily there, and Firefox shows a prompt):

```dart
// persistent, bestEffort or unknown (a backend of your own, or a browser
// without the Storage API).
final state = await cellar.persistence(bucket: 'main');

if (state == StoragePersistence.bestEffort) {
  // A refusal is not an error: it answers bestEffort.
  await cellar.requestPersistence();
}
```

Cellar never requests on its own. `onNotice` hears once at `open()` when a bucket that is meant to last has no persistence grant on the web, so the browser may evict it.

### Encrypt

Cellar ships **zero cryptography**. Implement two small interfaces over the library of your choice (libsodium, Web Crypto, a vetted Dart cipher) and every write is encrypted transparently — streaming chunks, per-chunk MACs:

```dart
final cellar = Cellar(
  name: 'my_app',
  roots: myRoots,
  encryption: CellarEncryption(
    encryptor: myEncryptor,        // your ObjectEncryptor
    keyResolver: myKeyResolver,    // your EncryptionKeyResolver
    encryptByDefault: true,
  ),
);
await cellar.open();

await cellar.write('diary/today', entryBytes);   // stored as ciphertext
final entry = await cellar.read('diary/today');  // decrypted automatically

// Per-write override — plaintext for things that don't need it:
await cellar.write('cache/thumb', data, encrypt: false);
```

<details>
<summary><b>🧩 what the encrypted format buys you</b></summary>

<br>

Encrypted objects are **self-describing** — a magic header carries the nonce, chunk size, and original size, so identifying and decrypting a file never consults external state. Chunks carry individual MACs, which is what makes three things possible: true streaming decrypt (no read-everything-then-verify), `readRange` that decrypts only the overlapping chunks, and tamper detection that names the exact chunk (`ChunkVerificationError.chunkIndex`).

`cellar.materialize` is the one call that puts plaintext on disk, for as long as its handle lives; see [Materialize](#materialize) for where.

A missing key at read time is `EncryptionKeyMissingError` — never silently-returned ciphertext. And `copy` re-encrypts when source and destination resolve to different keys, so a cross-tenant copy can't produce bytes the destination can't read.

The [example app](https://github.com/whuppi/cellar_flutter/tree/dev/example) contains a complete working `ObjectEncryptor` — implementing the seam takes exactly what you see there.

</details>

### Materialize

Some consumers need a real path or URL, not Dart bytes: native libraries via FFI, plugins that take a `File`, browser elements taking a `src`.

```dart
final handle = await cellar.materialize('models/llama-7b.gguf');

switch (handle) {
  case MaterializedFile(:final path):     // native: a real filesystem path
    nativeLib.loadModel(path);
  case MaterializedUri(:final uri):       // web: a Blob URL
    audioElement.src = '$uri';
}

await handle.dispose();                 // frees temps / revokes the URL
```

Decryption is transparent (pass `decrypt: false` for raw ciphertext); `privateCopy: true` gets you a private copy you may modify or delete. On a filesystem the handle is a hard link of the stored file, so nothing is copied. A write, a delete or an eviction of the key does not change what the handle reads, and `dispose()` deletes the link. Do not use the path after `dispose()`. On the web the handle is a Blob URL of the stored bytes, so a large object is not copied there either and it reads back at any size; `dispose()` revokes the URL. On Linux and Android, where links are refused, the handle is the path of a file descriptor that cellar keeps open (`/proc/<pid>/fd/<n>`), and it is a snapshot too; `dispose()` closes it. Where the filesystem makes no links on any other system, the handle is the stored file itself and `isSnapshot` is false.

An encrypted object is different, since native code needs its plaintext: `materialize` writes the decrypted file to disk and keeps it for as long as its handle lives. It goes into `.cellar-plaintext/<bucket>/` under the cache folder of your `roots` (under the `plaintextMaterializer` folder you gave the `EncryptedBackend` of a `Cellar.withBackends` stack), outside the bucket's own folder and out of the system's backup where the system allows it. `dispose()` deletes it, and an `open()` deletes what a crashed process left once that process is gone. Two cellars on one folder each decrypt their own copy. The next `materialize` of the object decrypts it again. On the web the decrypted copy is a file in the browser's origin private file system, with the same rules; a page that cannot make such a file gets a Blob in memory, which may fail to read above a few hundred megabytes.

<details>
<summary><b>🧩 live handles vs deletion</b></summary>

<br>

Deleting or overwriting a key never invalidates a read that is open. POSIX systems give this for free (the file persists until the last descriptor closes). Windows allows it only when every open handle shares delete access, so cellar opens its own streamed reads that way, replaces a file with a rename that keeps open handles valid, and deletes by renaming the file to a tombstone, which is swept on the next `open()`. Tombstones are invisible to `list`/`head` and can't collide with real keys. A handle of `materialize` is a private hard link, so a program that holds it open, with or without delete sharing, stops neither a write nor a delete of the key, and keeps reading the bytes it opened. Such a program only keeps `dispose()` from deleting the link; the sweep deletes it later. A handle that is never disposed keeps its bytes on disk until its process has ended and the store is opened again.

</details>

### Volumes

An object lands whole and is never edited where it sits. A database is not that: an engine opens it where it is and rewrites it as it goes. A **volume** is a space inside a bucket for such an engine. Cellar gives it a place and a lifetime, and never reads or writes what the engine keeps in it:

The switch below is the one place an app names a platform. Each arm is quoted from code the test suite compiles (`test/readme_drift/`):

<!-- readme-drift: lib/volume_switch.dart -->
```dart
import 'package:cellar/cellar.dart';

import 'indexed_db_form.dart';
import 'native_form.dart';
import 'opfs_form.dart';

/// The one switch an app holds: it opens the engine in the form the volume
/// has. An app that never asks for the folder form writes that arm as a
/// `throw`.
Future<Object> openProfile(Cellar cellar) async {
  final volume = await cellar.volumes.create('profiles/ada');
  return switch (volume) {
    VolumeDirectory native => openNativeDatabase(native),
    VolumeIndexedDb indexedDb => await openIndexedDbDatabase(indexedDb),
    VolumeOpfsDirectory folder => await OpfsDatabase.open(folder),
  };
}
```

`create` makes the volume when there is none, and answers a value: nothing to dispose. Its `form` chooses the form of a new volume, or null for the store's default: `VolumeForm.indexedDb` for a database, `VolumeForm.directory` for a folder. A key that has a volume answers that volume whatever `form` says, so an app that needs one form checks the type of the answer. A form the store cannot host throws `CapabilityMissingError`.

**Choosing a form.** `cellar.volumes.forms()` answers the forms this store can host: the database form where the store is a database, and the folder form where the origin private file system answers or the store keeps files. It says what cellar can host, never what an engine can open, and it answers the same question for the bucket you name. Ask for the folder when your engine runs in a worker and opens files there, as SQLite's own build and the `sqlite3` package do. Ask for the database when the engine keeps its pages in IndexedDB or must run in a page. With drift, use the database form unless you write your own worker. `list`, `size`, `delete`, `copy` and `move` complete the set, and a volume key follows the rules of a write. A volume and an object may have the same key: they are two spaces. No object operation reaches a volume, so no listing, count, lifecycle pass or `storedBytes` total ever sees one.

That one switch is the only place your app names a platform. A profile is an ordinary prefix, and `moveBucket`, `copyPrefix` and `movePrefix` carry the volumes under it after the objects, identical on every platform. `deletePrefix`, the empty prefix included, deletes objects only and leaves volumes and cellar's reserved space alone; `clearBucket` and `clearOnOpen` clear the whole store through the backend's `capabilities.clearer`, volumes and reserved space included. A file a person keeps in the `.cellar` folder of a bucket is deleted by that clear too, since cellar cannot tell it from a file a later version wrote there: keep your own files outside `.cellar`. A volume that refuses does not stop the rest: everything else is done, and one `VolumeInUseError` names those that stayed.

**What a delete promises.** A delete or move of a volume that an engine holds open either succeeds and cuts that engine off, or throws `VolumeInUseError` having changed nothing. It never damages a volume and never waits on the engine. Each time a volume is made it gets a new incarnation (a new folder name, a new database name), so an engine still open on a deleted volume can never touch the volume that a later `create` makes. The promise is exact on safety, and it makes no promise about loudness: an engine with every file already open may go on writing into a deleted volume until it closes them. Close the engine before a delete.

**What a bucket's settings mean for a volume.** Its backup flag and the `keyPrefix` apply. Its location must be outside the cache root: `create` throws an `ArgumentError` naming a bucket under it (`Lifecycle.cache`, `Lifecycle.scratch`), because the system may delete the files of that folder one at a time, and a database cut that way is corrupt. Its size limit, eviction, durability, encryption, checksums and etags do not: the engine encrypts its own file.

**A consistent copy.** Cellar cannot make a copy of a live engine consistent. Close the engine first, or use the engine's own tool: SQLite's backup or `VACUUM INTO`, LMDB's copy, RocksDB's checkpoint. On native a copy checks the size and modification time of every file before and after, and a file that changed fails the copy with `VolumeInUseError`; that is a net, not a promise. On web no such net exists.

**Native, with drift.** The folder is a file the engine names:

<!-- readme-drift: lib/native_form.dart -->
```dart
// vm-only: the native folder is a dart:io file, and this code runs on native.
import 'dart:io';

import 'package:cellar/cellar.dart';
import 'package:drift/native.dart';

/// The drift database of a native volume: the engine names its file in the
/// folder.
NativeDatabase openNativeDatabase(VolumeDirectory volume) =>
    NativeDatabase(File('${volume.path}/app.db'));
```

**Web database form, with drift.** drift manages its own workers, and the database is the one cellar registered. Pass drift the volume's name through `probe` and `open`. Never pass it to `WasmDatabase.open`: that call picks its own place and puts the database at `drift_db/<name>` on a browser that has the folder API, a place cellar does not know and never deletes. When only `unsafeIndexedDb` is available, drift's own warning applies: it is not safe for multiple tabs of your app to access the same database.

<!-- readme-drift: lib/indexed_db_form.dart -->
```dart
import 'package:cellar/cellar.dart';
import 'package:drift/drift.dart';
import 'package:drift/wasm.dart';

/// The drift database of an IndexedDB volume. drift's managed workers open the
/// database this volume registered, by the name the volume gives: the call
/// takes that name, never `WasmDatabase.open`, which picks its own place.
Future<DatabaseConnection> openIndexedDbDatabase(VolumeIndexedDb volume) async {
  final probed = await WasmDatabase.probe(
    sqlite3Uri: Uri.parse('sqlite3.wasm'),
    driftWorkerUri: Uri.parse('drift_worker.dart.js'),
    databaseName: volume.databaseName,
  );
  // Enum values are ordered by preference: sharedIndexedDb before
  // unsafeIndexedDb.
  final storages = [
    for (final storage in probed.availableStorages)
      if (storage.storageApi == WebStorageApi.indexedDb) storage,
  ]..sort((a, b) => a.index.compareTo(b.index));
  if (storages.isEmpty) {
    throw StateError('This browser cannot keep the database.');
  }
  return probed.open(storages.first, volume.databaseName);
}
```

**Web folder form, with the app's own worker.** The folder is opened in a worker that the app compiles with dart2js, and the page talks to that worker by messages. drift has no supported way to run its database in a worker over a folder you choose: its stable setup, `WasmDatabase.open`, chooses its own place (`drift_db/<name>` on the origin private file system), and its worker entrypoint, `WasmDatabase.workerMainForOpen`, runs that same managed storage. So this form uses package:sqlite3 directly, with one query at a time. Only one tab can hold the folder: a synchronous handle takes an exclusive lock on the file, so a second tab's `loadFromStorage` fails. An app with several tabs uses the database form.

<!-- readme-drift: lib/opfs_form.dart -->
```dart
import 'dart:async';
import 'dart:js_interop';

import 'package:cellar/cellar.dart';
import 'package:web/web.dart' as web;

/// A database in a folder volume, run by the app's own worker over the folder.
/// drift's stable setup, `WasmDatabase.open`, chooses its own place for the
/// database, so this form runs package:sqlite3 directly. One query at a time.
final class OpfsDatabase {
  OpfsDatabase._(this._port);

  final web.MessagePort _port;
  Completer<String>? _pending;

  /// Opens the database of [volume] in the worker. The worker's first answer
  /// is `opened`, or the error that stopped it.
  static Future<OpfsDatabase> open(VolumeOpfsDirectory volume) async {
    final worker = web.Worker('volume_worker.dart.js'.toJS);
    final channel = web.MessageChannel();
    final database = OpfsDatabase._(channel.port1);
    channel.port1.onmessage = (web.MessageEvent event) {
      database._answer(event);
    }.toJS;
    final opened = database._expectAnswer();
    worker.postMessage(volume.path.toJS, [channel.port2].toJS);
    final answer = await opened;
    if (answer != 'opened') {
      throw StateError('the worker could not open ${volume.key}: $answer');
    }
    return database;
  }

  /// Runs [sql] in the worker and answers its rows as JSON: a list of rows,
  /// each a list of text and numbers.
  Future<String> query(String sql) {
    final answer = _expectAnswer();
    _port.postMessage(sql.toJS);
    return answer;
  }

  Future<String> _expectAnswer() {
    final answer = Completer<String>();
    _pending = answer;
    return answer.future;
  }

  void _answer(web.MessageEvent event) {
    final pending = _pending;
    _pending = null;
    pending?.complete((event.data! as JSString).toDart);
  }
}
```

The worker is the other file of the form:

<!-- readme-drift: lib/opfs_worker.dart -->
```dart
// The app's own worker, compiled with dart2js to `volume_worker.dart.js`. It
// opens the folder volume the page sends by path, in this dedicated worker,
// where a synchronous file handle is allowed.
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:sqlite3/wasm.dart';
import 'package:web/web.dart' as web;

void main() {
  final scope = globalContext as web.DedicatedWorkerGlobalScope;
  scope.onmessage = (web.MessageEvent event) {
    final path = (event.data! as JSString).toDart;
    final port = event.ports.toDart.first;
    unawaited(_serve(path, port));
  }.toJS;
}

Future<void> _serve(String path, web.MessagePort port) async {
  try {
    final sqlite3 = await WasmSqlite3.loadFromUrl(Uri.parse('sqlite3.wasm'));
    // The folder holds two files only: the database and its journal.
    final files = await SimpleOpfsFileSystem.loadFromStorage(path);
    sqlite3.registerVirtualFileSystem(files, makeDefault: true);
    final database = sqlite3.open('/database');
    port.onmessage = (web.MessageEvent event) {
      final sql = (event.data! as JSString).toDart;
      try {
        final rows = database.select(sql).rows;
        port.postMessage(jsonEncode(rows).toJS);
      } on Object catch (error) {
        port.postMessage('error: $error'.toJS);
      }
    }.toJS;
    port.postMessage('opened'.toJS);
  } on Object catch (error) {
    port.postMessage('error: $error'.toJS);
  }
}
```

**Moving an old drift database into a volume.** A database an app wrote with `WasmDatabase.open` lives at `drift_db/<name>` or in IndexedDB. drift's `probed.exportDatabase` and `probed.deleteDatabase` take an `ExistingDatabase`, the record `(WebStorageApi, String)`, to carry it over. That copy is the app's step.

<details>
<summary><b>🧩 what a key means on each substrate</b></summary>

<br>

On a filesystem a volume is a folder under the bucket's `.cellar` folder, where no key can lie: `.cellar/volumes/<key>/.v<16 hex digits>/`. The engine names its own files in it. The `.v…` folder is the incarnation. A delete renames it to `.cellar/trash` in one step and then deletes it, so a crash leaves the old volume or none. On POSIX the open files of an engine keep working after the rename, and the engine is cut off from the volume. On Windows the rename fails while a file is open, and the call throws `VolumeInUseError` with the volume untouched and still usable. `size` is the bytes of the files in the folder.

On web a volume is one of two things. The database form is a whole IndexedDB database that an engine with an IndexedDB-backed virtual filesystem opens, named `<bucket database>__volume__<16 hex digits>`. The folder form is a folder of the origin private file system, `cellar-volumes/d-<bucket database>/v<16 hex digits>`, that a worker of the app's opens with package:sqlite3. A registry store beside the object records each key, its name and its form. A copy keeps the form of its source. A copy of a folder volume writes its files with `FileSystemWritableFileStream` (`createWritable`), which is Baseline 2025 (available in current browsers since September 2025); a page without it gets `CapabilityMissingError` from the copy, and its `create`, `size`, `delete` and move within one bucket still work. `delete` deletes the record and puts a tombstone for the database in one transaction, then asks the browser to delete the database. It returns after that transaction and never waits: the browser deletes the database when the last connection to it closes, and a tombstone that is left (a tab closed first) is retried by a sweep that `Cellar` starts without waiting each time it opens a bucket. The sweep leaves a copy alone while the copy holds its Web Lock, so opening a second tab never breaks a copy in flight. A page without Web Locks has nothing to ask, so there the sweep leaves a copy alone only until its tombstone is a day old; a copy that runs past that can be swept, and then fails with a `WriteError` instead of committing. `size` reads every record of the database, and is paid only there. The database does not exist until the engine first opens it, so its size is zero before.

</details>

### Your own folder — `FileSystemBackend`

For a directory cellar doesn't resolve itself — Downloads, external storage, anything you obtained from the platform — build a `FileSystemBackend` per bucket and hand the map to `Cellar.withBackends`:

```dart
final backends = {
  'exports': FileSystemBackend('/var/lib/my_service/data/exports'),
};
final cellar = Cellar.withBackends(
  backends,
  defaultBucket: 'exports',
);
await cellar.open();
```

For an encrypted bucket, wrap its backend in an `EncryptedBackend` with a `plaintextMaterializer` of its own, where `materialize` writes the decrypted copies:

```dart
final backends = {
  'exports': EncryptedBackend(
    inner: FileSystemBackend('/var/lib/my_service/data/exports'),
    encryptor: myEncryptor,
    keyResolver: myKeyResolver,
    plaintextMaterializer: FileSystemBackend(
      '/var/lib/my_service/data/.cellar-plaintext/exports',
    ),
  ),
};
final cellar = Cellar.withBackends(backends, defaultBucket: 'exports');
await cellar.open();
```

`Cellar.withBackends` takes `onNotice` as the standard constructor does, and leaves the backends to you: dispose them when you are done.

### Bring your own backend

Write a backend of your own against the public libraries only: `package:cellar/cellar.dart`, `package:cellar/backend.dart` and `package:cellar/testing.dart`. Implement `StorageBackend` (or extend `ForwardingBackend` to wrap one), then run the whole conformance kit on it with `package:test`, one test per check: `StorageBackendConformance`, `IdentityConformance`, `ConditionsConformance` and `SameKeyConformance`, each with `checks`, and a check that does not apply to your backend is skipped, as the kit reports it. The working example is `test/byob_example/`: a small map-backed backend (`lib/map_backend.dart`) and its kit run (`test/byob_example/test/kit_check.dart`), its own package depending on cellar by path. `make test-byob` runs it.

`package:cellar/backend.dart` exposes the raw pieces for hand-rolled stacks — every backend and decorator implements the same `StorageBackend` interface:

```dart
import 'package:cellar/cellar.dart';
import 'package:cellar/backend.dart';

final backend = EncryptedBackend(
  inner: FileSystemBackend('/var/data/main'),
  encryptor: myEncryptor,
  keyResolver: myKeyResolver,
);

final cellar = Cellar.withBackends(
  {'main': backend},
  defaultBucket: 'main',
  keyPrefix: 'user/alice',
);
await cellar.open();
```

A brand-new substrate (GCS, DynamoDB, an in-memory test double) is one class implementing `StorageBackend` — the whole facade (buckets, scoping, lifecycle, encryption) runs on top of it unchanged. The [example app](https://github.com/whuppi/cellar_flutter/tree/dev/example)'s Custom tab ships a complete in-memory backend; `package:cellar/testing.dart` has the checks a new backend must pass:

```dart
import 'package:cellar/testing.dart';

Future<void> main() async {
  final report = await StorageBackendConformance(create: MyBackend.new).run();
  if (!report.passed) throw StateError(report.toString());
}
```

The report lists every check as `PASS`, `FAIL` or `N/A`. `StorageBackendConformance(create: MyBackend.new).checks` gives the checks as a list, to run as one test each in the framework you use. Neither way needs a test framework in `dependencies`.

A third suite, `SameKeyConformance`, checks what the backend does when several operations reach one key at the same time: a read that has started ends on one whole object, and the write that commits last leaves one whole object. It needs one answer no capability gives, whether a streamed write holds its key until it ends:

```dart
final report = await SameKeyConformance(
  create: () => (stack: MyBackend(), checkResidue: null, dispose: null),
  serialisesStreams: false,
).run();
```

What a backend can do beyond that contract is a value, `capabilities`: volumes, a native move, stored-bytes reports, conditions, a verifier and handles (`materializer`, an `ObjectMaterializer`, for the `materialize` call). A method of `StorageBackend` works on every backend; what a backend may lack is a field of that value, present or absent, and a call that needs a missing one throws `CapabilityMissingError`, naming the capability. A backend that offers nothing extra answers `BackendCapabilities.none()`:

```dart
@override
BackendCapabilities get capabilities => const BackendCapabilities.none();
```

A volume works through your stack only when every layer offers the host beneath it. `EncryptedBackend` does; a decorator of your own, built on `ForwardingBackend`, offers nothing until you pass the capability on:

```dart
class AuditedBackend extends ForwardingBackend {
  AuditedBackend(super.inner);

  @override
  BackendCapabilities get capabilities => BackendCapabilities(
    volumes: inner.capabilities.volumes,
    mover: inner.capabilities.mover,
    storedBytes: inner.capabilities.storedBytes,
    conditions: inner.capabilities.conditions,
    otherWriters: inner.capabilities.otherWriters,
    verifier: inner.capabilities.verifier,
    materializer: inner.capabilities.materializer,
    persistence: inner.capabilities.persistence,
    leftovers: inner.capabilities.leftovers,
    ageStamps: inner.capabilities.ageStamps,
    clearer: null,
    keyLocks: inner.capabilities.keyLocks,
    storeAccess: inner.capabilities.storeAccess,
  );
}
```

Over a stack that offers no host, every call of `cellar.volumes` throws `CapabilityMissingError`, and the bulk operations work on the objects alone. A backend that hands out handles implements `ObjectMaterializer` beside `StorageBackend` and offers itself as `materializer: this`; one that cannot has no `materialize` method and passes `materializer: null`.

### A store that cannot hold a large value

Some stores cap the size of one value. Implement `PartStore` for yours: a record space under the caller's keys and a part space under generations, with `maxValueBytes` the largest value the store takes. Give it to `PartStoreBackend`, which splits every object into parts, commits the record that names them with one conditional write, and copies no part on a move; the parts never appear among the caller's keys. When the service has an object store beside it, put large values there; this kit is for a store that does not.

---

## Error handling

A failure that can happen at run time is a subtype of the sealed `StorageError`, and is meant to be caught. A mistake of the calling code (`ArgumentError`, `StateError`, `CapabilityMissingError`) is thrown before anything is changed, and is not a `StorageError`: fix the call instead of catching it.

```dart
try {
  await cellar.write('photos/sunset', bytes);
} on StorageFullError {
  print('no room: free some space');
} on ObjectNotFoundError catch (e) {
  print('missing key: ${e.key}');
} on StorageError catch (e) {
  print('storage error: $e');
}
```

<details>
<summary><b>🧰 every error type</b></summary>

<br>

| Error | Means |
|---|---|
| `ObjectNotFoundError` | Key doesn't exist |
| `EncryptionKeyMissingError` | Encrypted object, but the resolver returned no key — never silent ciphertext |
| `CorruptedObjectError` | Body data unrecoverable |
| `CorruptedMetadataError` | Metadata present but broken, with no truth to rebuild from |
| `ChunkVerificationError` | A chunk's MAC failed — carries the chunk index |
| `InvalidHeaderError` | Encrypted-format header unparseable |
| `InvalidKeyError` | Key violates the grammar, or a key has a segment that names one of cellar's own filesystem files (`.meta.json`, `.cellar_write.`, `.cellar_tombstone.`) |
| `KeyTooLongError` | A call would create a key of more than 320 characters, or the system refused the path as too long; a kind of `InvalidKeyError`, carrying the key, its `length` and its `limit`, and nothing was written |
| `KeyConflictError` | A write would make a key both an object and a folder of objects (`a` and `a/x`); carries `key` and `conflictsWith`, and nothing was written |
| `PreconditionFailedError` | A write with `ifAbsent` or `ifMatch`, or a delete or metadata change with `ifMatch`, found the object in another state; carries `key`, `expected` and `actual` (the etag now, null for no object), and nothing was changed |
| `WriteError` | The write itself failed (permission denied, a failed flush, a device error, the browser aborted the transaction); on the filesystem, any `FileSystemException` of a write, delete, copy or metadata change |
| `StorageFullError` | A `WriteError` for a full store: on the filesystem, the disk has no room or the user is over their quota; on web, the origin's storage quota is used up. The write did not happen; free space or tell the user |
| `StoreOpenError` | The system or the page refused to open the store; nothing was read or written |
| `StoreHeldError` | An older build in another tab still holds the store, and the wait for it ran out; the same call works once that tab is gone |
| `IncompatibleStoreError` | A newer version of cellar wrote this store; nothing in it was read or changed |
| `VolumeInUseError` | An engine holds a volume open, so it was not moved or deleted; `keys` names each one |
| `LifecycleStopTimeoutError` | `dispose` gave a running lifecycle pass its time and the pass did not stop; `step` says what it was doing |
| `ReadError` | The store could not be read (permission denied, a device error, a closed browser connection). A key that is not there is never this: it is `ObjectNotFoundError` |

</details>

<details>
<summary><b>🧩 what recovers silently, what throws</b></summary>

<br>

Recoverable situations recover silently instead of throwing: an unparseable metadata sidecar (the body is truth) is rebuilt on the next write; a failed backup-exclusion change is named to `onNotice`, is retried at the next open, and never fails a write — the bucket stays backed up when the exclusion could not be set and stays excluded when cellar's own exclusion could not be deleted.

Plain `throw`s are reserved for programmer error — `StateError` for using a disposed cellar, `ArgumentError` for invalid configuration, and `CapabilityMissingError` for a call that needs an ability the backend does not offer (`capabilities.conditions`, `volumes`, `storedBytes`, `verifier` or `materializer`); it carries `capability`, `backend` and `needed`, and nothing was changed.

</details>

---

## Going back to an older build

**Going back to an older build.** A build with an older cellar 2 either opens a store that a newer cellar 2 has used, or refuses it with one error. Either way nothing is lost, and from one release to the one before it, it always opens. Going back to cellar 1.0.0 is not supported: in a browser it cannot use the store, and elsewhere it lists cellar's own files among yours and counts their size, so a size limit there may delete more of your objects than it would. It does not find an object whose key holds a capital letter, and it never deletes one. Nothing of cellar's and no volume is changed, and moving forward again finds everything else.

---

## Platform support

<!-- support:begin readme -->
| Target | Architectures | Supported versions |
|---|---|---|
| Android | x64, Arm32, Arm64 | 24 to 37 |
| iOS | Arm64 | 15 to 27 |
| macOS | x64, Arm64 | Monterey (12) to Golden Gate (27) |
| Windows | x64, Arm64 | 10, 11 |
| Linux: Debian | x64, Arm64 | 10 to 13 |
| Linux: Ubuntu | x64, Arm64 | 20.04 LTS to 24.04 LTS |
| Chrome | JavaScript | 92 and newer |
| Chrome on Android | JavaScript | 109 and newer |
| Firefox | JavaScript | 111 and newer |
| Safari | JavaScript | 15.4 and newer |
| Safari on iPhone and iPad | JavaScript | 15.4 and newer |
| Edge | JavaScript | 92 and newer |
| Opera | JavaScript | 78 and newer |
| Samsung Internet | JavaScript | 21.0 and newer |
| Android WebView | JavaScript | 109 and newer |
Every cell, its verdict and its command: [docs/SUPPORT.md](https://github.com/whuppi/cellar/blob/v0.0.0/docs/SUPPORT.md)
<!-- support:end readme -->

Supported means a bug there is ours to fix. A command-line tool or a server is the macOS, Windows and Linux lines. An Android or iOS app takes its folders from [`cellar_flutter`](https://github.com/whuppi/cellar_flutter), since on Android only the app itself can ask for them. In a browser the store is IndexedDB.

<details>
<summary><b>🧩 where the data lands</b></summary>

<br>

Exactly where you said. On native, `roots.persistent` holds persistent buckets and `roots.purgeable` holds `purgeable` ones (`<root>/<name>/<bucket>/…`); a `FileSystemBackend` passed to `Cellar.withBackends` stores under the folder you give it. On web, storage is IndexedDB — one database per bucket, no directories involved.

Flutter apps don't pick paths at all: [`cellar_flutter`](https://github.com/whuppi/cellar_flutter)'s `openCellar` supplies the app's official support and cache directories on every platform.

</details>

---

## What cellar is not

Cellar keeps named bytes. It owns how its bytes and records lie on a disk or in a browser store, the small record beside a body, its own leftovers, and moving its own records forward when they change. The application owns everything inside: what an object means, its key scheme, the meaning of its metadata and content type, and which version of its own data a body holds. A cellar upgrade gives back every key, every byte, every content type and every metadata entry exactly as written.

In any version cellar never:

- parses a body;
- changes a key, a body, a content type or a metadata entry on its own;
- knows the application's data version, or offers hooks to migrate it;
- answers a question about objects beyond "what is under this prefix";
- keeps an index, a schema, or a change across several keys that either all happen or none, beyond a copy or a move of one object.

---

## Not in the box

Scope edges, each with a reasoned WONT_DO row in the [capability roadmap](docs/CAPABILITY_ROADMAP.md):

- **Queries / indexes** — use a database ([`drift`](https://pub.dev/packages/drift), [`hive`](https://pub.dev/packages/hive)) and map queries → cellar keys.
- **Small key-value prefs** — [`shared_preferences`](https://pub.dev/packages/shared_preferences); cellar is for bytes.
- **Per-key TTL** — give expiring data its own bucket (`maxAge`), or evict by key prefix.
- **User-visible files** (Files app, Downloads, pickers, share sheets) — [`device_io`](https://pub.dev/packages/device_io); cellar stores the bytes those flows produce.
- **Atomic changes of several keys** — a conditional write changes one object; change a set by writing the new objects under new keys and switching one pointer object with `ifMatch` ([Change only if unchanged](#change-only-if-unchanged)).
- **Sync and remote backends** — implement `StorageBackend` over your remote of choice and run the same checks the built-ins pass, `StorageBackendConformance`, `ConditionsConformance` and `SameKeyConformance` (`package:cellar/testing.dart`).
- **Compression** — `gzip.encode` before write (and before encrypting — ciphertext doesn't compress).
- **Locking on a network filesystem** — cellar locks commits across isolates, processes and browser tabs; a filesystem with no file locks, and a page served over plain http, stay yours to serialize.

---

## For maintainers

`make ask-mutation` runs the ask mutation proof over every ask: for each ask it replaces every read of it in `lib/` on a copy of the tree with the ask's default value (or, with no default, the other value in the test's `values`), runs that ask's test, and reports killed or survived. It is too slow for every commit, so it runs before a release, never on every commit; the release checklist is S6 in [Updating](docs/UPDATING.md).

---

## Docs

| Doc | What's inside |
|---|---|
| [Architecture](docs/ARCHITECTURE.md) | How it's built: the contract, the tree, the platform seam, durability mechanics |
| [Capabilities](docs/CAPABILITY_ROADMAP.md) | What's shipped, what's planned, what won't happen |
| [Updating](docs/UPDATING.md) | Maintenance recipes and the pinned-behavior watchlist |
| [Migration](docs/MIGRATION.md) | Upgrading from an earlier major, with before and after code |
| [Contributing](CONTRIBUTING.md) | Setup, PR workflow, adding backends and decorators |
| [Example](example/) | The whole tour in one runnable file, output checked by test |

---

## License

MIT. See [LICENSE](LICENSE).
