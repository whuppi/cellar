import 'package:cellar/cellar.dart';
import 'package:web/web.dart' as web;

/// Stands for a player that opens a file by its path.
abstract interface class NativePlayer {
  void open(String path);
}

Future<void> materialize(
  Cellar cellar,
  NativePlayer nativePlayer,
  web.HTMLVideoElement videoElement,
) async {
  // #region materialize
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
  // #endregion
}
