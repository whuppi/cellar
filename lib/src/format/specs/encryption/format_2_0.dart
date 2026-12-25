/// The encryption layer's format 2.0: the state mark it writes beside the
/// inner store's objects, at format major 2, minor 0.
///
/// The layer's objects are the inner store's own (validated by that store's
/// spec); its metadata names are fields of those objects, not names. A sealed
/// object's body, header, grant and run table are described in
/// `docs/ARCHITECTURE.md`, "The seal format"; of these this spec holds the
/// first 8 bytes of the header and the pattern of the seal entry.
///
/// A rule for every later major: a later major that changes how a record says
/// an object is encrypted also raises the major of the store's own format mark,
/// so a build that cannot read the encryption mark cannot open the store. A
/// cellar with no encryption goes on over a mark it cannot read, and knows only
/// the names of this file.
library;

import 'package:cellar/src/format/spec_types.dart';

/// The stored name of the encryption layer's marker on an object that is not
/// sealed: `'true'` on one that 1.0.0 encrypted, once a cellar without
/// encryption has changed its metadata, and `'false'` on a plain one whose
/// caller metadata holds the bare name `encrypted`. An unsealed object without
/// it is decided by the store's birth (see the 1.0.0 spec's names). A sealed
/// object is one that has [sealName], and this build writes it no marker.
const encryptedName = 'cellar.encrypted';

/// The stored name of the plaintext size of an object that 1.0.0 encrypted,
/// beside [encryptedName] `'true'`. A sealed object names no size.
const originalSizeName = 'cellar.originalSize';

/// The stored name of the chunk size of an encrypted object that is not sealed.
/// It is read, and carried beside [encryptedName]; no build gives an object one.
const encryptionChunkSizeName = 'cellar.encryptionChunkSize';

/// The stored name of a sealed object's seal entry, the one name the layer
/// writes on an object it encrypts.
const sealName = 'cellar.enc.seal';

/// The prefix of every name the encryption layer may add to an object.
const encryptionFamilyPrefix = 'cellar.enc.';

/// The prefix of the family's names that a build carries and never believes.
const encryptionHintPrefix = 'cellar.enc.hint.';

/// Bytes 0 to 7 of a seal header.
const sealHead8Layout = BinaryLayout(
  'seal header, bytes 0 to 7',
  length: 8,
  fields: [
    BinaryField(
      'mark',
      offset: 0,
      width: 4,
      order: ByteOrder.big,
      constant: 0x636C7253,
    ),
    BinaryField('version', offset: 4, width: 1, constant: 1),
    BinaryField('suite', offset: 5, width: 1),
    BinaryField('chunkExponent', offset: 6, width: 1),
    BinaryField('flags', offset: 7, width: 1, constant: 0),
  ],
);

/// The state mark `.cellar-state-encrypted`, as the encryption layer builds it.
const encryptionStateMark2_0 = _stateMark;

/// The metadata names the encryption layer reads and writes on an object: the
/// seal entry on a sealed one, and the other three on one that is not sealed.
/// The caller's own names are not part of it.
const encryptedObjectMetadata2_0 = RecordSpec(
  'encrypted object metadata',
  fields: [
    FieldSpec(
      encryptedName,
      types: {JsonType.string},
      presence: Presence.optional,
      absentMeans: 'the object is sealed, or the store decides: an object of a store born at 1.0.0 whose bare encrypted is true is encrypted',
      pattern: r'^(true|false)$',
    ),
    FieldSpec(
      originalSizeName,
      types: {JsonType.string},
      presence: Presence.optional,
      absentMeans: 'the size is not in the metadata: the header or the stored length gives it',
      pattern: r'^(0|[1-9][0-9]*)$',
    ),
    FieldSpec(
      encryptionChunkSizeName,
      types: {JsonType.string},
      presence: Presence.optional,
      absentMeans: 'the chunk size is not in the metadata: the header gives it',
      pattern: r'^[1-9][0-9]*$',
    ),
    FieldSpec(
      sealName,
      types: {JsonType.string},
      presence: Presence.optional,
      absentMeans: 'the object is not sealed',
      pattern: r'^1\.[A-Za-z0-9_-]{75}\.[A-Za-z0-9_-]{114,166}(\.[A-Za-z0-9_-]{31,899})?$',
    ),
  ],
);

// The state mark `.cellar-state-encrypted`.
//
// Read and obeyed by this build, never written by it, and kept as an unknown
// field through every rewrite of the mark:
//   writer  a whole number: the lowest minor of this owner that may change the
//           store. Absent means 0.
//   reader  a whole number: the lowest minor of this owner that may use the
//           store. Absent means 0.
// They are no fields of the spec below, since a build cannot carry a field that
// its spec lists.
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
