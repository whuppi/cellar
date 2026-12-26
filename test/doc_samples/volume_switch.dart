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
