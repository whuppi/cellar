/// The encryption layer's format 2.0: the state mark it writes beside the
/// inner store's objects, at format major 2, minor 0.
///
/// The layer's objects are the inner store's own (validated by that store's
/// spec); its metadata names are fields of those objects, not names. The
/// geometry codec (encrypted_geometry.dart) is not in this spec: no code in
/// `lib/` calls its encoder or its parser, so nothing it describes is written.
library;

import 'package:cellar/src/format/spec_types.dart';

/// The state mark `.cellar-state-encrypted`, as the encryption layer builds it.
const encryptionStateMark2_0 = _stateMark;

// The state mark `.cellar-state-encrypted` (encrypted_format.dart).
const _stateMark = RecordSpec(
  'state mark',
  fields: [
    FieldSpec('v', types: {JsonType.integer}),
    FieldSpec('born', types: {JsonType.integer}),
    FieldSpec('minor', types: {JsonType.integer}),
  ],
);

/// The encryption layer at 2.0.
const encryptionFormat2_0 = StoreSpec(
  owner: 'encryption',
  major: 2,
  minor: 0,
  names: [
    NameRule(
      'stateMark',
      pattern: r'^\.cellar-state-encrypted$',
      nameClass: NameClass.owned,
      record: _stateMark,
    ),
  ],
  // The 1.0.0 decrypted cache entries and temps, read and removed by the
  // 1.0.0 leftovers sweep and never written by this build.
  carries: [
    NameRule(
      'decryptCacheEntry',
      pattern: r'^[A-Za-z0-9][A-Za-z0-9._-]*\.dec\.[0-9]+-[0-9]+$',
      nameClass: NameClass.transient,
    ),
    NameRule(
      'decryptTemp',
      pattern: r'^.+\.__decrypted\.[0-9]+-[0-9]+$',
      nameClass: NameClass.transient,
    ),
  ],
);
