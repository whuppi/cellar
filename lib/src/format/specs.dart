/// Every format spec cellar holds, by owner, in (major, minor) order.
///
/// A build writes the newest spec of each owner; its minor is the minor a mark
/// records. A spec file is listed here, and every file under `specs/` is listed
/// here: a guard checks it.
library;

import 'package:cellar/src/format/specs/cellar_state/format_1_0.dart';
import 'package:cellar/src/format/specs/encryption/format_2_0.dart';
import 'package:cellar/src/format/specs/file_system/format_2_0.dart';
import 'package:cellar/src/format/specs/indexed_db/format_2_0.dart';
import 'package:cellar/src/format/specs/part_store/format_1_0.dart';
import 'package:cellar/src/format/spec_types.dart';

/// The specs of each owner, keyed by the owner's name.
const Map<String, List<StoreSpec>> formatSpecs = {
  'file_system': [fileSystemFormat2_0],
  'indexed_db': [indexedDbFormat2_0],
  'encryption': [encryptionFormat2_0],
  'part_store': [partStoreFormat1_0],
  'cellar_state': [cellarStateFormat1_0],
};
