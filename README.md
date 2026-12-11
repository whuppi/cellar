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
- [Usage](#usage)
  - [Store](#store)
  - [Stream](#stream)
  - [Change only if unchanged](#change-only-if-unchanged)
  - [Lifecycle](#lifecycle)
  - [Encrypt](#encrypt)
  - [Materialize](#materialize)
  - [Volumes](#volumes)
  - [Bring your own path — `Cellar.atPath`](#bring-your-own-path--cellaratpath)
  - [Bring your own backend](#bring-your-own-backend)
- [Error handling](#error-handling)
- [Platform support](#platform-support)
- [Not in the box](#not-in-the-box)
- [Docs](#docs)

</details>

---

## Install

```yaml
dependencies:
  cellar:
```

No platform setup, no permissions, no per-platform Dart.

One rule up front: **the core never guesses where your data lives.** You pass a `roots:` pair (or a single `atPath` directory) on native; web needs nothing (IndexedDB). Flutter apps skip even that — [`cellar_flutter`](https://github.com/whuppi/cellar_flutter)'s `openCellar()` resolves the locations on every platform. The split is deliberate: cellar knows *how* to store on each system, your app says *where*, and `cellar_flutter` is only the Flutter way of saying where ([How and where](https://github.com/whuppi/cellar/blob/dev/docs/ARCHITECTURE.md#how-and-where)).

---

## Quick start

Construct, open, use, dispose — the whole lifecycle:

```dart
import 'package:cellar/cellar.dart';

final cellar = Cellar(
  name: 'my_tool',
  roots: StorageRoots(
    support: '/var/lib/my_tool',   // persistent buckets
    cache: '/var/cache/my_tool',   // evictable buckets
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
2. **Open** — `await cellar.open()`. Creates bucket directories, applies OS attributes (backup exclusion), sweeps Windows tombstones, runs `wipeOnOpen` rules, starts the lifecycle timer. Idempotent.
3. **Use** — every data method, all async.
4. **Dispose** — `await cellar.dispose()`. Stops the timer, disposes the backends it built. A disposed cellar can't be opened again — construct a new one.

Operations before `open()` or after `dispose()` throw `StateError` — the lifecycle can't be half-entered.

</details>

---

## The model

Two organizational concepts. Everything else is a feature attached to them.

### Keys

Keys are a grammar, not file paths: `/`-separated segments of `[a-zA-Z0-9][a-zA-Z0-9._-]*`. No traversal, no leading/trailing or doubled `/`, nothing Windows-unsafe. The same key works on every backend, and `validateKey` / `validatePrefix` are exported so you can pre-check user input.

Two more rules apply to a write, and they are the same on every platform. A segment may not end in `.meta.json` or contain `.cellar_write.` or `.cellar_tombstone.`, because on the filesystem cellar keeps its own files under those names (`InvalidKeyError`). And a key cannot be both an object and a folder of other objects: while `albums/summer` is an object, `albums/summer/1` is refused, and the other way round (`KeyConflictError`, naming both keys). An object lives at its key's path, and a path is a file or a folder, never both. Overwriting is fine, a key is free again after you delete the object in the way, and a web store that an earlier version filled with both keys keeps working for both.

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
      osBackup: false,                                            // skip iCloud / Time Machine
    ),
    'pending_uploads': BucketConfig(lifecycle: Lifecycle.scratch()), // wipe on open
  },
  defaultBucket: 'main',
);
await cellar.open();

await cellar.write('messages/abc', bytes);                        // default bucket
await cellar.write('thumb/abc', smallBytes, bucket: 'image_cache');
await cellar.wipeBucket('image_cache');                        // one atomic wipe
```

`copy` and `move` with `toBucket:` stream across buckets with metadata; `moveBucket` migrates whole buckets (optionally filtered by key). A `move` inside one bucket renames the file on the filesystem, so it costs no copy of the object's bytes; across buckets, a move copies the object and then deletes the source, since two buckets are two backends.

### Tenant scoping with `keyPrefix`

One string stamps a namespace onto every key in the cellar — per-user data, test isolation, migration prefixes:

```dart
final cellar = Cellar(name: 'my_app', roots: myRoots, keyPrefix: 'user/\$uid');

await cellar.write('photos/cat', bytes);   // stored at user/<uid>/photos/cat
final all = await cellar.list('');         // keys come back scope-relative: photos/cat
```

Results speak the same scope-relative keys you write with — a listed key round-trips into `read()` unchanged. The prefix exists only at rest.

<details>
<summary><b>🧩 buckets vs keyPrefix — which one do i want?</b></summary>

<br>

They're different axes. **Buckets** divide data by *kind* — what rules it lives under (does it expire? is it backed up? can I wipe it wholesale?). **keyPrefix** divides data by *owner* — whose data it is.

One cellar has one `keyPrefix`; all its buckets share it. Need multiple namespaces alive at once — per-user data AND device-wide data? Open multiple cellars; each is its own closed universe, and there's no API that can accidentally cross tenants:

```dart
final accountCellar = Cellar(name: 'my_app', roots: myRoots, keyPrefix: 'user/\$uid');
final deviceCellar = Cellar(name: 'my_app_device', roots: myRoots);
```

The one crossover: `wipeBucket` ignores the prefix — wiping is a bucket-level operation, across all tenants. Per-tenant cleanup is `deletePrefix('')`, which honors it. Cross-namespace transfers aren't built in — stream-read from one cellar, stream-write to the other.

</details>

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
await cellar.deletePrefix('docs/');              // bulk delete by prefix

// Change metadata only: bytes and content type stay.
await cellar.patchMetadata('docs/report', set: {'v': '3'}, remove: ['source']);
```

`head` returns `null` for an absent key; `ObjectInfo.lastModified` is non-null on every backend, and `ObjectInfo.encrypted` says whether the object is stored encrypted.

`list` returns every object under a prefix at once, which suits a small bucket. To walk a large one, ask for a page at a time; a null cursor ends the walk:

```dart
String? cursor;
do {
  final page = await cellar.listPage('docs/', cursor: cursor, limit: 100);
  for (final entry in page.entries) {
    print('${entry.key}: ${entry.storedBytes} bytes stored');
  }
  cursor = page.cursor;
} while (cursor != null);
```

A page promises no order, may hold fewer entries than `limit`, and reads no object's metadata: an entry's size is what the object occupies in the store (for an encrypted object, as stored), and `head` gives the plain size. An object that exists for the whole walk is returned exactly once; one written or deleted during it may be seen or missed.

`ObjectInfo.metadata` holds exactly what you wrote. Five names are cellar's own (`generation`, `chunkCount`, `totalSize`, `encrypted`, `originalSize`), and so is every name that begins `cellar.`: a write with one of them throws an `ArgumentError`, the same on every platform. `validateMetadata` runs the same check, so you can test a map before you write it.

<details>
<summary><b>🧰 the full facade — every method</b></summary>

<br>

The full facade, all the same shape: `write` / `writeStream`, `read` / `readStream` / `readRange`, `head`, `exists`, `list` / `listPage` / `listKeys`, `delete` / `deletePrefix`, `copy`, `move` (both take `toBucket:` to cross buckets), `wipeBucket`, `moveBucket`, `replaceMetadata` / `patchMetadata`, `materialize`, `storedBytes` (with `prefix:` for the bytes under a prefix).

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

Memory stays constant regardless of object size, and `readRange` touches only the overlapping chunks — encrypted and chunked objects included.

<details>
<summary><b>🧩 wait — what does "atomic" actually mean here?</b></summary>

<br>

A filesystem write goes to a temp file and is renamed into place; an IndexedDB chunked write tags every chunk with a generation and commits the manifest last. Either way: a crash mid-write leaves the **previous** object fully intact, and a reader never sees a torn file. A `writeStream` whose source stream fails leaves the previous object untouched too — pinned by the conformance suite on every backend.

A power cut is covered too, to the bucket's `Durability` level: with `relaxed` (the default) the last writes before the cut may be gone, each one whole; with `strict` a write that has returned is still there afterwards, at a higher cost per write on Apple platforms. Native only for now.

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

Two shapes arrive. `KeyChanged` is one key: a write, a metadata update, a delete, the target of a copy, one object a lifecycle pass evicted — eviction names its victims, so nothing re-reads for a pass that deleted nothing. `PrefixChanged` is everything under a prefix: `deletePrefix`, `wipeBucket`, `moveBucket`; its prefix is empty when the whole bucket moved. Both answer `touches(key, bucket:)`, and both speak the key you passed, before `keyPrefix` was applied.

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

`ifAbsent: true` writes only to a key that holds no object, which makes a write "create once". `delete` and `replaceMetadata` take `ifMatch` too, and `patchMetadata` retries by itself, so two patches of one object at once both land. A condition that does not hold throws `PreconditionFailedError` with the `expected` and `actual` etags and changes nothing.

The check is part of the commit, so it is exact against every isolate and process that uses the folder, and against every tab of the browser that uses the database. It is there on the native filesystem, on IndexedDB, on the chunk layer over a backend that has it, and on an encryption layer over any of them. On a backend of your own that offers none, `etag` is null and a conditional call throws `CapabilityMissingError` before it changes anything; read `backend.capabilities.conditions` to know.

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

`checksum` stores the CRC-32 of every object's stored bytes. On the filesystem that is one more small file for each object that has no content type and no metadata, with its own temp file and rename; on IndexedDB it is one more entry in the object's manifest. Every byte written is also walked once. `verifyReads` checks every whole `read` and `readStream` against the checksum: a read throws `CorruptedObjectError`, and a stream ends with it after it has delivered its bytes. `readRange` and `materialize` are not checked, because nothing passes through cellar when a caller reads a handle. A bucket that turns `checksum` on later has older objects with no checksum until they are written again, and one that turns it off keeps what is stored.

On the filesystem the checksum belongs to the body that the object's metadata file names by size and modification time. A file that another program rewrote has another modification time, so no checksum names it: it is that program's object, and `verify` answers `noChecksum` for it. Only damage that leaves the size and modification time as they were (a bad sector, a torn write the filesystem did not catch) is reported as `CorruptedObjectError` there. Over IndexedDB and any chunked store, any changed chunk record is caught.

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
'scratch': BucketConfig(lifecycle: Lifecycle.scratch()), // wiped on every open()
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
<summary><b>🧩 the inCacheRoot flag — which folder holds the bucket</b></summary>

<br>

`Lifecycle.cache` defaults to `inCacheRoot: true`: the bucket's folder is under `roots.cache`; with `false` it is under `roots.support`, on every native platform. What the system does with its cache folder is the platform's: iOS and Android may delete it under storage pressure. With `Cellar.atPath`, `Cellar.withBackends` and on the web the flag changes nothing, since you chose the place yourself or there is no folder.

Your `maxBytes` / `maxAge` rules run everywhere regardless; the system's deletion is not part of them.

</details>

### What the system may delete

A bucket's bytes are safe from your own code's mistakes, not always from the system that holds them:

| Where the bytes live | Who may delete them without asking |
|---|---|
| iOS and Android cache folder (`Lifecycle(inCacheRoot: true)`) | The system, when the device is short of space |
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

Cellar never requests on its own. `onNotice` hears once at `open()` when a bucket that is meant to last is best effort on the web.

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

Decryption is transparent (pass `decrypt: false` for raw ciphertext); `exclusive: true` gets you a private copy you may modify or delete. On a filesystem the handle is a hard link of the stored file, so nothing is copied. A write, a delete or an eviction of the key does not change what the handle reads, and `dispose()` removes the link. Do not use the path after `dispose()`. On the web the handle is a Blob URL of a file in the browser's origin private file system, so it reads back at any size; it uses the origin's storage until you call `dispose()`, which revokes the URL and removes the file. A page that cannot make such a file gets a Blob in memory, which may fail to read above a few hundred megabytes. On Linux and Android, where links are refused, the handle is the path of a file descriptor that cellar keeps open (`/proc/<pid>/fd/<n>`), and it is a snapshot too; `dispose()` closes it. Where the filesystem makes no links on any other system, the handle is the stored file itself and `isSnapshot` is false.

An encrypted object is different, since native code needs its plaintext: `materialize` writes the decrypted file to disk and keeps it for as long as a handle of the object lives. It goes into `.cellar-plaintext/<bucket>/` under the cache folder of your `roots` (under your path with `Cellar.atPath`), outside the bucket's own folder and out of the system's backup where the system allows it. The last `dispose()` removes it, and every `open()` removes what a crash left. The next `materialize` of the object decrypts it again.

<details>
<summary><b>🧩 live handles vs deletion</b></summary>

<br>

Deleting or overwriting a key never invalidates a read that is open. POSIX systems give this for free (the file persists until the last descriptor closes). Windows allows it only when every open handle shares delete access, so cellar opens its own streamed reads that way, replaces a file with a rename that keeps open handles valid, and deletes by renaming the file to a tombstone, which is swept on the next `open()`. Tombstones are invisible to `list`/`head` and can't collide with real keys. A handle of `materialize` is a private hard link, so a program that holds it open, with or without delete sharing, stops neither a write nor a delete of the key, and keeps reading the bytes it opened. Such a program only keeps `dispose()` from removing the link; the sweep removes it later. A handle that is never disposed keeps its bytes on disk until the sweep finds its lease a day old.

</details>

### Volumes

An object lands whole and is never edited where it sits. A database is not that: an engine opens it where it is and rewrites it as it goes. A **volume** is a space inside a bucket for such an engine. Cellar gives it a place and a lifetime, and never reads or writes what the engine keeps in it:

```dart
final volume = await cellar.volumes.create('profiles/ada', bucket: 'profiles');

final database = switch (volume) {
  VolumeDirectory(:final path) => openDatabaseInFolder(path),                 // native
  VolumeIndexedDb(:final databaseName) => openDatabaseIn(databaseName),       // web
};
```

`create` makes the volume when there is none, does nothing when it exists, and answers a value: nothing to dispose. `list`, `size`, `delete`, `copy` and `move` complete the set, and a volume key follows the rules of a write. A volume and an object may have the same key: they are two spaces. No object operation reaches a volume, so no listing, count, lifecycle pass or `storedBytes` total ever sees one.

That one switch is the only place your app names a platform. A profile is an ordinary prefix, and `deletePrefix`, `wipeBucket`, `moveBucket` and `copyPrefixAcrossBuckets` carry the volumes under it after the objects, identical on every platform. A volume that refuses does not stop the rest: everything else is done, and one `VolumeInUseError` names those that stayed.

**What a delete promises.** A delete or move of a volume that an engine holds open either succeeds and cuts that engine off, or throws `VolumeInUseError` having changed nothing. It never damages a volume and never waits on the engine. Each time a volume is made it gets a new incarnation (a new folder name, a new database name), so an engine still open on a deleted volume can never touch the volume that a later `at` makes. The promise is exact on safety and best effort on loudness: an engine with every file already open may go on writing into a deleted volume until it closes them. Close the engine before a delete.

**What a bucket's settings mean for a volume.** Its location, its backup flag and the `keyPrefix` apply. Its size limit, eviction, durability, encryption, checksums and etags do not: the engine encrypts its own file.

**A consistent copy.** Cellar cannot make a copy of a live engine consistent. Close the engine first, or use the engine's own tool: SQLite's backup or `VACUUM INTO`, LMDB's copy, RocksDB's checkpoint. On native a copy checks the size and modification time of every file before and after, and a file that changed fails the copy with `VolumeInUseError`; that is a net, not a promise. On web no such net exists.

<details>
<summary><b>🧩 what a key means on each substrate</b></summary>

<br>

On a filesystem a volume is a folder under the bucket's `.cellar` folder, where no key can lie: `.cellar/volumes/<key>/.v<16 hex digits>/`. The engine names its own files in it. The `.v…` folder is the incarnation. A delete renames it to `.cellar/trash` in one step and then removes it, so a crash leaves the old volume or none. On POSIX the open files of an engine keep working after the rename, and the engine is cut off from the volume. On Windows the rename fails while a file is open, and the call throws `VolumeInUseError` with the volume untouched and still usable. `size` is the bytes of the files in the folder.

On web a volume is a whole IndexedDB database that an engine with an IndexedDB-backed virtual filesystem opens, named `<bucket database>__volume__<16 hex digits>`. A registry store beside the object records maps each key to the name. `delete` removes the record and puts a tombstone for the database in one transaction, then asks the browser to delete the database. It returns after that transaction and never waits: the browser deletes the database when the last connection to it closes, and a tombstone that is left (a tab closed first) is retried by a sweep that `Cellar` starts without waiting each time it opens a bucket. The sweep leaves what a copy is filling alone until it is a day old, on both platforms, so opening a second tab never breaks a copy in flight; a copy that runs past a day can be swept, and then fails with a `WriteError` instead of committing. `size` reads every record of the database, and is paid only there. The database does not exist until the engine first opens it, so its size is zero before.

</details>

### Bring your own path — `Cellar.atPath`

For directories cellar doesn't resolve itself — Downloads, external storage, anything you obtained from the platform:

```dart
final cellar = Cellar.atPath(
  '/var/lib/my_service/data',
  name: 'exports',
  buckets: {'exports': BucketConfig()},
  defaultBucket: 'exports',
);
await cellar.open();
```

Native-only by design — it throws `UnsupportedError` at `open()` on web, so cross-platform misuse fails loud.

### Bring your own backend

`package:cellar/cellar_lowlevel.dart` exposes the raw pieces for hand-rolled stacks — every backend and decorator implements the same `StorageBackend` interface:

```dart
import 'package:cellar/cellar.dart';
import 'package:cellar/cellar_lowlevel.dart';

final backend = EncryptedBackend(
  inner: ChunkedBackend(inner: FileSystemBackend('/var/data/main')),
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

A volume works through your stack only when every layer offers the host beneath it. `EncryptedBackend` and `ChunkedBackend` do; a decorator of your own, built on `ForwardingBackend`, offers nothing until you pass the capability on:

```dart
class AuditedBackend extends ForwardingBackend {
  AuditedBackend(super.inner);

  @override
  BackendCapabilities get capabilities => BackendCapabilities(
    volumes: inner.capabilities.volumes,
    chunkStore: inner.capabilities.chunkStore,
    mover: inner.capabilities.mover,
    storedBytes: inner.capabilities.storedBytes,
    conditions: inner.capabilities.conditions,
    otherWriters: inner.capabilities.otherWriters,
    verifier: inner.capabilities.verifier,
    materializer: inner.capabilities.materializer,
    persistence: inner.capabilities.persistence,
  );
}
```

Over a stack that offers no host, every call of `cellar.volumes` throws `CapabilityMissingError`, and the bulk operations work on the objects alone. A backend that hands out handles implements `ObjectMaterializer` beside `StorageBackend` and offers itself as `materializer: this`; one that cannot has no `materialize` method and passes `materializer: null`.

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
| `InvalidKeyError` | Key violates the grammar, or a write's key has a segment that names one of cellar's own filesystem files (`.meta.json`, `.cellar_write.`, `.cellar_tombstone.`) |
| `KeyConflictError` | A write would make a key both an object and a folder of objects (`a` and `a/x`); carries `key` and `conflictsWith`, and nothing was written |
| `PreconditionFailedError` | A write with `ifAbsent` or `ifMatch`, or a delete or metadata change with `ifMatch`, found the object in another state; carries `key`, `expected` and `actual` (the etag now, null for no object), and nothing was changed |
| `WriteError` | The write itself failed (permission denied, a failed flush, a device error, the browser aborted the transaction); on the filesystem, any `FileSystemException` of a write, delete, copy or metadata change |
| `StorageFullError` | A `WriteError` for a full store: on the filesystem, the disk has no room or the user is over their quota; on web, the origin's storage quota is used up. The write did not happen; free space or tell the user |
| `ReadError` | The store could not be read (permission denied, a device error, a closed browser connection). A key that is not there is never this: it is `ObjectNotFoundError` |

</details>

<details>
<summary><b>🧩 what recovers silently, what throws</b></summary>

<br>

Recoverable situations recover silently instead of throwing: an unparseable metadata sidecar (the body is truth) is rebuilt on the next write; a failed backup-exclusion attribute degrades to the safe backed-up state.

Plain `throw`s are reserved for programmer error — `StateError` for using a disposed cellar, `ArgumentError` for invalid configuration, and `CapabilityMissingError` for a call that needs an ability the backend does not offer (`capabilities.conditions`, `volumes`, `storedBytes`, `verifier` or `materializer`); it carries `capability`, `backend` and `needed`, and nothing was changed.

</details>

---

## Platform support

<!-- support:begin readme -->
| Target | Architectures | Supported versions | May also run from |
|---|---|---|---|
| Android | x64, Arm32, Arm64 | 24 to 37 |  |
| iOS | Arm64 | 15 to 27 |  |
| macOS | x64, Arm64 | Monterey (12) to Golden Gate (27) |  |
| Windows | x64, Arm64 | 10, 11 |  |
| Linux: Debian | x64, Arm64 | 10 to 13 |  |
| Linux: Ubuntu | x64, Arm64 | 20.04 LTS to 24.04 LTS |  |
| Chrome | JavaScript, WebAssembly | Latest 2 | 86 |
| Chrome on Android | JavaScript, WebAssembly | Latest 2 | 109 |
| Firefox | JavaScript, WebAssembly (147+ with opt-in) | Latest 2 | 126 |
| Safari | JavaScript, WebAssembly (26.2+ with opt-in) | 15.6 and newer | 15.4 |
| Safari on iPhone and iPad | JavaScript, WebAssembly (26.2+ with opt-in) | 15.6 and newer | 15.4 |
Every cell, its proof and its command: [docs/SUPPORT.md](https://github.com/whuppi/cellar/blob/v0.0.0/docs/SUPPORT.md)
<!-- support:end readme -->

Supported means a bug there is ours to fix. A version in the last column is not tested and not promised; nothing we know stops cellar there, and a report is welcome. A command-line tool or a server is the macOS, Windows and Linux lines. An Android or iOS app takes its folders from [`cellar_flutter`](https://github.com/whuppi/cellar_flutter), since on Android only the app itself can ask for them. In a browser the store is IndexedDB.

<details>
<summary><b>🧩 where the data lands</b></summary>

<br>

Exactly where you said. On native, `roots.support` holds persistent buckets and `roots.cache` holds `inCacheRoot` ones (`<root>/<name>/<bucket>/…`); `Cellar.atPath` puts everything under the one directory you gave. On web, storage is IndexedDB — one database per bucket, no directories involved.

Flutter apps don't pick paths at all: [`cellar_flutter`](https://github.com/whuppi/cellar_flutter)'s `openCellar` supplies the app's official support and cache directories on every platform.

</details>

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
- **Locking across a network filesystem or two browser tabs** — cellar locks commits on a local native folder, across isolates and processes; a filesystem with no file locks and two tabs on one store stay yours to serialize.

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
