import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';

Future<Cellar> buckets(
  StorageRoots myRoots,
  Uint8List subtitleBytes,
  Uint8List posterBytes,
) async {
  // #region buckets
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
  // #endregion
  return cellar;
}

Future<List<ObjectInfo>> keyPrefix(
  StorageRoots myRoots,
  Uint8List watchlistBytes,
) async {
  // #region key_prefix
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
  // #endregion
  await cellar.dispose();
  return mine;
}

Future<void> write(
  Cellar cellar,
  Uint8List subtitleBytes,
  Stream<List<int>> downloadStream,
  void Function(int written) updateBar,
) async {
  // #region write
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
  // #endregion
}

Future<(Uint8List, Uint8List)> read(
  Cellar cellar,
  Sink<List<int>> player,
) async {
  // #region read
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
  // #endregion
  return (subtitles, slice);
}

Future<List<ObjectInfo>> findAndList(Cellar cellar) async {
  // #region find_and_list
  // null when there is no object
  final info = await cellar.head('posters/spirited-away');
  print('${info?.size} bytes, ${info?.contentType}, ${info?.metadata}');

  // everything under a prefix, sorted by key
  final posters = await cellar.list('posters/');

  // a long series: one object at a time
  await for (final entry in cellar.walk('episodes/', withInfo: true)) {
    print('${entry.key}: ${entry.info?.size} bytes');
  }
  // #endregion
  return posters;
}

Future<void> delete(Cellar cellar) async {
  // #region delete
  // one object. a missing key is not an error
  await cellar.delete('episodes/planet-earth/s01e03');
  // every object under the prefix: the whole series
  await cellar.deletePrefix('episodes/planet-earth/');
  // the whole bucket
  await cellar.clearBucket('image_cache');
  // #endregion
}

Future<void> copyAndMove(Cellar cellar) async {
  // #region copy_and_move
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
  // #endregion
}

Future<void> changes(
  Cellar cellar,
  Future<void> Function() refreshShelf,
) async {
  // #region changes
  await for (final change in cellar.changes) {
    // a new episode is on the shelf: show the shelf again
    if (change.touches('episodes/re-zero/s03e07', bucket: 'library')) {
      await refreshShelf();
    }
  }
  // #endregion
}

Future<void> ifMatch(Cellar cellar, Uint8List newPosition) async {
  // #region if_match
  // where dad stopped, as this window sees it now
  final info = await cellar.head('continue-watching/planet-earth');

  // ... this window plays ten more minutes ...

  // save the new position, but only if the other window saved none
  await cellar.write(
    'continue-watching/planet-earth',
    newPosition,
    ifMatch: info!.etag,
  );
  // #endregion
}

Future<void> ifAbsent(Cellar cellar, Uint8List firstWatchlist) async {
  // #region if_absent
  // the first writer wins. a second one gets PreconditionFailedError
  await cellar.write('watchlist', firstWatchlist, ifAbsent: true);
  // #endregion
}

Future<void> countPlay(Cellar cellar) async {
  // #region count_play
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
  // #endregion
}

Future<void> changeSet(
  Cellar cellar,
  Uint8List episodeBytes,
  Uint8List subtitleBytes,
  Uint8List thumbnailBytes,
  String Function() newRandomId,
) async {
  // #region change_set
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
  // #endregion
}

Map<String, BucketConfig> limits() {
  // #region limits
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
  // #endregion
  return buckets;
}

Cellar trustedNow(
  StorageRoots myRoots,
  Future<DateTime?> Function() myServerTime,
) {
  // #region trusted_now
  final cellar = Cellar(
    name: 'jellyflix',
    roots: myRoots,
    // a DateTime, or null if you have none now
    trustedNow: () async => myServerTime(),
  );
  // #endregion
  return cellar;
}

Future<void> persistence(Cellar cellar) async {
  // #region persistence
  // persistent, bestEffort or unknown
  final state = await cellar.persistence(bucket: 'library');

  if (state == StoragePersistence.bestEffort) {
    // if the browser refuses, you get bestEffort again. it is not an error
    await cellar.requestPersistence();
  }
  // #endregion
}

Future<VerifyOutcome> checksum(StorageRoots myRoots) async {
  // #region checksum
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
  // #endregion
  await cellar.dispose();
  return outcome;
}

Future<Uint8List> streamEncrypted(
  Cellar cellar,
  Stream<List<int>> download,
  Sink<List<int>> player,
) async {
  // #region stream_encrypted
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
  // #endregion
  return part;
}

Future<void> playWhileDownloading(
  Cellar cellar,
  Stream<Uint8List> episodeInParts,
) async {
  // #region play_while_downloading
  var part = 0;
  // the episode arrives in parts, for example 1 MB each
  await for (final bytes in episodeInParts) {
    // the player can show this part as soon as it is stored
    await cellar.write('parts/planet-earth/s01e03/${part++}', bytes);
  }
  // #endregion
}

Cellar encryptionModes(StorageRoots myRoots, CellarEncryption encryption) =>
    Cellar(
      name: 'jellyflix',
      roots: myRoots,
      encryption: encryption,
      defaultBucket: 'library',
      // #region encryption_modes
      buckets: {
        // no mode named: required
        'library': BucketConfig(),
        // a poster is no secret
        'image_cache': BucketConfig(encryptionMode: EncryptionMode.onRequest),
      },
      // #endregion
    );

Cellar wrappingKeyRing(
  StorageRoots myRoots,
  SealCipher aes256Gcm,
  Uint8List newKeyBytes,
  Uint8List oldKeyBytes,
) => Cellar(
  name: 'jellyflix',
  roots: myRoots,
  // #region wrapping_key_ring
  encryption: CellarEncryption(
    cipher: aes256Gcm,
    wrappingKeys: WrappingKeys.ring(
      // this year's wrapping key, for every new object
      current: WrappingKey('2027', newKeyBytes),
      // last year's: it still unwraps the data keys that it wrapped
      retired: [WrappingKey('2026', oldKeyBytes)],
    ),
  ),
  // #endregion
);

Future<List<String>> keyChange(Cellar cellar) async {
  // #region key_change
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
  // #endregion
  return unread;
}

Future<void> errors(Cellar cellar, Uint8List bytes) async {
  // #region errors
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
  // #endregion
}
