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
