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

cellar stores bytes under a key: images, audio, video, documents, downloads, model files, caches. On a phone, a desktop or a server the bytes are files. In a browser they are in IndexedDB. Your code for objects is the same on every platform. cellar is pure Dart: no Flutter SDK and no plugins.

> **Building a Flutter app?** Use [`cellar_flutter`](https://github.com/whuppi/cellar_flutter). Its `openCellar()` finds the folders of your app and gives you this whole API. Everything on this page applies to it.

> **Upgrading from an older version?** Read the [migration guide](docs/MIGRATION.md) first. It shows each change with the code before and after. cellar opens the data that older versions stored.

> like it? a [⭐ star](https://github.com/whuppi/cellar) or [👍 like](https://pub.dev/packages/cellar) is the entire marketing budget. [Bugs & features →](https://github.com/whuppi/cellar/issues)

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

cellar is not a database, not a store for small settings and not a file picker. [Not in the box](#not-in-the-box) says what to use for those.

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
  - [Store somewhere else](#store-somewhere-else)
- [What you can rely on](#what-you-can-rely-on)
- [On the web](#on-the-web)
- [When something fails](#when-something-fails)
- [Where it runs](#where-it-runs)
- [Not in the box](#not-in-the-box)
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

```dart
import 'package:cellar/cellar.dart';

final cellar = Cellar(
  name: 'my_tool',
  roots: StorageRoots(
    persistent: '/var/lib/my_tool',   // for data that must stay
    purgeable: '/var/cache/my_tool',  // for data that the system may delete
  ),
);
await cellar.open();

await cellar.write('photos/sunset', imageBytes, contentType: 'image/png');
final bytes = await cellar.read('photos/sunset');
final exists = await cellar.exists('photos/sunset');
await cellar.delete('photos/sunset');

await cellar.dispose(); // when your program ends
```

Call `open()` before any other call. A call before `open()` or after `dispose()` throws `StateError`.

<details>
<summary><b>What <code>open()</code> and <code>dispose()</code> do</b></summary>

<br>

| Step | Call | What happens |
|:---|:---|:---|
| Construct | `Cellar(...)` | Checks your configuration. Reads and writes nothing. |
| Open | `await cellar.open()` | Clears the scratch buckets, starts the lifecycle timer. The first write of a bucket creates its folder. |
| Use | `write`, `read`, `list`, ... | Every call is asynchronous. |
| Dispose | `await cellar.dispose()` | Stops the timer, waits for a lifecycle check that is running, and closes what cellar built. Await your own calls first: in a browser, `dispose()` does not wait for them. |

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
<summary><b>Every key rule, and the error for each</b></summary>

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

```dart
final cellar = Cellar(
  name: 'my_app',
  roots: myRoots,
  buckets: {
    'main': BucketConfig(),                                          // stays, and is backed up
    'image_cache': BucketConfig(
      lifecycle: Lifecycle.cache(maxBytes: 100 * 1024 * 1024),       // at most 100 MB
      excludeFromBackup: true,                                       // not in the system's backup
    ),
    'previews': BucketConfig(lifecycle: Lifecycle.scratch()), // cleared at every open()
  },
  defaultBucket: 'main',
);
await cellar.open();

await cellar.write('messages/abc', bytes);                           // the default bucket
await cellar.write('thumb/abc', smallBytes, bucket: 'image_cache');
```

You can add `bucket:` to every call that takes a key.

### One prefix per user

Set `keyPrefix` to keep the data of each user separate. cellar adds it to every key that you give, and returns keys without it.

```dart
final cellar = Cellar(name: 'my_app', roots: myRoots, keyPrefix: 'user/$uid');

await cellar.write('photos/cat', bytes);   // stored at user/<uid>/photos/cat
final all = await cellar.list('');         // you get the key photos/cat
```

| You want to separate | Use | Example |
|:---|:---|:---|
| kinds of data with different rules | buckets | `main`, `image_cache` |
| the data of each user | `keyPrefix` | `user/$uid` |

One cellar has one `keyPrefix`. For two users at the same time, open two cellars.

---

## Usage

The samples use an open `cellar`. The [API reference](https://pub.dev/documentation/cellar/latest/) has the full contract of every call.

### Write

```dart
await cellar.write(
  'docs/report',
  bytes,
  contentType: 'application/pdf',
  metadata: {'source': 'export', 'v': '2'},
);

// From a stream: a download, a recording, a large file.
await cellar.writeStream(
  'models/llama-7b.gguf',
  downloadStream,
  onProgress: (written, total) => updateBar(written),
);

// Change the metadata only. The bytes and the content type stay.
await cellar.patchMetadata('docs/report', set: {'v': '3'}, remove: ['source']);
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

### Read

```dart
final bytes = await cellar.read('docs/report');

await for (final chunk in cellar.readStream('models/llama-7b.gguf')) { /* ... */ }

// One range of bytes, for example to seek in audio.
final slice = await cellar.readRange('audio/song.mp3', start: 44100, length: 8192);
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

```dart
final info = await cellar.head('docs/report');   // null when there is no object
print('${info?.size} bytes, ${info?.contentType}, ${info?.metadata}');

// Everything under a prefix, sorted by key.
final infos = await cellar.list('docs/');

// A large bucket: one object at a time.
await for (final entry in cellar.walk('docs/', withInfo: true)) {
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

```dart
await cellar.delete('docs/report');       // a missing key is not an error
await cellar.deletePrefix('docs/');       // every object under the prefix
await cellar.clearBucket('image_cache');  // the whole bucket
```

<!-- needs:begin delete -->
| I want to | Use | Good to know |
|:---|:---|:---|
| delete one object | `delete` | A missing key is not an error. |
| delete everything under a prefix | `deletePrefix` | Objects only: volumes stay. Only the data of this `keyPrefix`. |
| clear a whole bucket | `clearBucket` | Objects and volumes, for every `keyPrefix`. |
<!-- needs:end delete -->

### Copy and move

```dart
await cellar.copy('docs/report', 'docs/report_backup');
await cellar.move('docs/draft', 'docs/final');                        // a rename
await cellar.move('docs/final', 'docs/final', toBucket: 'archive');   // into another bucket
await cellar.movePrefix('inbox/', 'done/');                           // every object under a prefix
await cellar.copy('docs/a', 'docs/b', ifAbsent: true);                // never replaces an object
```

- A move inside one bucket on the filesystem is a rename. No bytes are copied, unless you pass `ifAbsent: true`.
- A move into another bucket copies the object and then deletes the source.
- With `ifAbsent: true`, cellar never replaces an object. It throws `PreconditionFailedError`.
- An encrypted object stays encrypted when you copy or move it. The other bucket encrypts it again. If that bucket has no encryption, the call throws `CapabilityMissingError`, and cellar stores nothing.
- You also have `copyPrefix` and `moveBucket`.

### Know when something changes

Listen to `cellar.changes`. You get an event after this `Cellar` object stored a change.

```dart
Stream<Uint8List> avatarOf(String userId) async* {
  final key = 'avatars/$userId';
  yield await cellar.read(key);
  await for (final change in cellar.changes) {
    if (change.touches(key, bucket: cellar.defaultBucket)) yield await cellar.read(key);
  }
}
```

- `KeyChanged` is for one key: a write, a delete, a copy onto it, an eviction.
- `PrefixChanged` is for everything under a prefix: `deletePrefix`, `clearBucket`, `copyPrefix`, `movePrefix`, `moveBucket`.
- `changes` reports only what this `Cellar` object did. To see the changes of another tab or process, compare etags.

### Write only if nobody else did

Every object has an `etag`. The etag changes with every write. Use it to write only if nobody else changed the object since you read it.

```dart
// Read, change, write back. Start again if another writer was faster.
while (true) {
  final info = await cellar.head('counter');
  final value = info == null ? 0 : int.parse(utf8.decode(await cellar.read('counter')));
  try {
    await cellar.write(
      'counter',
      Uint8List.fromList(utf8.encode('${value + 1}')),
      ifMatch: info?.etag,      // only if the object still has this etag
      ifAbsent: info == null,   // only if there is still no object
    );
    break;
  } on PreconditionFailedError {
    // Another writer changed the object first. Nothing was written.
  }
}
```

- `ifAbsent: true` writes only when the key has no object.
- If the condition is false, the call throws `PreconditionFailedError` and the object does not change.
- cellar checks the condition inside the commit. So the check is correct when other isolates, processes or tabs write too.
- `delete`, `replaceMetadata` and `patchMetadata` take `ifMatch` too.

#### Change several objects as one step

cellar changes one object at a time. To change a set, write the new objects under new keys. Then change one small object that names the set. Readers read the small object first, so they see the old set or the new set, never a mix.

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
// Afterwards, delete the objects of the old set.
```

### Keep a bucket within limits

Give a bucket a size limit or an age limit. cellar checks the bucket on a timer and evicts (deletes) what is over the limit.

```dart
final buckets = {
  // At most 100 MB. cellar evicts the oldest objects first.
  'image_cache': BucketConfig(
    lifecycle: Lifecycle.cache(maxBytes: 100 * 1024 * 1024),
  ),
  // cellar evicts objects that are older than 30 days.
  'downloads': BucketConfig(
    lifecycle: Lifecycle(maxAge: Duration(days: 30)),
  ),
  // Cleared at every open().
  'scratch': BucketConfig(lifecycle: Lifecycle.scratch()),
};
```

- Between two checks a bucket can be over its limit.
- Call `runLifecycle()` to check now. Call `shrinkTo(bytes)` to make a bucket smaller now.

<details>
<summary><b>Every setting of <code>Lifecycle</code></b></summary>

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
| start with an empty bucket at every `open()`, also when another tab or process has it open | `Lifecycle.scratch()` |
| put the bucket in the cache folder, which the system may delete | `purgeable: true`. `Lifecycle.cache` sets it |

If an eviction fails, cellar calls the `onLifecycleError` function that you gave to `Cellar`, with the bucket, the key and the error, and continues.

</details>

**`maxAge` and the clock.** `maxAge` deletes data, and the clock of a device can be wrong. So cellar never deletes by age after only one reading of the clock. If you have a better clock, for example the time from your server, give it as `trustedNow`. cellar then uses only that time for age. Each object keeps a stamp of the time of its write. A stamp written while the cellar had no `trustedNow` is believed as it is.

A size limit always holds, but the order needs dates too. If the clock of the device is set back between two answers of your `trustedNow`, an object written in between can look older than it is until a check gives it a date. Such an object can then be deleted for `maxBytes` before an older one.

```dart
final cellar = Cellar(
  name: 'my_app',
  roots: myRoots,
  trustedNow: () async => myServerTime(), // a DateTime, or null if you have none now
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

```dart
// persistent, bestEffort or unknown.
final state = await cellar.persistence(bucket: 'main');

if (state == StoragePersistence.bestEffort) {
  // If the browser refuses, you get bestEffort again. It is not an error.
  await cellar.requestPersistence();
}
```

cellar never asks for the grant by itself. Ask when the user saves something important, inside a click or a tap.

### Check for damage

A disk can return other bytes than you stored. Turn on a checksum for a bucket, and cellar can find such an object.

```dart
final cellar = Cellar(
  name: 'my_app',
  roots: myRoots,
  buckets: {
    'default': const BucketConfig(checksum: true, verifyReads: true),
  },
);

final outcome = await cellar.verify('docs/a.pdf');
// VerifyOutcome.verified, or VerifyOutcome.noChecksum if the object has none.
// If the bytes are damaged, verify throws CorruptedObjectError.
```

- `checksum: true` stores a checksum with every object that you write from now on.
- `verifyReads: true` checks every `read` and every `readStream`. It does not check `readRange` and `materialize`.
- A checksum finds damage. It does not protect you from a person who changes the bytes.

### Encrypt

cellar encrypts every object with a cipher and a wrapping key that your app gives it. The package [`cellar_ciphers`](https://pub.dev/packages/cellar_ciphers) has the cipher, AES-256-GCM. It needs Dart 3.13.3 or newer (Flutter 3.47.3). On the web the browser does the work, on a page from `https` or `localhost`. Everywhere else a native library does it.

```dart
import 'package:cellar/cellar.dart';
import 'package:cellar_ciphers/cellar_ciphers.dart';

final cellar = Cellar(
  name: 'my_app',
  roots: myRoots,
  encryption: CellarEncryption.withKey(aes256Gcm, wrappingKeyBytes),
);
await cellar.open();

await cellar.write('diary/today', entryBytes);   // stored encrypted
final entry = await cellar.read('diary/today');  // the plain bytes
```

`wrappingKeyBytes` is 32 random bytes. Make them one time with `Random.secure()`, and keep them where the system keeps secrets, such as the Keychain or the Android Keystore. A password is not a wrapping key, and a hash of a password is not one either. If you lose the wrapping key, nobody can read the objects.

It is called a wrapping key because it does not encrypt your bytes itself. For every write, cellar makes a new random key, the data key, and encrypts the object with it. Then it stores the data key beside the object, encrypted ("wrapped") under your wrapping key.

cellar owns the format of an encrypted object, and [the seal format](docs/ARCHITECTURE.md#the-seal-format) describes every byte of it. No professional cryptographer has reviewed this format.

> **Did your app encrypt with cellar 1.0.0?** Read [Encryptors](docs/MIGRATION.md#encryptors) in the migration guide before you update.

#### Stream an encrypted object

An encrypted object is a row of chunks, and each chunk is encrypted and checked by itself. So a large object never has to be in memory, and any part of it can be read alone.

```dart
await cellar.writeStream('videos/trip', download);           // never the whole object in memory
await cellar.readStream('videos/trip').forEach(player.add);  // the same on the way back

final size = (await cellar.head('videos/trip'))!.size;       // the plain size; this needs no wrapping key
final part = await cellar.readRange('videos/trip', start: size ~/ 2, length: 1000);
```

- `readRange` asks the store for the record of the object and for the chunks that hold the range, and for nothing else. A range inside one chunk costs one chunk, in an object of any size. A player that jumps through a video needs only this call.
- A chunk holds 64 KiB of your bytes. `CellarEncryption(chunkSize:)` takes a power of two from 4 KiB to 16 MiB. The size is stored with each object, so a change of it does not touch the objects that you have.
- `readStream` gives you each chunk after its check. It learns only at the end that the object is complete. If somebody cut the object, the stream gives you a true beginning and then ends with an error. A `readRange` that does not reach the end still gives you its part. Use `read` for bytes that you must not use before all of them are there.

**How fast it is.** We measured `aes256Gcm` on one machine, an Apple M4 Pro, with Chrome as the browser:

| Your app runs | cellar encrypts |
|:---|:---|
| natively | about 2,000 MB/s |
| in a browser, compiled to JavaScript | about 2,000 MB/s |
| in a browser, compiled to WebAssembly, with bytes that the browser made, such as a download | about 2,000 MB/s |
| in a browser, compiled to WebAssembly, with bytes in a list that Dart made | 560 MB/s |

The last row is slower because Dart first copies such a list to JavaScript. In WebAssembly, decrypted bytes come back in a list that the browser made. To read that list byte by byte in Dart takes about two to three times as long as to read a list that Dart made.

**Play while it downloads.** An object can be read when its write has ended, not before. So store a long download in parts, each part an object of its own. The player reads a part as soon as it is stored:

```dart
var index = 0;
await for (final bytes in downloadInParts) {            // for example 1 MB each
  await cellar.write('videos/trip/${index++}', bytes);  // the player can read this part now
}
```

The [example](https://pub.dev/packages/cellar/example) runs this with a reader that starts before the download has ended.

#### Choose what a bucket holds

In a cellar with `encryption:`, every bucket holds only encrypted objects, unless its `encryptionMode` says something else:

```dart
buckets: {
  'main': BucketConfig(),                                                    // required
  'thumbnails': BucketConfig(encryptionMode: EncryptionMode.onRequest),
},
```

| `encryptionMode` | A write | A plain object in the bucket |
|:---|:---|:---|
| `required` (the default) | is encrypted. With `encrypt: false` it throws `ArgumentError`. | A read throws `UnencryptedObjectError`. `head` and listings show it. |
| `byDefault` | is encrypted, unless you pass `encrypt: false` | is read |
| `onRequest` | is plain, unless you pass `encrypt: true` | is read |
| `none` | is plain. With `encrypt: true` it throws `CapabilityMissingError`. | is read |

`Cellar.withBackends` takes the modes as a map: `encryptionModes: {'thumbnails': EncryptionMode.onRequest}`. A bucket that you do not name is `required`.

Keep `required` where you can. cellar cannot tell a plain object that you wrote from one that somebody else put there, so only a `required` bucket refuses both.

#### Use more than one wrapping key

To change the wrapping key, give cellar the new one and the old ones:

```dart
encryption: CellarEncryption(
  suite: aes256Gcm,
  wrappingKeys: WrappingKeys.ring(
    current: WrappingKey('2027', newKeyBytes),    // every new object
    retired: [WrappingKey('2026', oldKeyBytes)],  // unwraps the data keys that it wrapped
  ),
),
```

An object keeps its old wrapping key until you write, copy or move it. `head` and the listings say which wrapping key it has, in `info.seal`, and they need no wrapping key for that. So this loop finds the objects that still have the old wrapping key, and gives them the new one:

```dart
await for (final object in cellar.walk('', withInfo: true)) {
  if (object.info?.seal?.wrappingKeyId == '2026') {
    await cellar.copy(object.key, object.key);  // onto itself: the bytes stay as they are
  }
}
```

- On the stores that cellar brings, this copy changes only the record of the object, however large the object is. Its bytes are not read or written, and it keeps its times and its age. A store of your own that cannot change a record alone writes the stored bytes again, still encrypted, and the object starts a new age.
- Use `copy` here: a move onto the same storage key leaves the object with its old wrapping key.
- If something else writes the object during the copy, the newer version stays. A store of your own whose `capabilities.conditions` is false cannot promise that. Let nothing else write to such a store while the loop runs.
- Run it for each bucket, with a cellar that has no `keyPrefix`. When it finds nothing more, and no other device or tab writes with the old wrapping key, you can delete that wrapping key. A backup from before the change still needs it.
- A person who has the old wrapping key and an old copy of your files can still read that copy.

For one wrapping key for each user, or for a wrapping key that you can lock, implement `WrappingKeys`. cellar asks it at every write and every read. Answer null while the wrapping key is locked: the call then throws `EncryptionKeyMissingError`, and your store stays as it was. `withId` gets the id of a wrapping key from the stored object, and another person can have changed that id. So answer a wrapping key only if it can be used for that bucket and that storage key.

- An encrypted object stays encrypted when you copy or move it. A move inside one bucket on the filesystem is a rename here too: cellar only wraps the object's data key again, for the new storage key.
- To make a copy that is not encrypted, read the object and write it into a bucket that takes plain objects.
- After a cellar with encryption has used a bucket, a cellar without encryption throws `EncryptionKeyMissingError` for its encrypted objects. The same is true of a bucket with `EncryptionMode.none`. A mark in the store says that the bucket was encrypted. In a store that never had this mark, for example one into which somebody copied the files of an encrypted object, a read without encryption gives you the encrypted bytes.
- To use another cipher, implement `CipherSuite` and give it an id from 128 to 255. Test it with `CipherSuiteConformance` from `package:cellar/testing.dart`. cellar also tests each cipher when it opens, and throws `StateError` for one that fails.

#### What encryption protects

In a `required` bucket, a person who can read and change your stored files, but does not have the wrapping key:

- cannot read the bytes of an object
- cannot make a read return bytes that you did not write under that name. A chunk that was changed, moved or cut off fails its check. An object that was put under another storage key or into another bucket cannot be decrypted.

#### What encryption does not protect

These limits matter when another person or program can read or change your stored files.

**They can see:**

- the names of buckets and objects, the content type, the metadata, and the exact size of every object
- how many objects there are, when each one changed, and the id of the wrapping key that each one uses
- in every bucket that keeps a state record (one with `maxAge`, `enforceOnWrite` or `EvictionOrder.unreadFirst`): about how many bytes and objects it holds, and when cellar last worked on it
- in an `unreadFirst` bucket, which objects your app probably read lately. An `oldestFirst` bucket keeps no such marks.

**They can do this, and no read fails:**

- delete an object, or put back an older version of it with its record. To notice an older version, remember its `info.seal!.id` in a place that the other person cannot change. Every write gives a new one. `head` only repeats what the record says, so trust the id only for an object that you then read without an error.
- make `head` and the listings show a wrong size. A read that reaches the end of the object finds it.
- change the content type or the metadata. Do not decide what to do with an object by its content type alone.
- in a bucket that is not `required`: put a plain object in the place of an encrypted one.

**What can be lost:**

- The bytes of an object and its record belong together. The record holds the wrapped data key, so without it nobody can read the bytes. On the filesystem the record is the `.meta.json` file beside the object. Back up and restore the whole folder.
- In a bucket that is not `required`, an encrypted object whose record lost that entry looks like a plain object. A read then gives you the encrypted bytes, with no error.

**On the device itself:**

- Your wrapping key is in the memory of your app while your app gives it to cellar. When cellar has finished with an encryption key it calls `dispose`, which frees only what the platform lets it free. `aes256Gcm` cannot overwrite an encryption key, so its bytes stay in memory until the system uses that memory again.
- Everybody who has the wrapping key can read and write every object that you use it for. Nothing says who wrote an object.
- `materialize` writes the decrypted bytes of an object to a file, until you call `dispose()`. After a crash the file stays until your app opens the bucket again. `Cellar(name:)` keeps these files in your `purgeable` folder, outside the bucket, and on iOS and macOS it marks them to be left out of a backup. With `Cellar.withBackends`, give your `EncryptedBackend` a `plaintextStore`: a `FileSystemBackend` in a cache folder, with `excludeFromBackup: true`. Without one, the files are in the bucket's own folder, and a backup of that folder can hold them.

### Give other code a file path or a URL

Some code cannot take Dart bytes. It needs a file path or a URL: a native library, a plugin, a browser element with a `src`. Call `materialize` to get one.

```dart
final handle = await cellar.materialize('models/llama-7b.gguf');

switch (handle) {
  case MaterializedFile(:final path):   // a path on the filesystem
    nativeLib.loadModel(path);
  case MaterializedUri(:final uri):     // in a browser: a blob: URL
    audioElement.src = '$uri';
}

await handle.dispose();
```

- Always call `dispose()`. Do not use the path or the URL after it.
- cellar does not copy an object that is not encrypted. The path is a hard link to the stored file. Where Android or Linux refuses the link, it is the path of an open file under `/proc`.
- If you write or delete the key later, the handle still reads the old bytes. `isSnapshot` is false on the rare filesystem where this does not hold.
- **For an encrypted object, cellar writes the decrypted bytes to a file on disk.** The file exists until you call `dispose()`. Pass `decrypt: false` to get the encrypted bytes.

### Give a database engine a place

A database engine, such as SQLite, opens its file and rewrites it in place. cellar never changes an object in place. So for an engine, cellar has a volume: a place in a bucket, with a key. cellar never reads what the engine keeps in it.

<!-- readme-drift: lib/volume_switch.dart -->
```dart
import 'package:cellar/cellar.dart';

import 'indexed_db_form.dart';
import 'native_form.dart';
import 'opfs_form.dart';

/// The one place in an app that asks for the form of a volume: it opens the
/// engine that fits. A later 2.x can add a form, so the last line refuses any
/// form the app does not know.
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

- Close every engine on a volume before you move, delete or copy it; cellar does not coordinate with an engine that has the volume's files open. On Windows cellar refuses a move and a delete with `VolumeInUseError` while a file of the volume is open. On other systems it does not promise to see the engine. After a move within one filesystem, the files the engine has open are the volume at its new key, and a file the engine creates by its old path fails. After a move to another filesystem the engine writes into files that are gone when it closes, and a volume copied while the engine wrote may be damaged. After a delete it writes into files that are gone when it closes. A volume created later under the old key is never touched by it, and a folder it makes again at its old path is not a volume.
- cellar copies a volume whole or not at all. A copy, and a move to another filesystem, throws `WriteError` if the volume holds a link, or a file whose name is not valid text, which some systems allow. The volume then stays whole at its old key. A move within one filesystem takes both along.
- Ask `create` for the path each time, and do not keep it across a move. To restore a volume from your own backup, call `create` and copy into the path it answers.
- A volume is not an object. Listings, limits and the encryption of the bucket do not apply to it.
- A bucket in the cache folder (`purgeable: true`) cannot have a volume.

The three functions it calls are compiled samples, with drift and `package:sqlite3`:

- [`native_form.dart`](test/readme_drift/lib/native_form.dart)
- [`indexed_db_form.dart`](test/readme_drift/lib/indexed_db_form.dart)
- [`opfs_form.dart`](test/readme_drift/lib/opfs_form.dart), and [its worker](test/readme_drift/lib/opfs_worker.dart)

### Choose the folder of each bucket

Create a `FileSystemBackend` for each bucket, with the folder that you want. Give the backends to `Cellar.withBackends`.

```dart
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
  await backend.dispose(); // you built it, so you close it
}
```

You close what you built. cellar closes what it built.

### Store somewhere else

You can store objects in a place that cellar does not know, such as a cloud store or a database. Write one class that implements `StorageBackend`, and give it to `Cellar.withBackends`. cellar gives you the tests that its own backends pass:

```dart
import 'package:cellar/testing.dart';

Future<void> main() async {
  final report = await StorageBackendConformance(
    create: (_) => MyBackend(),
  ).run();
  if (!report.passed) throw StateError(report.toString());
}
```

`StorageBackendConformance` takes these arguments:

- `create` makes a new, empty backend for each check. It receives the name of the bucket that the backend is for. A backend without encryption can ignore the name.
- `damageObject` makes one object of your store impossible to read, for example with random bytes in place of its record. The tests then check that a damaged object stays in the listing, and that you can delete it and write it again. Without this argument, cellar does not run these checks and reports them as not applicable.
- `checkTimeout` and `timeFactor` set how long one check can take.

If you put cellar's encryption over your backend, give the name to the encryption layer. The layer binds each object to the name of its bucket:

```dart
create: (bucket) => EncryptedBackend(
  inner: MyBackend(),
  bucket: bucket,
  encryption: encryption,
),
```

The other test suites for a backend in `package:cellar/testing.dart` also give `create` the name of the bucket. Some of them take an object that holds your backend, such as `ConditionsStack`, in place of the backend itself.

Start with the libraries `backend` and `testing` in the [API reference](https://pub.dev/documentation/cellar/latest/).

For your own tests you need no backend. `memoryCellar()` from `package:cellar/testing.dart` gives you a cellar that keeps everything in memory. Give it the same `buckets`, `defaultBucket`, `keyPrefix` and `encryption` as your app, and it follows them.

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
| You install a newer version of cellar | Every key, every byte and every metadata entry is as you wrote it. |
| An older build of your app opens a store that a newer build has used | It uses the store, or it tells your app that it cannot: the call throws `IncompatibleStoreError`. It never fails silently, and nothing is lost. |

- To lose no finished write in a power failure, set `durability: Durability.strict` in the `BucketConfig`. Each write then costs more. In a browser this is a request, and the browser can ignore it.
- A volume without a journal or a write barrier (FAT, exFAT, a network share) does not hold the power failure promise, at either level.
- cellar cannot coordinate on a network filesystem that has no file locks. It tells your `onNotice` function once. There, a write can fail with `WriteError` when another process opens the store at the same moment; nothing stored is damaged by it. Volumes have the same limit: if two instances create a volume at one key at the same time, one of them can get a path that later calls ignore.
- An upgrade from 1.0.0 has exceptions, and the [migration guide](docs/MIGRATION.md#keys) lists them. For example, an object with the key `data.meta.json` cannot be read after the upgrade.
- The last row is true inside one major version. Do not go back to an older major version: the [migration guide](docs/MIGRATION.md) says why.

### What a later 2.x may change

A later 2.x release can add:

- methods, optional parameters and capabilities
- error types under `StorageError`
- values to an enum, and subtypes where the documentation of the type says so
- checks to the test kit
- notices

It can also change the words of a notice or of an error message.

So handle `StorageError` itself after the types you name, let a `switch` over a cellar enum take a value it does not name, and never read the text of a notice or of an error in code.

A later 2.x release never does these:

- It does not delete or rename anything public. A name that will go is marked as deprecated first, and stays until the next major version.
- It does not add a member to an interface that you implement, or a parameter to a function that you pass.
- It does not lose a store. A store that any earlier release wrote opens in every later 2.x release.

A class of yours that implements one of cellar's interfaces compiles and behaves the same under every 2.x release. A new ability reaches you only when you ask for it. It comes as a new field of `BackendCapabilities` or `PartStoreCapabilities`, as a new field of a value that cellar gives you (`ObjectPlace`, `Eviction`, `StorageNotice`), or as a second interface that you can choose to implement. The test kit can gain checks, so a class that passed can fail until it keeps the new promise.

---

## On the web

cellar does these things by itself:

- It keeps your data in IndexedDB. You set up nothing to store and read.
- It coordinates the tabs of your app, so two tabs can use one store.
- It upgrades the store when a newer version of your app opens it.

On a page without Web Locks (not a secure context, or an old browser), cellar frees the storage of what you delete, replace or clear, unless the page closes while it still reads that object. It cannot free what another tab left half written, because it cannot know that the tab is gone. Serve the application over HTTPS.

If an engine opens a volume again after the volume was deleted, or moved to another bucket, the browser can make its database or folder again, empty. cellar never takes it for a volume, and does not delete it. Close every engine before you delete or move a volume.

Only your app can do two things.

**1. Open the store behind your first screen.** If an older version of your app holds the store in another tab, `open()` waits 10 seconds for that tab, and then throws `StoreHeldError`. This sample waits until the other tab closes, and opens then:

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

If `storeAccess` becomes `StoreAccess.supersededByNewerBuild`, this tab is the old one. Reload the page.

**2. Ask the browser to keep your data.** Call `requestPersistence()` when the user saves something important. See [Know what the system may delete](#know-what-the-system-may-delete).

Two things about your host: serve the app over https, and let the browser check `index.html` on every load, as [Flutter's web FAQ](https://docs.flutter.dev/platform-integration/web/faq) shows. Tabs coordinate only over https or on localhost.

---

## When something fails

A failure of the store at run time is a `StorageError`. Catch the errors that you can handle, and catch `StorageError` for the others.

```dart
try {
  await cellar.write('photos/sunset', bytes);
} on StorageFullError {
  // There is no space. Nothing was written. Tell the user.
} on StorageError catch (e) {
  print('storage failed: ${e.message}');
}

try {
  await cellar.read('photos/sunset');
} on ObjectNotFoundError catch (e) {
  print('no object at ${e.key}');
}
```

A mistake in your code is not a `StorageError`. It throws `ArgumentError`, `StateError` or `CapabilityMissingError` before cellar changes anything. Correct the call. Do not catch it.

One `CapabilityMissingError` depends on your data and not on your code: a copy or a move of an encrypted object into a bucket that has no encryption. A `copyPrefix`, `movePrefix` or `moveBucket` can meet it after it carried other objects. Give the destination encryption, or catch the error there.

A key that breaks a key rule is a `StorageError`, because keys often come from data. A metadata name that cellar does not accept and a bucket that does not exist are an `ArgumentError`.

| Error | It means |
|:---|:---|
| `ObjectNotFoundError` | The key has no object. |
| `InvalidKeyError` | The key breaks a [key rule](#keys). |
| `KeyTooLongError` | The call creates a key of more than 320 characters, or a path that the system refuses as too long. Nothing was written. |
| `KeyConflictError` | The key is already a folder of objects, or is under a key that is an object. Or you copy or move a volume to a key that has a volume. Nothing was written. |
| `PreconditionFailedError` | An `ifAbsent` or `ifMatch` condition was false. Nothing was changed. A `copy` or a `move` also throws it when another writer changes the source during the call. The older version can then be at the destination. |
| `WriteError` | The write failed, for example no permission, or a device error. |
| `StorageFullError` | A `WriteError`: the disk or the browser's quota is full, at a write or when the store opens. Nothing was written. |
| `WriteBusyError` | A `WriteError`: another writer is at work on the key. Nothing was written, and the store is whole. Try again later. |
| `ReadError` | cellar could not read the store. A missing key is never this error. |
| `CorruptedObjectError` | The object is damaged, its bytes do not match their checksum, or an encrypted object was cut. Write the key again to replace the object, or delete it. |
| `CorruptedRecordError` | A record that cellar keeps about the store or a volume is damaged, and cellar cannot build it again. |
| `EncryptionKeyMissingError` | The object is encrypted, or the write encrypts it, and your app gave no encryption key for it. |
| `EncryptionKeyRejectedError` | Your app gave a wrapping key, and it does not decrypt the object. It is another wrapping key, the record was changed, or the object belongs to another storage key or bucket. |
| `UnencryptedObjectError` | A plain object is in a bucket that holds only encrypted ones. |
| `UnsupportedEncryptionError` | The object is encrypted in a way that this cellar was not set up for. `reason` says what is missing. |
| `ChunkVerificationError` | A chunk of an encrypted object was changed. `chunkIndex` says which chunk. |
| `InvalidHeaderError` | cellar cannot read the header of an encrypted object. |
| `VolumeInUseError` | The system refused to move or delete the volume, because a file of it is open. Or a file of the volume changed during a copy. Nothing was changed. |
| `StoreOpenError` | The system or the browser refused to open the store. |
| `StoreHeldError` | An older version of your app in another tab has the store, and the wait ended. |
| `IncompatibleStoreError` | A newer cellar wrote this store, and this one cannot use it or can only read it. Nothing was changed. |
| `LifecycleStopTimeoutError` | `dispose()` waited for a lifecycle check, and the check did not stop. |

`StorageError` is not sealed. A `switch` over it needs a `default` case.

---

## Where it runs

<!-- support:begin readme -->
| Target | Architectures | Supported versions |
|---|---|---|
| Android | x64, Arm32, Arm64 | 24 to 37 |
| iOS | Arm64 | 15 to 27 |
| macOS | x64, Arm64 | Monterey (12) to Golden Gate (27) |
| Windows | x64, Arm64 | 10, 11 |
| Linux | x64 | glibc 2.28 and newer |
| Linux, with Dart 3.13 | Arm64 | glibc 2.28 and newer |
| Linux, with Dart 3.14 and newer | Arm64 | glibc 2.34 and newer |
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

The Linux rows are what the Dart SDK needs. cellar adds nothing to that. They were measured with Dart 3.13.0, 3.13.3 and 3.14.0 on eight systems. On each one where Dart starts, a program wrote, read and deleted one object. The x64 runs were emulated. Debian 10 and AlmaLinux 8 have glibc 2.28, and AlmaLinux 9 has 2.34. Dart itself supports fewer systems: "Debian stable, Ubuntu LTS under standard support" ([its system requirements](https://dart.dev/get-dart)). An app made with Flutter follows [Flutter's list](https://docs.flutter.dev/reference/supported-platforms) instead.

On Linux Arm64 (kernel 6.8, glibc 2.41, ext4), all native tests of cellar passed, the encryption tests and the example too. Not run there: real x64 hardware, musl, Btrfs, XFS, NFS or SMB, and a power cut.

On Android and iOS, use [`cellar_flutter`](https://github.com/whuppi/cellar_flutter): only the app itself can ask Android for its folders. [SUPPORT.md](docs/SUPPORT.md) lists every browser and every architecture.

The floor of a platform can rise in a minor release, when Flutter, Dart or the maker of a browser stops its support for the old one. The changelog names it. Your stores do not change.

---

## Not in the box

cellar stores bytes under names. It never reads what is inside an object, and it has no index and no schema.

**Use something else.** cellar will not do these:

- Queries and indexes: use a database such as [`drift`](https://pub.dev/packages/drift), and keep the keys in it.
- Small settings: use [`shared_preferences`](https://pub.dev/packages/shared_preferences).
- Files that the user sees (Downloads, pickers, share sheets): use [`device_io`](https://pub.dev/packages/device_io).
- Sync between devices: build it above cellar, or [store somewhere else](#store-somewhere-else).
- Compression: call `gzip.encode` before you write. Compress first, then encrypt.
- An expiry date for one object: use a bucket with `maxAge`.
- A change of several keys in one step: use [this pattern](#change-several-objects-as-one-step).

**May come later.** These are planned and not built:

<!-- needs:begin later -->
- A write that continues after your app restarts.
- A reader for many ranges of one version of an object.
- A URL that a video or audio player can read in ranges.
- The same URL for another device on your network.
<!-- needs:end later -->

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

