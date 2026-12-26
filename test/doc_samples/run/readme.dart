import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';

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
) async {
  // #region change_set
  final pointer = await cellar.head('shelf/current');
  final next = 'shelf/v${DateTime.now().microsecondsSinceEpoch}';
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
