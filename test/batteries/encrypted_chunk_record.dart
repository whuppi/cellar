/// One object as tag v1.0.0's chunk layer under encryption left it: `k-1`, a
/// 1-byte body in one chunk, as committed chunkedEncrypted seed 303 holds it. It
/// is inline, so the battery also runs compiled to JavaScript; a native test
/// checks these bytes against the seed.
library;

import '../harness/fixture_law.dart';

/// The chunk record `k-1__g0__c0`: 32 bytes of header, one byte and a 4-byte MAC.
const String encryptedChunkBodyBase64 =
    'RkFLRQEAAAAAAAAAQAAAAAMUJTZHWGl6i5ytvs/g8QLpAAAIEQ==';

/// The manifest's sidecar: its content type and its metadata, layer names
/// included.
const String encryptedChunkContentType = 'image/png';

/// The caller's own metadata on the object.
const Map<String, String> encryptedChunkCallerMetadata = {'owner': 'blue'};

/// The manifest metadata: the layer's names beside the caller's.
const Map<String, String> encryptedChunkManifestMetadata = {
  'generation': '0',
  'chunkCount': '1',
  'totalSize': '37',
  'encrypted': 'true',
  'originalSize': '1',
  'owner': 'blue',
};

/// The SHA-256 of the 1-byte plaintext, 0x8a.
const String encryptedChunkPlainSha256 =
    '2d3193691934124461809fb9bc7e671215099fc7d961bfbe31943d40d477c890';

/// The object the record holds, as it reads back.
const List<ExpectedObject> encryptedChunkObjects = [
  ExpectedObject(
    key: 'k-1',
    size: 1,
    sha256: encryptedChunkPlainSha256,
    contentType: encryptedChunkContentType,
    metadata: encryptedChunkCallerMetadata,
  ),
];
