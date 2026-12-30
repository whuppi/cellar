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

cellar stores bytes under a key: images, audio, video, documents, downloads, model files, caches. On a phone, a desktop or a server the bytes are files. In a browser they are in IndexedDB. Your code for objects is the same on every platform.

cellar does what plain files leave to you. After a crash you find the old object or the new one, never half of one. A write can say "only if nobody changed it", so two writers do not replace each other's work. An encrypted object still streams. cellar is pure Dart: no Flutter SDK and no plugins.

> **Building a Flutter app?** Use [`cellar_flutter`](https://github.com/whuppi/cellar_flutter). Its `openCellar()` finds the folders of your app and gives you this whole API. Everything on this page applies to it.

> **Upgrading from an older version?** Read the [migration guide](docs/MIGRATION.md) first. It shows each change with the code before and after. cellar opens the data that older versions stored.

| | What you can do |
|:---|:---|
| **Store** | Keep bytes under a key, with a content type and your own metadata |
| **Stream** | Write from a stream, read as a stream, read one range of bytes |
| **Organise** | Group data in buckets, use prefixes as folders, give each user a prefix |
| **Limit** | Set a size limit and an age limit for a bucket. cellar deletes the oldest objects |
| **Change safely** | Rely on atomic writes. Write only if nobody else changed the object |
| **Protect** | Encrypt objects, and still stream them and read any part. Find damaged objects with checksums |
| **Give to other code** | Get a real file path or URL. Give a database engine, such as SQLite, a place |
| **Store elsewhere** | Choose your own folders, or store in a place of your own |

cellar works beside a database, a store for small settings and a file picker. [What to use beside cellar](#what-to-use-beside-cellar) names one for each.

> like it? a [⭐ star](https://github.com/whuppi/cellar) or [👍 like](https://pub.dev/packages/cellar) is the entire marketing budget. [Bugs & features →](https://github.com/whuppi/cellar/issues)

---

<details>
<summary><b>👀 Peek inside</b></summary>

- [Install](#install)
- [Quick start](#quick-start)
- [How your data is organised](#how-your-data-is-organised)
- [Usage](#usage)
  - [Write](#write)
  - [Read](#read)
  - [Find and list](#find-and-list)
  - [Delete](#delete)
  - [Copy and move](#copy-and-move)
  - [Know when something changes](#know-when-something-changes)
  - [Write only if nobody else did](#write-only-if-nobody-else-did)
  - [Keep a bucket within limits](#keep-a-bucket-within-limits)
  - [Know what the system may delete](#know-what-the-system-may-delete)
  - [Check for damage](#check-for-damage)
  - [Encrypt](#encrypt)
  - [Give other code a file path or a URL](#give-other-code-a-file-path-or-a-url)
  - [Give a database engine a place](#give-a-database-engine-a-place)
  - [Choose the folder of each bucket](#choose-the-folder-of-each-bucket)
- [On the web](#on-the-web)
- [Use your own storage](#use-your-own-storage)
- [When something fails](#when-something-fails)
- [What you can rely on](#what-you-can-rely-on)
- [Where it runs](#where-it-runs)
- [What to use beside cellar](#what-to-use-beside-cellar)
- [Docs](#docs)

</details>

---

## Install

```yaml
dependencies:
  cellar:
```

To store and read data, you need no setup step and no permissions.

cellar never guesses where your data lives. You decide:

| What you want | What you do |
|:---|:---|
| cellar finds the folders for me | In a Flutter app, call `openCellar()` from [`cellar_flutter`](https://github.com/whuppi/cellar_flutter) |
| I give two folders: one for data, one for cache | Pass `roots:`, as in the [quick start](#quick-start) |
| I choose the folder of each bucket | See [Choose the folder of each bucket](#choose-the-folder-of-each-bucket) |
| My code runs in a browser | Nothing. A browser has no folders |

---

## Quick start

Open the cellar, put something on a shelf, and take it down again:

```dart @example /test/doc_samples/quick_start.dart#quick_start
import 'package:cellar/cellar.dart';

final cellar = Cellar(
  name: 'jellyflix',
  roots: StorageRoots(
    // for data that must stay
    persistent: '/var/lib/jellyflix',
    // for data that the system may delete
    purgeable: '/var/cache/jellyflix',
  ),
);
await cellar.open();

// the poster of tonight's film goes on the shelf
await cellar.write(
  'posters/spirited-away',
  posterBytes,
  contentType: 'image/jpeg',
);
final poster = await cellar.read('posters/spirited-away');
final onShelf = await cellar.exists('posters/spirited-away');
// pip would never delete this one. it is here to show you the call
await cellar.delete('posters/spirited-away');

// when your program ends
await cellar.dispose();
```

Call `open()` before any other call. A call before `open()` or after `dispose()` throws `StateError`. Await your own calls before `dispose()`: in a browser, `dispose()` does not wait for them.

In your own tests, use `memoryCellar()` from `package:cellar/testing.dart`: a cellar that keeps everything in memory. Give it the same `buckets`, `defaultBucket`, `keyPrefix` and `encryption` as your app.

<details>
<summary><b>🧩 what happens at <code>open()</code> and <code>dispose()</code>?</b></summary>

<br>

| Step | Call | What happens |
|:---|:---|:---|
| Construct | `Cellar(...)` | Checks your configuration. Reads and writes nothing. |
| Open | `await cellar.open()` | Clears the scratch buckets, starts the lifecycle timer. The first write of a bucket creates its folder. |
| Use | `write`, `read`, `list`, ... | Every call is asynchronous. |
| Dispose | `await cellar.dispose()` | Stops the timer, waits for a lifecycle check that is running, and closes what cellar built. |

A second `open()` returns at once. You cannot open a cellar again after `dispose()`: construct a new one.

</details>

---

## How your data is organised

| What you have | cellar's word |
|:---|:---|
| Some bytes with a name, a content type and your own metadata | an object |
| The name. It can have parts with `/` between them: `photos/2026/sunset` | a key |
| The start of a name, used like a folder: `photos/` | a prefix |
| A kind of data with its own rules, for example a cache | a bucket |
| The data of one user, kept separate from the other users | a `keyPrefix` |
| A database file that an engine rewrites in place | a volume |

### Keys

- A key has segments with `/` between them: `photos/sunset-1.png`.
- A segment starts with a letter (`a` to `z`, `A` to `Z`) or a digit. After that it can have letters, digits, `.`, `_` and `-`.
- Upper and lower case are different on every platform: `photos/a` and `Photos/a` are two objects.
- A prefix is plain text. `list('photos')` also matches `photos_old/b`. End it with `/` to mean one folder.
- Do not build a file path from a key. The file on disk can have another name.

<details>
<summary><b>🧰 every rule for a key, and the error for each</b></summary>

<br>

| If your key | You get |
|:---|:---|
| has an empty segment, or `/` at the start or at the end | `InvalidKeyError` |
| has a character other than letters, digits, `.`, `_` and `-`, or a segment that starts with `.`, `_` or `-` | `InvalidKeyError` |
| is longer than 320 characters with the `keyPrefix`, in a call that creates it | `KeyTooLongError` |
| is already a folder of objects, or is under a key that is an object | `KeyConflictError` |
| has a segment that ends in `.meta.json`, in a call that creates it | `InvalidKeyError` |
| has a segment with `.cellar_write.` or `.cellar_tombstone.` in it, in a call that creates it | `InvalidKeyError` |

Check a key from user input with `validateKey` or `validatePrefix`.

</details>

### Buckets

A bucket is a kind of data with its own rules. If you need only one kind, use the default bucket and never name it.

```dart @example /test/doc_samples/run/readme.dart#buckets
final cellar = Cellar(
  name: 'jellyflix',
  roots: myRoots,
  buckets: {
    // the shelf: stays, and is backed up
    'library': BucketConfig(),
    // posters and thumbnails: at most 100 MB, not in the system's backup
    'image_cache': BucketConfig(
      lifecycle: Lifecycle.cache(maxBytes: 100 * 1024 * 1024),
      excludeFromBackup: true,
    ),
    // half-finished downloads: cleared at every open()
    'downloading': BucketConfig(lifecycle: Lifecycle.scratch()),
  },
  defaultBucket: 'library',
);
await cellar.open();

// no bucket named: this one goes to the default bucket
await cellar.write('subtitles/one-piece/s01e03.en', subtitleBytes);
await cellar.write('posters/one-piece', posterBytes, bucket: 'image_cache');
```

You can add `bucket:` to every call that takes a key.

### One prefix per user

Set `keyPrefix` to keep the data of each user, or of each profile, separate. cellar adds it to every key that you give, and returns keys without it.

```dart @example /test/doc_samples/run/readme.dart#key_prefix
// this cellar is dad's profile
final cellar = Cellar(
  name: 'jellyflix',
  roots: myRoots,
  keyPrefix: 'profile/dad',
);
await cellar.open();

// stored at profile/dad/watchlist
await cellar.write('watchlist', watchlistBytes);
// dad gets his own keys back, without the prefix: watchlist
final mine = await cellar.list('');
```

| You want to separate | Use | Example |
|:---|:---|:---|
| kinds of data with different rules | buckets | `library`, `image_cache` |
| the data of each user or profile | `keyPrefix` | `profile/dad` |

One cellar has one `keyPrefix`. For two profiles at the same time, open two cellars. One person can have two profiles in the same way: `profile/dad` and `profile/dad-late-night`.

- A profile reaches only its own keys: `list`, `walk` and `deletePrefix` see nothing outside the prefix. `clearBucket` clears the bucket for every profile.
- A prefix separates names, and it locks nothing. A person who can read the files of the device reads every profile. To lock a profile, [give it its own wrapping key](#give-each-profile-its-own-wrapping-key).

---

## Usage

The samples use an open `cellar`. The [API reference](https://pub.dev/documentation/cellar/latest/) has the full contract of every call.

### Write

```dart @example /test/doc_samples/run/readme.dart#write
await cellar.write(
  'subtitles/one-piece/s01e03.en',
  subtitleBytes,
  contentType: 'text/vtt',
  metadata: {'lang': 'en', 'draft': 'yes'},
);

// from a stream: a download, a recording, a large file
await cellar.writeStream(
  'episodes/one-piece/s01e03',
  downloadStream,
  onProgress: (written, total) => updateBar(written),
);

// pip read the subtitles and found no mistake: change the metadata only.
// the bytes and the content type stay as they are
await cellar.patchMetadata(
  'subtitles/one-piece/s01e03.en',
  set: {'checkedBy': 'pip'},
  remove: ['draft'],
);
```

<!-- needs:begin write -->
| I want to | Use | Good to know |
|:---|:---|:---|
| store bytes that I hold in memory | `write` | The whole object is in memory. |
| store what a stream produces | `writeStream` | One piece at a time, whatever the size. |
| change the metadata of an object and keep its bytes | `replaceMetadata`, `patchMetadata` | The bytes are not read. `patchMetadata` changes some entries. `replaceMetadata` replaces them all. |
<!-- needs:end write -->

- A write replaces the object at the key. It is atomic: see [What you can rely on](#what-you-can-rely-on).
- Do not start a metadata name with `cellar.`. cellar keeps those names for itself, and a write with one throws `ArgumentError`.
- To compress an object, call `gzip.encode` before you write it. cellar encrypts after that, which is the right order.
- To change several objects as one step, use [this pattern](#change-several-objects-as-one-step).

### Read

```dart @example /test/doc_samples/run/readme.dart#read
final subtitles = await cellar.read('subtitles/one-piece/s01e03.en');

// a whole episode, a small part at a time
await for (final chunk in cellar.readStream('episodes/one-piece/s01e03')) {
  player.add(chunk);
}

// one range of bytes, for example to seek to minute 12
final slice = await cellar.readRange(
  'episodes/one-piece/s01e03',
  start: 44100,
  length: 8192,
);
```

<!-- needs:begin read -->
| I want to | Use | Good to know |
|:---|:---|:---|
| read a whole object into memory | `read` | The whole object is in memory. |
| read a whole object in order, with bounded memory | `readStream` | One piece at a time. You cannot seek. |
| read one range of bytes | `readRange` | Only the range is in memory. |
| give a whole file or a URL to code that is not Dart | `materialize` | See [Give other code a file path or a URL](#give-other-code-a-file-path-or-a-url). |
<!-- needs:end read -->

A read of a missing key throws `ObjectNotFoundError`.

### Find and list

```dart @example /test/doc_samples/run/readme.dart#find_and_list
// null when there is no object
final info = await cellar.head('posters/spirited-away');
print('${info?.size} bytes, ${info?.contentType}, ${info?.metadata}');

// everything under a prefix, sorted by key
final posters = await cellar.list('posters/');

// a long series: one object at a time
await for (final entry in cellar.walk('episodes/', withInfo: true)) {
  print('${entry.key}: ${entry.info?.size} bytes');
}
```

<!-- needs:begin list -->
| I want to | Use | Good to know |
|:---|:---|:---|
| know whether an object exists | `exists` | No metadata is read. |
| get the facts of one object | `head` | Size, content type, metadata, date, etag. No bytes of the object are read. |
| get everything under a prefix at once | `list`, `listKeys` | The whole result is in memory, sorted by key. |
| go through a large bucket | `walk` | One object at a time, in no promised order. |
| get one page, and keep nothing between calls | `listPage` | You get a page and a cursor. A null cursor means the end. |
| know how much is stored | `storedBytes` | For a bucket, or for a prefix. |
<!-- needs:end list -->

### Delete

```dart @example /test/doc_samples/run/readme.dart#delete
// one object. a missing key is not an error
await cellar.delete('episodes/planet-earth/s01e03');
// every object under the prefix: the whole series
await cellar.deletePrefix('episodes/planet-earth/');
// the whole bucket
await cellar.clearBucket('image_cache');
```

<!-- needs:begin delete -->
| I want to | Use | Good to know |
|:---|:---|:---|
| delete one object | `delete` | A missing key is not an error. |
| delete everything under a prefix | `deletePrefix` | Objects only: volumes stay. Only the data of this `keyPrefix`. |
| clear a whole bucket | `clearBucket` | Objects and volumes, for every `keyPrefix`. |
<!-- needs:end delete -->

### Copy and move

```dart @example /test/doc_samples/run/readme.dart#copy_and_move
await cellar.copy('watchlist', 'watchlist_backup');

// a rename
await cellar.move('posters/untitled', 'posters/re-zero');
// the download is complete: out of 'downloading', onto the shelf
await cellar.move(
  'episodes/re-zero/s03e07',
  'episodes/re-zero/s03e07',
  bucket: 'downloading',
  toBucket: 'library',
);
// every object under a prefix
await cellar.movePrefix('episodes/new/', 'episodes/seen/');
// never replaces an object
await cellar.copy('watchlist', 'watchlist_2026', ifAbsent: true);
```

- A move inside one bucket on the filesystem is a rename. No bytes are copied, unless you pass `ifAbsent: true`.
- A move into another bucket copies the object and then deletes the source.
- With `ifAbsent: true`, cellar never replaces an object. It throws `PreconditionFailedError`.
- An encrypted object stays encrypted when you copy or move it. Another bucket encrypts it again, and so does a place with another wrapping key.
- If the other bucket has no encryption, the call throws `CapabilityMissingError` and stores nothing.
- You also have `copyPrefix` and `moveBucket`.

### Know when something changes

Listen to `cellar.changes`. You get an event after this `Cellar` object stored a change.

```dart @example /test/doc_samples/run/readme.dart#changes
await for (final change in cellar.changes) {
  // a new episode is on the shelf: show the shelf again
  if (change.touches('episodes/re-zero/s03e07', bucket: 'library')) {
    await refreshShelf();
  }
}
```

- `KeyChanged` is for one key: a write, a delete, a copy onto it, an eviction.
- `PrefixChanged` is for everything under a prefix: `deletePrefix`, `clearBucket`, `copyPrefix`, `movePrefix`, `moveBucket`.
- `changes` reports only what this `Cellar` object did. To see the changes of another tab or process, compare etags.

### Write only if nobody else did

Two writers read the same object. Both change it, and both write it back. The second write replaces the first, and nobody notices.

Every object has an `etag`: a stamp that changes with every write. Give the stamp back with your write. cellar then writes only if the stamp is still the same.

```dart @example /test/doc_samples/run/readme.dart#if_match
// where dad stopped, as this window sees it now
final info = await cellar.head('continue-watching/planet-earth');

// ... this window plays ten more minutes ...

// save the new position, but only if the other window saved none
await cellar.write(
  'continue-watching/planet-earth',
  newPosition,
  ifMatch: info!.etag,
);
```

If the stamp has moved, the call throws `PreconditionFailedError`. Nothing was written: the object is as the other writer left it. Read it again, and decide with the new bytes.

**Create only if it does not exist yet.** Pass `ifAbsent: true`:

```dart @example /test/doc_samples/run/readme.dart#if_absent
// the first writer wins. a second one gets PreconditionFailedError
await cellar.write('watchlist', firstWatchlist, ifAbsent: true);
```

- cellar checks the condition inside the commit. So the check is correct when other isolates, processes or tabs write too.
- `delete`, `replaceMetadata` and `patchMetadata` take `ifMatch` too.
- A counter must try again when another writer was faster. The whole loop is below.

<details>
<summary><b>🧰 the whole loop: try again when another writer was faster</b></summary>

<br>

It reads, changes and writes back, and starts again after a `PreconditionFailedError`. It also covers the first write, when there is no object yet:

```dart @example /test/doc_samples/run/readme.dart#count_play
// pip pressed play again: count it.
// read, change, write back. start again if another writer was faster
while (true) {
  final info = await cellar.head('rewatches/spirited-away');
  final value = info == null
      ? 0
      : int.parse(utf8.decode(await cellar.read('rewatches/spirited-away')));
  try {
    await cellar.write(
      'rewatches/spirited-away',
      Uint8List.fromList(utf8.encode('${value + 1}')),
      // only if the object still has this etag
      ifMatch: info?.etag,
      // only if there is still no object
      ifAbsent: info == null,
    );
    break;
  } on PreconditionFailedError {
    // another writer changed the object first. nothing was written
  }
}
```

</details>

#### Change several objects as one step

cellar changes one object at a time. To change a set, write the new objects under new keys. Then change one small object that names the set. Readers read the small object first, so they see the old set or the new set, never a mix.

```dart @example /test/doc_samples/run/readme.dart#change_set
final pointer = await cellar.head('shelf/current');
// a new random id for each set, so two writers never share one
final next = 'shelf/${newRandomId()}';
// the episode, its subtitles and its thumbnail, under new keys
await cellar.write('$next/episode', episodeBytes);
await cellar.write('$next/subtitles', subtitleBytes);
await cellar.write('$next/thumbnail', thumbnailBytes);
// one small write puts all three on the shelf, or none
await cellar.write(
  'shelf/current',
  Uint8List.fromList(utf8.encode(next)),
  ifMatch: pointer?.etag,
  ifAbsent: pointer == null,
);
// afterwards, delete the objects of the old set
```

### Keep a bucket within limits

Some things get better in a cellar with age. A cache does not. So give a bucket a size limit or an age limit. cellar checks the bucket on a timer and evicts (deletes) what is over the limit.

```dart @example /test/doc_samples/run/readme.dart#limits
final buckets = {
  // posters: at most 100 MB. cellar evicts the oldest objects first
  'image_cache': BucketConfig(
    lifecycle: Lifecycle.cache(maxBytes: 100 * 1024 * 1024),
  ),
  // a download for a flight: cellar evicts it after 30 days
  'downloads': BucketConfig(
    lifecycle: Lifecycle(maxAge: Duration(days: 30)),
  ),
  // half-finished downloads: cleared at every open()
  'downloading': BucketConfig(lifecycle: Lifecycle.scratch()),
};
```

- A limit holds for a whole bucket. For objects that must go after different times, make one bucket for each time.
- Between two checks a bucket can be over its limit.
- Call `runLifecycle()` to check now. Call `shrinkTo(bytes)` to make a bucket smaller now.
- A bucket with `Lifecycle.scratch()` is cleared at every `open()`, also when another tab or process uses it.

<details>
<summary><b>🧰 every setting of <code>Lifecycle</code></b></summary>

<br>

| You want to | Set |
|:---|:---|
| keep the bucket under a size | `maxBytes` |
| delete objects after some time | `maxAge` |
| check the size limit after every write, not only on the timer | `enforceOnWrite: true` |
| keep the objects that your app read recently | `order: EvictionOrder.unreadFirst` |
| never evict some objects | `canEvict`, your function. It gets the bucket, the object and the reason |
| know which objects were evicted | `onEvicted`, your function |
| check more often, or less often | `runInterval` |
| leave free room after a check | `evictTo` |
| start with an empty bucket at every `open()` | `Lifecycle.scratch()` |
| put the bucket in the cache folder, which the system may delete | `purgeable: true`. `Lifecycle.cache` sets it |

If an eviction fails, cellar calls the `onLifecycleError` function that you gave to `Cellar`, with the bucket, the key and the error, and continues.

</details>

**`maxAge` and the clock.** `maxAge` deletes data, and the clock of a device can be wrong. So cellar never deletes by age after only one reading of the clock. If you have a better clock, for example the time from your server, give it as `trustedNow`. cellar then uses only that time for age.

```dart @example /test/doc_samples/run/readme.dart#trusted_now
final cellar = Cellar(
  name: 'jellyflix',
  roots: myRoots,
  // a DateTime, or null if you have none now
  trustedNow: () async => myServerTime(),
);
```

Use `maxAge` only for data that you can lose. Full contract: `Lifecycle.maxAge` in the [API reference](https://pub.dev/documentation/cellar/latest/).

### Know what the system may delete

cellar deletes an object only when your code or your rules say so. But the system that holds the bytes can sometimes delete them too:

| Your data is in | It can be deleted by |
|:---|:---|
| the cache folder of a phone (a bucket with `purgeable: true`) | the system, when the device has little space |
| any other folder | only the user and your app |
| a browser that has not granted persistence | the browser, when it has little space or the user stays away |
| a browser that has granted persistence | only the user |

A browser deletes everything of your site at once: every bucket and every volume.

```dart @example /test/doc_samples/run/readme.dart#persistence
// persistent, bestEffort or unknown
final state = await cellar.persistence(bucket: 'library');

if (state == StoragePersistence.bestEffort) {
  // if the browser refuses, you get bestEffort again. it is not an error
  await cellar.requestPersistence();
}
```

cellar never asks for the grant by itself. Ask when the user saves something important, inside a click or a tap.

### Check for damage

A disk can return other bytes than you stored. Turn on a checksum for a bucket, and cellar can find such an object.

```dart @example /test/doc_samples/run/readme.dart#checksum
final cellar = Cellar(
  name: 'jellyflix',
  roots: myRoots,
  buckets: {
    'default': const BucketConfig(checksum: true, verifyReads: true),
  },
);
await cellar.open();

// VerifyOutcome.verified, or VerifyOutcome.noChecksum if the object has none.
// if the bytes are damaged, verify throws CorruptedObjectError
final outcome = await cellar.verify('episodes/planet-earth/s01e03');
```

- `checksum: true` stores a checksum with every object that you write from now on. It is the checksum of the bytes that cellar stored, also when you change your buffer during the write.
- `verifyReads: true` checks every `read` and every `readStream`. It does not check `readRange` and `materialize`.
- `verifyReads` does not check the checksum of an encrypted object of at most one chunk. Its encryption checks those bytes anyway.
- A checksum finds damage. It does not protect you from a person who changes the bytes.

### Encrypt

Give cellar a cipher and a wrapping key: 32 secret bytes that your app keeps. cellar then encrypts every object that you write, in chunks. So you can still stream an encrypted object, and read any range of it. The cipher, AES-256-GCM, is in the package [`cellar_ciphers`](https://pub.dev/packages/cellar_ciphers).

<!-- sample: shown, it needs cellar_ciphers, which is not on pub.dev yet -->
```dart
import 'package:cellar/cellar.dart';
import 'package:cellar_ciphers/cellar_ciphers.dart';

final cellar = Cellar(
  name: 'jellyflix',
  roots: myRoots,
  encryption: CellarEncryption.withKey(aes256Gcm, wrappingKeyBytes),
);
await cellar.open();

// what dad watched is nobody's business: stored encrypted
await cellar.write('watch-history', historyBytes);
// you get the plain bytes back
final history = await cellar.read('watch-history');
```

- `wrappingKeyBytes` is 32 random bytes. Make them one time with `Random.secure()`, and keep them where the system keeps secrets, such as the Keychain or the Android Keystore.
- A password is not a wrapping key, and a hash of a password is not one either.
- If you lose the wrapping key, nobody can read the objects.

The format of an encrypted object is cellar's own, and [the seal format](docs/ARCHITECTURE.md#the-seal-format) describes every byte of it.

In a browser, encryption needs a page served over `https` (or `localhost`), because browsers offer their own encryption only there. `cellar_ciphers` also has a lowest Dart version of its own: see [its page](https://pub.dev/packages/cellar_ciphers).

#### Stream an encrypted object

```dart @example /test/doc_samples/run/readme.dart#stream_encrypted
const episode = 'episodes/planet-earth/s01e03';

// a download for the flight: in, and never the whole object in memory
await cellar.writeStream(episode, download);
// and out to the player, the same way
await cellar.readStream(episode).forEach(player.add);

// the plain size, as the store says it. this needs no wrapping key
final size = (await cellar.head(episode))!.size;

// dad fell asleep halfway, again. start there:
// only the chunks of this range are read
final part = await cellar.readRange(
  episode,
  start: size ~/ 2,
  length: 1000,
);
```

- `readRange` reads and decrypts only the chunks that hold the range. A player that jumps through a video needs only this call.
- `readStream` checks each chunk before it gives it to you. It knows only at the end whether the object was cut off: the stream then ends with an error.
- Use `read` for bytes that you must not use before all of them are checked.

**Play while it downloads.** An object can be read when its write has ended, not before. So store a long download in parts, each part an object of its own. The player reads a part as soon as it is stored:

```dart @example /test/doc_samples/run/readme.dart#play_while_downloading
var part = 0;
// the episode arrives in parts, for example 1 MB each
await for (final bytes in episodeInParts) {
  // the player can show this part as soon as it is stored
  await cellar.write('parts/planet-earth/s01e03/${part++}', bytes);
}
```

The [example](https://pub.dev/packages/cellar/example) runs this with a reader that starts before the download has ended.

#### Choose which buckets are encrypted

In a cellar with `encryption:`, every bucket holds only encrypted objects, unless its `encryptionMode` says something else:

```dart @example /test/doc_samples/run/readme.dart#encryption_modes
buckets: {
  // no mode named: required
  'library': BucketConfig(),
  // a poster is no secret
  'image_cache': BucketConfig(encryptionMode: EncryptionMode.onRequest),
},
```

| You want | Set | An unencrypted object that is already in the bucket |
|:---|:---|:---|
| every object encrypted, and nothing else accepted | `required` (the default) | A read throws `UnencryptedObjectError`. `head` and listings show it. |
| every write encrypted, unless it says `encrypt: false` | `byDefault` | is read |
| only the writes that say `encrypt: true` encrypted | `onRequest` | is read |
| nothing encrypted | `none` | is read |

Keep `required` where you can. cellar cannot tell an unencrypted object that you wrote from one that somebody else put there, so only a `required` bucket refuses both.

- To make a copy that is not encrypted, read the object and write it into a bucket that takes unencrypted objects.
- If you later open the store without `encryption:`, a read of an encrypted object throws `EncryptionKeyMissingError`.

#### Use more than one wrapping key

Your wrapping key does not encrypt your bytes itself. For every write, cellar makes a new random data key and encrypts the object with it. It stores the data key with the object, encrypted ("wrapped") under your wrapping key. So a change of the wrapping key does not encrypt your bytes again.

Give cellar the new wrapping key and the old ones:

```dart @example /test/doc_samples/run/readme.dart#wrapping_key_ring
encryption: CellarEncryption(
  cipher: aes256Gcm,
  wrappingKeys: WrappingKeys.ring(
    // this year's wrapping key, for every new object
    current: WrappingKey('2027', newKeyBytes),
    // last year's: it still unwraps the data keys that it wrapped
    retired: [WrappingKey('2026', oldKeyBytes)],
  ),
),
```

An object keeps its old wrapping key until you write, copy or move it. `head` and the listings say which wrapping key it has, in `info.seal`, and they need no wrapping key for that. So this loop finds the objects that still have the old wrapping key, and gives them the new one:

```dart @example /test/doc_samples/run/readme.dart#key_change
final unread = <String>[];
await for (final object in cellar.walk('', withInfo: true)) {
  final info = object.info;
  if (info == null) {
    // cellar could not read this record: keep the old wrapping key for it
    unread.add(object.key);
    continue;
  }
  if (info.seal?.wrappingKeyId == '2026') {
    // onto itself: the bytes stay as they are
    await cellar.copy(object.key, object.key);
  }
}
```

- Run the loop for each bucket, with a cellar that has no `keyPrefix`. If something else writes an object during its copy, the newer version stays.
- The loop puts into `unread` every object whose record cellar could not read. Such an object can still need the old wrapping key.
- Delete the old wrapping key only when the loop finds nothing more, `unread` is empty, and no other tab or process writes with it. A backup from before the change still needs it.

**After a leak, this loop is not enough.** It wraps the same data key again. So a person who had the old wrapping key and an old record of an object can still read that object, and can replace it if they can change the store. Read each object and write it again: a write makes a new data key.

#### Give each profile its own wrapping key

On a shared phone, one profile's PIN must not open another profile's downloads. With a `keyPrefix` for each profile, every storage key starts with its profile: `profile/dad/...`. cellar asks your `WrappingKeys` for each object's place, so each profile can have a wrapping key of its own:

```dart @example /test/doc_samples/run/profile_keys.dart
import 'package:cellar/cellar.dart';

/// Each profile's objects under that profile's own wrapping key. A profile
/// that is locked has no entry in [unlocked], so nobody reads or writes its
/// objects.
final class ProfileKeys implements WrappingKeys {
  ProfileKeys(this.unlocked);

  /// The wrapping keys of the profiles that are unlocked now, by profile.
  final Map<String, WrappingKey> unlocked;

  // the storage key 'profile/dad/episodes/...' belongs to dad
  WrappingKey? _of(ObjectPlace place) {
    final parts = place.key.split('/');
    if (parts.length < 3 || parts.first != 'profile') return null;
    return unlocked[parts[1]];
  }

  @override
  WrappingKey? current(ObjectPlace place) => _of(place);

  // the id comes from the stored record, which another person can change:
  // answer only the wrapping key of the profile that owns the place
  @override
  WrappingKey? withId(String id, ObjectPlace place) {
    final wrappingKey = _of(place);
    return wrappingKey?.id == id ? wrappingKey : null;
  }
}
```

Give it to the cellar: `CellarEncryption(cipher: aes256Gcm, wrappingKeys: ProfileKeys(unlocked))`.

- While a profile is locked, give it no entry. A call for one of its objects then throws `EncryptionKeyMissingError`, and the store stays as it was.
- A PIN is not a wrapping key. Keep each profile's wrapping key where the system keeps secrets, and let the PIN decide only whether your app fetches it.
- A person with the files still sees names, sizes and metadata. So a title in a storage key is visible. Use an id there, such as `episodes/4821/s01e03`, if a profile's titles are private.
- A copy or a move into another profile's place seals the object again, with a new data key. So a person with Dad's wrapping key cannot read or change Pip's copy.

Full contract: `WrappingKeys` in the [API reference](https://pub.dev/documentation/cellar/latest/).

#### What encryption protects

In a `required` bucket, a person who can read and change your stored files, but does not have the wrapping key:

- cannot read the bytes of an object
- cannot make a read return bytes that you did not write under that name

A chunk that was changed, moved or cut off fails its check. An object that was put under another storage key or into another bucket cannot be decrypted. This holds for a cellar that was given no `encryptorFormat`, and when no second store uses the same wrapping key.

#### What encryption does not protect

These limits matter when another person or program can read or change your stored files. Without the wrapping key, they can still:

| They can | So |
|:---|:---|
| see the names of buckets and objects, the content type, the metadata, the size and the time of every object | put nothing secret into the name of an object or into metadata |
| delete an object, or put back an older version of it | remember its `info.seal!.id` in a place that they cannot change, and compare it after a read without an error |
| change the content type or the metadata | do not decide what to do with an object by its content type alone |
| put an unencrypted object in the place of an encrypted one, in a bucket that is not `required` | keep `required` |

Comparing the `seal!.id` finds an older version only while nobody changes the store between your read and your `head`.

Three things stay yours:

- Back up and restore the whole folder of a bucket. The record of an object (on the filesystem, the `.meta.json` file beside it) holds its wrapped data key. Without it, nobody can read the bytes.
- Everybody who has the wrapping key can read and write every object that you use it for. Nothing says who wrote an object.
- A volume is not encrypted, also in a `required` bucket.

`materialize` writes decrypted bytes to a file: see [Give other code a file path or a URL](#give-other-code-a-file-path-or-a-url). The seal format has [more detail](docs/ARCHITECTURE.md#15-what-a-sealed-store-does-not-protect).

### Give other code a file path or a URL

Some code cannot take Dart bytes. It needs a file path or a URL: a native library, a plugin, a browser element with a `src`. Call `materialize` to get one.

```dart @example /test/doc_samples/web/materialize.dart#materialize
final handle = await cellar.materialize('episodes/planet-earth/s01e03');

switch (handle) {
  // a path on the filesystem
  case MaterializedFile(:final path):
    nativePlayer.open(path);
  // in a browser: a blob: URL
  case MaterializedUri(:final uri):
    videoElement.src = '$uri';
}

await handle.dispose();
```

- Always call `dispose()`. Do not use the path or the URL after it.
- cellar does not copy an object that is not encrypted. The path is a hard link to the stored file, or the path of an open file where the system refuses the link.
- If you write or delete the key later, the handle still reads the old bytes. `isSnapshot` is false on the rare filesystem where this does not hold.
- **For an encrypted object, cellar writes the decrypted bytes to a file on disk.** The file exists until you call `dispose()`. Pass `decrypt: false` to get the encrypted bytes.
- After a crash the file stays until your app opens the bucket again with its encryption.

### Give a database engine a place

A database engine, such as SQLite, opens its file and rewrites it in place. cellar never changes an object in place. So for an engine, cellar has a volume: a place in a bucket, with a key. cellar never reads what the engine keeps in it.

```dart @example /test/doc_samples/volume_switch.dart
import 'package:cellar/cellar.dart';

import 'indexed_db_form.dart';
import 'native_form.dart';
import 'opfs_form.dart';

/// The one place in an app that asks for the form of a volume: it opens the
/// engine that fits. A newer version can add a form, so the last line refuses
/// any form the app does not know.
Future<Object> openProfile(Cellar cellar) async {
  final volume = await cellar.volumes.create('profiles/ada');
  if (volume is VolumeDirectory) return openNativeDatabase(volume);
  if (volume is VolumeIndexedDb) return openIndexedDbDatabase(volume);
  if (volume is VolumeOpfsDirectory) return OpfsDatabase.open(volume);
  throw UnsupportedError('no engine of this app opens $volume');
}
```

| Your engine | cellar gives it | You get a |
|:---|:---|:---|
| opens files in a folder, on a phone, a desktop or a server | the path of a folder | `VolumeDirectory` |
| keeps its pages in IndexedDB, in a browser (drift does this) | the name of a database | `VolumeIndexedDb` |
| opens files in a worker of your own, in a browser | a folder of the origin private file system | `VolumeOpfsDirectory` |

- Close every engine on a volume before you move, delete or copy it. cellar does not coordinate with an engine that has the volume's files open.
- Ask `create` for the path each time, and do not keep it across a move.
- A volume is not an object. Listings, limits and the encryption of the bucket do not apply to it.
- A bucket in the cache folder (`purgeable: true`) cannot have a volume.

The three functions that the sample calls are compiled, with drift and `package:sqlite3`:

- [`native_form.dart`](test/doc_samples/native_form.dart)
- [`indexed_db_form.dart`](test/doc_samples/indexed_db_form.dart)
- [`opfs_form.dart`](test/doc_samples/opfs_form.dart), and [its worker](test/doc_samples/web/opfs_worker.dart)

Full contract: `Volumes` in the [API reference](https://pub.dev/documentation/cellar/latest/).

### Choose the folder of each bucket

Create a `FileSystemBackend` for each bucket, with the folder that you want. Give the backends to `Cellar.withBackends`.

```dart @example /test/doc_samples/folder_per_bucket.dart#folder_per_bucket
import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';

final backends = {
  'exports': FileSystemBackend('/var/lib/my_service/data/exports'),
};
final cellar = Cellar.withBackends(backends, defaultBucket: 'exports');
await cellar.open();

// ... use the cellar ...

await cellar.dispose();
for (final backend in backends.values) {
  // you built it, so you close it
  await backend.dispose();
}
```

You close what you built. cellar closes what it built.

---

## On the web

cellar does these things by itself:

- It keeps your data in IndexedDB. You set up nothing to store and read.
- It coordinates the tabs of your app, so two tabs can use one store.
- It upgrades the store when a newer version of your app opens it.

Only your app can do two things.

**1. Open the store behind your first screen.** If an older version of your app holds the store in another tab, `open()` waits for that tab, and then throws `StoreHeldError`. `heldStoreWait` sets how long it waits. This sample waits until the other tab closes, and opens then:

```dart @example /test/doc_samples/web/old_tab.dart
import 'dart:async';

import 'package:cellar/cellar.dart';

final cellar = Cellar(name: 'app');

void main() {
  // show the first screen first. the store opens behind it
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

If `storeAccess` becomes `StoreAccess.supersededByNewerBuild`, this tab is the old one. Reload the page.

**2. Ask the browser to keep your data.** Call `requestPersistence()` when the user saves something important. See [Know what the system may delete](#know-what-the-system-may-delete).

Two things about your host: serve the app over https, and let the browser check `index.html` on every load, as [Flutter's web FAQ](https://docs.flutter.dev/platform-integration/web/faq) shows. Tabs coordinate only over https or on localhost.

---

## Use your own storage

You can store objects in a place that cellar does not know, such as a cloud store or a database. Write one class that implements `StorageBackend`, and give it to `Cellar.withBackends`. cellar gives you the tests that its own backends pass:

```dart @example /test/doc_samples/run/conformance.dart#conformance
import 'package:cellar/testing.dart';

Future<void> main() async {
  final report = await StorageBackendConformance(
    create: (_) => MyBackend(),
  ).run();
  if (!report.passed) throw StateError(report.toString());
}
```

`create` receives the name of the bucket that the backend is for. A backend without encryption can ignore the name.

- Start with the libraries `backend` and `testing` in the [API reference](https://pub.dev/documentation/cellar/latest/). They have every argument and every test suite.
- A newer version of cellar can add checks to these tests. So a class of yours that passed can fail until it keeps the new promise.
- To use a cipher of your own, implement `SealCipher`. Its tests are `SealCipherConformance`.

---

## When something fails

A failure of the store at run time is a `StorageError`. Catch the errors that you can handle, and catch `StorageError` for the others.

```dart @example /test/doc_samples/run/readme.dart#errors
try {
  await cellar.write('posters/spirited-away', bytes);
} on StorageFullError {
  // there is no space. nothing was written. tell the user
} on StorageError catch (e) {
  print('storage failed: ${e.message}');
}

try {
  await cellar.read('posters/spirited-away');
} on ObjectNotFoundError catch (e) {
  print('no object at ${e.key}');
}
```

A mistake in your code is not a `StorageError`. It throws `ArgumentError`, `StateError` or `CapabilityMissingError` before cellar changes anything. Correct the call. Do not catch it.

| Error | It means |
|:---|:---|
| `ObjectNotFoundError` | The key has no object. |
| `InvalidKeyError` | The key breaks a [key rule](#keys). |
| `KeyTooLongError` | The call creates a key of more than 320 characters, or a path that the system refuses as too long. Nothing was written. |
| `KeyConflictError` | The key is already a folder of objects, or is under a key that is an object. Or a volume goes to a key that has a volume. Nothing was written. |
| `PreconditionFailedError` | An `ifAbsent` or `ifMatch` condition was false, and nothing was changed. Or another writer changed the source during a `copy` or a `move`. |
| `WriteError` | The write failed, for example no permission, or a device error. |
| `StorageFullError` | A `WriteError`: the disk or the browser's quota is full, at a write or when the store opens. Nothing was written. |
| `WriteBusyError` | A `WriteError`: another writer is at work on the key. Nothing was written, and the store is whole. Try again later. |
| `ReadError` | cellar could not read the store. A missing key is never this error. |
| `CorruptedObjectError` | The object is damaged, its bytes do not match their checksum, or an encrypted object was cut. Write the key again to replace the object, or delete it. |
| `CorruptedRecordError` | A record that cellar keeps about an object, the store or a volume is damaged, and cellar cannot build it again. |
| `EncryptionKeyMissingError` | The object is encrypted, or the write encrypts it, and your app gave no wrapping key for it. |
| `EncryptionKeyRejectedError` | The wrapping key does not decrypt the object: it is another wrapping key, the record was changed, or the object is from another storage key or bucket. |
| `UnencryptedObjectError` | An unencrypted object is in a bucket that holds only encrypted ones. |
| `UnsupportedEncryptionError` | The object is encrypted in a way that this cellar was not set up for. `reason` says what is missing. |
| `ChunkVerificationError` | A chunk of an encrypted object was changed. `chunkIndex` says which chunk. |
| `InvalidHeaderError` | cellar cannot read the header of an encrypted object. |
| `VolumeInUseError` | The system refused to move or delete the volume, because a file of it is open. Or a file of the volume changed during a copy. Nothing was changed. |
| `StoreOpenError` | The system or the browser refused to open the store. |
| `StoreHeldError` | An older version of your app in another tab has the store, and the wait ended. |
| `IncompatibleStoreError` | A newer cellar wrote this store, and this one cannot use it or can only read it. Nothing was changed. |
| `LifecycleStopTimeoutError` | `dispose()` waited for a lifecycle check, and the check did not stop. |

- `StorageError` is not sealed, and a newer version of cellar can add an error type under it. A `switch` over it needs a `default` case.
- Never read the text of an error or of a notice in your code. A newer version can change the words.
- A key that breaks a key rule is a `StorageError`, because keys often come from data. A metadata name that cellar does not accept, and a bucket that does not exist, are an `ArgumentError`.
- One `CapabilityMissingError` depends on your data: a copy or a move of an encrypted object into a bucket without encryption. Catch it there.
- A `copyPrefix`, `movePrefix` or `moveBucket` can meet that error after it carried other objects.
- When another writer changed the source during a `copy` or a `move`, the older version can be at the destination.

---

## What you can rely on

| If this happens | You get |
|:---|:---|
| Your app crashes during a write | The old object or the new one, complete. You never get half an object. |
| The stream of a `writeStream` fails | The old object, unchanged. |
| The power fails | Every object is complete. The last writes before the failure can be lost. |
| Two writes reach one key at the same time | One of them, complete: the one that commits last. |
| Two isolates, processes or tabs use one store | cellar coordinates them with locks. |
| A key is replaced or deleted while you read it | Your read gives you one complete version or an error, never a mix of two versions. |
| You write, read or list a lot of data while your app draws | cellar pauses again and again while it works, so your app can draw in between. You need no isolate of your own for it. |
| You install a newer version of cellar | Every key, every byte and every metadata entry is as you wrote it. |
| An older build of your app opens a store that a newer build has used | It uses the store, or it tells your app that it cannot: the call throws `IncompatibleStoreError`. It never fails silently, and nothing is lost. |
| Somebody reads or changes your stored files, and has no wrapping key | In a `required` bucket they cannot read an object, or make a read return bytes that you did not write under that name. [Its condition and its limits](#what-encryption-protects). |

- To lose no finished write in a power failure, set `durability: Durability.strict` in the `BucketConfig`. Each write then costs more. In a browser this is a request, and the browser can ignore it.
- cellar cannot pause inside one step of the system or of a cipher. `read` holds the whole object in memory, so use `readStream` for a very large one.
- On a filesystem without a journal or a write barrier (FAT, exFAT, a network share), a power failure can damage an object, with either `durability`.
- cellar cannot coordinate on a network filesystem that has no file locks. It tells your `onNotice` function once. Let only one process use such a store.
- With a Dart version before 3.15, a debug run can crash, in rare cases, when the program ends while another isolate writes to a store on the filesystem. From the source of Flutter's tool, a hot restart can do the same. The cause is [a defect in the Dart VM](https://github.com/dart-lang/sdk/issues/64897), and the beta of Dart 3.15 has the fix. Our tests of compiled programs never crashed, but the author of that issue reports the crash from a released app that quits.

From one version of cellar to the next:

- An upgrade from an older major version has exceptions, and the [migration guide](docs/MIGRATION.md#keys) lists them.
- The row about an older build is true inside one major version. Do not go back to an older major version: the [migration guide](docs/MIGRATION.md) says why.
- Inside one major version, nothing public is deleted or renamed. A name that will go is marked as deprecated first, and stays until the next major version.
- Inside one major version, no interface that you implement gets a new member, and no function that you pass gets a new parameter.

---

## Where it runs

cellar runs on Android, iOS, macOS, Windows and Linux, and in the browsers below.

<!-- support:begin readme -->
| Target | Architectures | Oldest | Newest |
|---|---|---|---|
| Android | x64, Arm32, Arm64 | 7.0, API 24 (2016) | 17, API 37 (2026) |
| iOS | Arm64 | 15 (2021) | 27 (2026) |
| macOS | Arm64 | Monterey 12 (2021) | Golden Gate 27 (2026) |
| macOS | x64 | Monterey 12 (2021) | Tahoe 26 (2025) |
| Windows | x64, Arm64 | 10 (2015) | 11 (2021) |
| Linux | x64 | glibc 2.28 (2018): Debian 10, RHEL 8, Ubuntu 20.04 | newest |
| Linux, with Dart 3.13 | Arm64 | glibc 2.28 (2018): Debian 10, RHEL 8, Ubuntu 20.04 | newest |
| Linux, with Dart 3.14 and newer | Arm64 | glibc 2.34 (2021): Debian 12, RHEL 9, Ubuntu 22.04 | newest |
| Chrome | JavaScript | 92 (2021) | newest |
| Chrome on Android | JavaScript | 109 (2023) | newest |
| Firefox | JavaScript | 111 (2023) | newest |
| Safari | JavaScript | 15.4 (2022) | newest |
| Safari on iPhone and iPad | JavaScript | 15.4 (2022) | newest |
| Edge | JavaScript | 92 (2021) | newest |
| Opera | JavaScript | 78 (2021) | newest |
| Samsung Internet | JavaScript | 21.0 (2023) | newest |
| Android WebView | JavaScript | 109 (2023) | newest |

Every cell, its verdict and its command: [docs/SUPPORT.md](https://github.com/whuppi/cellar/blob/v0.0.0/docs/SUPPORT.md)
<!-- support:end readme -->

- The Linux rows are what the Dart SDK needs. cellar adds nothing to that. An app made with Flutter follows [Flutter's list](https://docs.flutter.dev/reference/supported-platforms) instead.
- On Android and iOS, use [`cellar_flutter`](https://github.com/whuppi/cellar_flutter): only the app itself can ask Android for its folders.
- The floor of a platform can rise in a newer version of cellar, when Flutter, Dart or the maker of a browser ends its support. The changelog names it. Your stores do not change.

---

## What to use beside cellar

cellar stores your files and bytes under keys, and never reads what is inside them. For these jobs, use another package beside it:

| You need | Use |
|:---|:---|
| to search or sort your data | a database such as [`drift`](https://pub.dev/packages/drift). Keep the keys of your objects in it |
| to store small settings | [`shared_preferences`](https://pub.dev/packages/shared_preferences) |
| to let the user pick, save or share files | [`device_io`](https://pub.dev/packages/device_io) |
| to have the same data on several devices | your own sync above cellar, or [your own storage](#use-your-own-storage) on a server |

Do you need something else? [Open an issue](https://github.com/whuppi/cellar/issues).

---

## Docs

| You want to | Read |
|:---|:---|
| look up a call or a class | [API reference](https://pub.dev/documentation/cellar/latest/) |
| see the main features run | [Example](https://pub.dev/packages/cellar/example) |
| upgrade from an older version | [Migration](docs/MIGRATION.md) |
| check your system or your browser | [Support](docs/SUPPORT.md) |
| know what is planned, and what cellar will not do | [Capabilities](docs/CAPABILITY_ROADMAP.md) |
| understand how cellar works inside | [Architecture](docs/ARCHITECTURE.md) |
| work on cellar | [Contributing](CONTRIBUTING.md) |

---

## License

MIT. See [LICENSE](LICENSE).

