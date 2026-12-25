/// The encryption layer at 1.0.0, transcribed from the code of
/// tag v1.0.0. Format 1 has no state mark:
/// an object is encrypted when its metadata says so. The encrypted file's
/// framing (the header, the chunk units and their MACs) belongs to the app's
/// encryptor, not to cellar, so no layout is listed here. Its literal names and
/// values are frozen: this file imports the vocabulary only.
library;

import 'package:cellar/src/format/spec_types.dart';

/// The stored names the layer wrote at 1.0.0 on an encrypted object: bare, beside
/// the caller's own names. Only the 1.0.0 reader and the layer's one rule for
/// old objects read them.
const encryptedName1_0 = 'encrypted';

/// The stored name of an old encrypted object's plaintext size.
const originalSizeName1_0 = 'originalSize';

/// The metadata an encrypted object holds under the layer's two names. A
/// streamed write writes `encrypted` first and `originalSize` only at its end,
/// so `originalSize` may be absent: the reader then takes the size from the
/// header, or from the stored length.
const encryptedObjectMetadata1_0 = RecordSpec(
  'encrypted object metadata',
  fields: [
    FieldSpec(
      'encrypted',
      types: {JsonType.string},
      presence: Presence.optional,
      absentMeans: 'the object is stored in plain text',
      pattern: r'^true$',
    ),
    FieldSpec(
      'originalSize',
      types: {JsonType.string},
      presence: Presence.optional,
      absentMeans: 'the size is not in the metadata: the header or the stored length gives it',
      pattern: r'^(0|[1-9][0-9]*)$',
    ),
  ],
);

/// The encryption layer at 1.0.0.
const encryptionFormat1_0 = StoreSpec(
  owner: 'encryption',
  major: 1,
  minor: 0,
  names: [
    // A plaintext copy made for one materialize. Not pinned at v1.0.0: the
    // digits, which are a time and a counter.
    NameRule(
      'decryptTemp',
      pattern: r'^.+\.__decrypted\.[0-9]+-[0-9]+$',
      nameClass: NameClass.transient,
    ),
    // A decrypted cache entry, owned by the cache. Not pinned at v1.0.0: the
    // digits, which are a version's time and size.
    NameRule(
      'decryptCache',
      pattern: r'^.+\.dec\.[0-9]+-[0-9]+$',
      nameClass: NameClass.owned,
    ),
  ],
);
