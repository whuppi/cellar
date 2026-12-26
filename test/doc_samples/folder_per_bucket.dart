// #region folder_per_bucket
import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';

// #endregion

Future<void> folderPerBucket() async {
  // #region folder_per_bucket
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
  // #endregion
}
