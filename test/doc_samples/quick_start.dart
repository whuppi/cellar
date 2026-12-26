// #region quick_start
import 'package:cellar/cellar.dart';

// #endregion
import 'dart:typed_data';

Future<(Uint8List, bool)> quickStart(Uint8List posterBytes) async {
  // #region quick_start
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
  // #endregion
  return (poster, onShelf);
}
